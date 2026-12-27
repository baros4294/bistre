//! Branch ancestry and unfolded DAG traversal queries over `nodes` and `dag_edges`.

use std::collections::HashSet;

use bistre_protocol::{BistreResult, DiagnosticKey, NodeKind, NodeRecord};
use rusqlite::{Connection, OptionalExtension, params};

use crate::MAX_BRANCH_DEPTH;
use crate::durability::{err_detail, map_sqlite_err};
use crate::thread_repo::map_node_row;

macro_rules! list_branch_node_ids_sql {
    () => {
        "WITH RECURSIVE suffix(id, parent_id, depth) AS ( SELECT id, parent_id, 0 FROM nodes WHERE thread_id = ?1 AND id = ?2 UNION ALL SELECT n.id, n.parent_id, s.depth + 1 FROM suffix s CROSS JOIN nodes n ON n.thread_id = ?1 AND n.id = s.parent_id WHERE s.parent_id IS NOT NULL AND s.depth < ?3 ) SELECT id FROM suffix"
    };
}

/// SQL for [`list_branch_node_ids_ordered_on`]: walks parent pointers without reading message bodies.
#[cfg(test)]
pub(crate) const LIST_BRANCH_NODE_IDS_SQL: &str = list_branch_node_ids_sql!();
const LIST_BRANCH_NODE_IDS_ORDERED_SQL: &str =
    concat!(list_branch_node_ids_sql!(), " ORDER BY depth ASC");

pub(crate) struct UnfoldedBranchNode {
    pub(crate) id: String,
    pub(crate) is_branch_fold: bool,
}

fn query_node_link(
    stmt: &mut rusqlite::CachedStatement<'_>,
    thread_id: &str,
    node_id: &str,
) -> BistreResult<Option<(Option<String>, String)>> {
    stmt.query_row(params![thread_id, node_id], |row| {
        Ok((row.get::<_, Option<String>>(0)?, row.get::<_, String>(1)?))
    })
    .optional()
    .map_err(map_sqlite_err)
}

fn query_edge_parents(
    stmt: &mut rusqlite::CachedStatement<'_>,
    thread_id: &str,
    child_id: &str,
) -> BistreResult<Vec<String>> {
    let rows = stmt
        .query_map(params![thread_id, child_id], |row| row.get::<_, String>(0))
        .map_err(map_sqlite_err)?;
    let mut parents = Vec::new();
    for row in rows {
        parents.push(row.map_err(map_sqlite_err)?);
    }
    Ok(parents)
}

/// Iteratively walks `leaf_id` back to root in chronological order, expanding `BranchFold` spans
/// across `dag_edges` (including pinned-prefix `ord = 1` folded heads and nested folds) and
/// falling back to `nodes.parent_id` for legacy non-DAG rows.
pub(crate) fn walk_unfolded_branch_on(
    conn: &Connection,
    thread_id: &str,
    leaf_id: &str,
) -> BistreResult<Vec<UnfoldedBranchNode>> {
    let max_nodes = usize::try_from(MAX_BRANCH_DEPTH).unwrap_or(usize::MAX);
    let mut node_stmt = conn
        .prepare_cached("SELECT parent_id, kind FROM nodes WHERE thread_id = ?1 AND id = ?2")
        .map_err(map_sqlite_err)?;
    let mut edge_stmt = conn
        .prepare_cached(
            "SELECT parent_id FROM dag_edges WHERE thread_id = ?1 AND child_id = ?2 ORDER BY ord ASC",
        )
        .map_err(map_sqlite_err)?;

    let mut out: Vec<UnfoldedBranchNode> = Vec::new();
    let mut visited: HashSet<String> = HashSet::new();
    let mut stack: Vec<(String, Option<String>)> = vec![(leaf_id.to_owned(), None)];
    while let Some((mut cursor, stop_at)) = stack.pop() {
        while stop_at.as_deref() != Some(cursor.as_str()) {
            if out.len() >= max_nodes {
                return Err(err_detail(
                    DiagnosticKey::InvalidInput,
                    "dag_traversal_limit",
                ));
            }
            if !visited.insert(cursor.clone()) {
                return Err(err_detail(
                    DiagnosticKey::InvalidInput,
                    "dag_cycle_detected",
                ));
            }
            let Some((legacy_parent, kind)) = query_node_link(&mut node_stmt, thread_id, &cursor)?
            else {
                break;
            };
            let edge_parents = query_edge_parents(&mut edge_stmt, thread_id, &cursor)?;
            if NodeKind::parse(&kind) == NodeKind::BranchFold {
                out.push(UnfoldedBranchNode {
                    id: cursor,
                    is_branch_fold: true,
                });
                let (fold_stop, folded_head) = match edge_parents.as_slice() {
                    [anc, head, ..] if anc != head => (Some(anc.clone()), Some(head.clone())),
                    [head, ..] => (None, Some(head.clone())),
                    [] => (None, legacy_parent),
                };
                if let Some(anc) = fold_stop.as_ref()
                    && stop_at.as_deref() != Some(anc.as_str())
                {
                    stack.push((anc.clone(), stop_at.clone()));
                }
                if let Some(head) = folded_head {
                    stack.push((head, fold_stop.or(stop_at)));
                }
                break;
            }
            out.push(UnfoldedBranchNode {
                id: cursor,
                is_branch_fold: false,
            });
            match edge_parents.into_iter().next().or(legacy_parent) {
                Some(parent) => cursor = parent,
                None => break,
            }
        }
    }
    out.reverse();
    Ok(out)
}

