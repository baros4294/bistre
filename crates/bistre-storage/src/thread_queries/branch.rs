//! Branch ancestry and unfolded DAG traversal queries over `nodes` and `dag_edges`.

use std::collections::{HashMap, HashSet};

use bistre_protocol::{BistreResult, DiagnosticKey, NodeKind, NodeRecord};
use rusqlite::{Connection, params};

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

pub(crate) const WALK_UNFOLDED_NODES_SQL: &str =
    "SELECT id, parent_id, kind FROM nodes WHERE thread_id = ?1";
pub(crate) const WALK_UNFOLDED_EDGES_SQL: &str =
    "SELECT child_id, parent_id FROM dag_edges WHERE thread_id = ?1 ORDER BY child_id, ord ASC";
pub(crate) const LIST_UNFOLDED_RECORDS_SQL: &str = "SELECT id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms, kind FROM nodes WHERE thread_id = ?1";

pub(crate) struct UnfoldedBranchNode {
    pub(crate) id: String,
    pub(crate) is_branch_fold: bool,
}

struct BranchAdjacencyNode {
    legacy_parent: Option<String>,
    is_branch_fold: bool,
    edge0: Option<String>,
    edge1: Option<String>,
    record: Option<NodeRecord>,
}

impl BranchAdjacencyNode {
    fn legacy_parent(&self) -> Option<&str> {
        self.legacy_parent
            .as_deref()
            .or_else(|| self.record.as_ref().and_then(|r| r.parent_id.as_deref()))
    }
}

fn load_thread_edges_into(
    conn: &Connection,
    thread_id: &str,
    nodes: &mut HashMap<String, BranchAdjacencyNode>,
) -> BistreResult<()> {
    #[cfg(test)]
    crate::query_util::record_sql_for_test(WALK_UNFOLDED_EDGES_SQL);
    let mut stmt = conn
        .prepare_cached(WALK_UNFOLDED_EDGES_SQL)
        .map_err(map_sqlite_err)?;
    let mut rows = stmt.query([thread_id]).map_err(map_sqlite_err)?;
    while let Some(row) = rows.next().map_err(map_sqlite_err)? {
        let child_id = row
            .get_ref(0)
            .and_then(|v| Ok(v.as_str()?))
            .map_err(map_sqlite_err)?;
        if let Some(link) = nodes.get_mut(child_id) {
            if link.edge0.is_none() {
                link.edge0 = Some(row.get::<_, String>(1).map_err(map_sqlite_err)?);
            } else if link.edge1.is_none() {
                link.edge1 = Some(row.get::<_, String>(1).map_err(map_sqlite_err)?);
            }
        }
    }
    Ok(())
}

fn walk_adjacency(
    nodes: &HashMap<String, BranchAdjacencyNode>,
    leaf_id: &str,
    max_nodes: usize,
) -> BistreResult<Vec<UnfoldedBranchNode>> {
    let mut out: Vec<UnfoldedBranchNode> = Vec::new();
    let mut visited: HashSet<&str> = HashSet::new();
    let mut stack: Vec<(&str, Option<&str>)> = vec![(leaf_id, None)];
    while let Some((mut cursor, stop_at)) = stack.pop() {
        while stop_at != Some(cursor) {
            if out.len() >= max_nodes {
                return Err(err_detail(
                    DiagnosticKey::InvalidInput,
                    "dag_traversal_limit",
                ));
            }
            if !visited.insert(cursor) {
                return Err(err_detail(
                    DiagnosticKey::InvalidInput,
                    "dag_cycle_detected",
                ));
            }
            let Some(link) = nodes.get(cursor) else {
                break;
            };
            if link.is_branch_fold {
                out.push(UnfoldedBranchNode {
                    id: cursor.to_owned(),
                    is_branch_fold: true,
                });
                let (fold_stop, folded_head) = match (link.edge0.as_deref(), link.edge1.as_deref())
                {
                    (Some(anc), Some(head)) if anc != head => (Some(anc), Some(head)),
                    (Some(head), _) => (None, Some(head)),
                    (None, _) => (None, link.legacy_parent()),
                };
                if let Some(anc) = fold_stop
                    && stop_at != Some(anc)
                {
                    stack.push((anc, stop_at));
                }
                if let Some(head) = folded_head {
                    stack.push((head, fold_stop.or(stop_at)));
                }
                break;
            }
            out.push(UnfoldedBranchNode {
                id: cursor.to_owned(),
                is_branch_fold: false,
            });
            match link.edge0.as_deref().or_else(|| link.legacy_parent()) {
                Some(parent) => cursor = parent,
                None => break,
            }
        }
    }
    out.reverse();
    Ok(out)
}

pub(crate) fn walk_unfolded_branch_with_limit(
    conn: &Connection,
    thread_id: &str,
    leaf_id: &str,
    max_nodes: usize,
) -> BistreResult<Vec<UnfoldedBranchNode>> {
    #[cfg(test)]
    crate::query_util::record_sql_for_test(WALK_UNFOLDED_NODES_SQL);
    let mut stmt = conn
        .prepare_cached(WALK_UNFOLDED_NODES_SQL)
        .map_err(map_sqlite_err)?;
    let mut rows = stmt.query([thread_id]).map_err(map_sqlite_err)?;
    let mut nodes: HashMap<String, BranchAdjacencyNode> = HashMap::new();
    while let Some(row) = rows.next().map_err(map_sqlite_err)? {
        let id: String = row.get(0).map_err(map_sqlite_err)?;
        let legacy_parent: Option<String> = row.get(1).map_err(map_sqlite_err)?;
        let kind_str = row
            .get_ref(2)
            .and_then(|v| Ok(v.as_str()?))
            .map_err(map_sqlite_err)?;
        nodes.insert(
            id,
            BranchAdjacencyNode {
                legacy_parent,
                is_branch_fold: NodeKind::parse(kind_str) == NodeKind::BranchFold,
                edge0: None,
                edge1: None,
                record: None,
            },
        );
    }
    if !nodes.contains_key(leaf_id) {
        return Ok(Vec::new());
    }
    load_thread_edges_into(conn, thread_id, &mut nodes)?;
    walk_adjacency(&nodes, leaf_id, max_nodes)
}

/// Iteratively walks `leaf_id` back to root in chronological order in O(1) SQLite queries,
/// expanding `BranchFold` spans across `dag_edges` (including pinned-prefix `ord = 1` folded
/// heads and nested folds) and falling back to `nodes.parent_id` for legacy non-DAG rows.
pub(crate) fn walk_unfolded_branch_on(
    conn: &Connection,
    thread_id: &str,
    leaf_id: &str,
) -> BistreResult<Vec<UnfoldedBranchNode>> {
    let max_nodes = usize::try_from(MAX_BRANCH_DEPTH).unwrap_or(usize::MAX);
    walk_unfolded_branch_with_limit(conn, thread_id, leaf_id, max_nodes)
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
    #[cfg(test)]
    crate::query_util::record_sql_for_test(LIST_UNFOLDED_RECORDS_SQL);
    let mut stmt = conn
        .prepare_cached(LIST_UNFOLDED_RECORDS_SQL)
        .map_err(map_sqlite_err)?;
    let mut rows = stmt.query([thread_id]).map_err(map_sqlite_err)?;
    let mut nodes: HashMap<String, BranchAdjacencyNode> = HashMap::new();
    while let Some(row) = rows.next().map_err(map_sqlite_err)? {
        let record = map_node_row(row).map_err(map_sqlite_err)?;
        let kind_str = row
            .get_ref(7)
            .and_then(|v| Ok(v.as_str()?))
            .map_err(map_sqlite_err)?;
        let is_branch_fold = NodeKind::parse(kind_str) == NodeKind::BranchFold;
        let id = record.id.clone();
        let (legacy_parent, stored_record) = if is_branch_fold {
            (record.parent_id, None)
        } else {
            (None, Some(record))
        };
        nodes.insert(
            id,
            BranchAdjacencyNode {
                legacy_parent,
                is_branch_fold,
                edge0: None,
                edge1: None,
                record: stored_record,
            },
        );
    }
    if !nodes.contains_key(leaf_id) {
        return Ok(Vec::new());
    }
    load_thread_edges_into(conn, thread_id, &mut nodes)?;
    let max_nodes = usize::try_from(MAX_BRANCH_DEPTH).unwrap_or(usize::MAX);
    let entries = walk_adjacency(&nodes, leaf_id, max_nodes)?;
    let mut out = Vec::with_capacity(entries.len());
    for entry in entries {
        if entry.is_branch_fold {
            continue;
        }
        if let Some(record) = nodes.remove(&entry.id).and_then(|node| node.record) {
            out.push(record);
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