pub(crate) fn list_branch_node_ids_on(
    conn: &Connection,
    thread_id: &str,
    leaf_id: &str,
) -> BistreResult<HashSet<String>> {
    let entries = walk_unfolded_branch_on(conn, thread_id, leaf_id)?;
    Ok(entries.into_iter().map(|entry| entry.id).collect())
}

pub(crate) fn list_unfolded_branch_records_on(
    conn: &Connection,
    thread_id: &str,
    leaf_id: &str,
) -> BistreResult<Vec<NodeRecord>> {
    let entries = walk_unfolded_branch_on(conn, thread_id, leaf_id)?;
    let mut stmt = conn
        .prepare_cached(
            "SELECT id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms FROM nodes WHERE thread_id = ?1 AND id = ?2",
        )
        .map_err(map_sqlite_err)?;
    let mut out = Vec::with_capacity(entries.len());
    for entry in entries {
        if entry.is_branch_fold {
            continue;
        }
        if let Some(node) = stmt
            .query_row(params![thread_id, &entry.id], map_node_row)
            .optional()
            .map_err(map_sqlite_err)?
        {
            out.push(node);
        }
    }
    Ok(out)
}

pub(crate) fn list_branch_node_ids_ordered_on(
    conn: &Connection,
    thread_id: &str,
    leaf_id: &str,
) -> BistreResult<Vec<String>> {
    crate::query_all(
        conn,
        LIST_BRANCH_NODE_IDS_ORDERED_SQL,
        params![thread_id, leaf_id, MAX_BRANCH_DEPTH],
        |row| row.get::<_, String>(0),
    )
}

pub(crate) fn list_branch_on(
    conn: &Connection,
    thread_id: &str,
    leaf_id: &str,
) -> BistreResult<Vec<NodeRecord>> {
    let mut nodes = crate::query_all(
        conn,
        "WITH RECURSIVE suffix(id, parent_id, depth) AS ( SELECT id, parent_id, 0 FROM nodes WHERE id = ?2 AND thread_id = ?1 UNION ALL SELECT n.id, n.parent_id, s.depth + 1 FROM suffix s JOIN nodes n ON n.id = s.parent_id AND n.thread_id = ?1 WHERE s.parent_id IS NOT NULL AND s.depth < ?3 ) SELECT n.id, n.thread_id, n.parent_id, n.role, n.content, n.provider_meta_json, n.created_at_ms FROM suffix s CROSS JOIN nodes n ON n.id = s.id AND n.thread_id = ?1",
        params![thread_id, leaf_id, MAX_BRANCH_DEPTH],
        map_node_row,
    )?;
    nodes.reverse();
    Ok(nodes)
}
