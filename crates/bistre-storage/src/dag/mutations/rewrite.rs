//! Descendant discovery, topological sorting, and content-addressed DAG rewriting.

use std::collections::{HashMap, HashSet, VecDeque};

use bistre_protocol::{BistreResult, DagNode, DiagnosticKey, NodeId, NodePayload};
use rusqlite::{Transaction, params};

use super::super::{
    SELECT_DAG_NODE, decode_dag_node_with_parents, load_thread_edges_map, map_raw_node_row,
};
use super::temp_tables::populate_temp_ids;
use crate::durability::{err_detail, not_found};
use crate::thread_repo::exec_cached;
use crate::{MAX_BRANCH_DEPTH, query_all, query_opt};

pub(super) struct RewriteOutcome {
    pub(super) rewritten: Vec<DagNode>,
    pub(super) id_map: HashMap<String, NodeId>,
    pub(super) spliced_parents: HashMap<String, Vec<NodeId>>,
}

pub(super) fn fetch_node_parents_in_tx(
    tx: &Transaction<'_>,
    thread_id: &str,
    node_id: &str,
) -> BistreResult<Vec<NodeId>> {
    let parent_col: Option<String> = query_opt(
        tx,
        "SELECT parent_id FROM nodes WHERE thread_id = ?1 AND id = ?2",
        params![thread_id, node_id],
        |r| r.get(0),
    )?
    .ok_or_else(not_found)?;
    let edge_parents = query_all(
        tx,
        "SELECT parent_id FROM dag_edges WHERE thread_id = ?1 AND child_id = ?2 ORDER BY ord ASC",
        params![thread_id, node_id],
        |r| r.get::<_, String>(0),
    )?;
    if !edge_parents.is_empty() {
        return edge_parents.iter().map(|s| NodeId::parse(s)).collect();
    }
    match parent_col {
        Some(pid) => Ok(vec![NodeId::parse(&pid)?]),
        None => Ok(Vec::new()),
    }
}

pub(super) fn collect_descendant_ids(
    tx: &Transaction<'_>,
    thread_id: &str,
    root_id: &str,
) -> BistreResult<Vec<String>> {
    let sql = "WITH RECURSIVE sub(id, depth) AS (
        SELECT id, 0 FROM nodes WHERE id = ?1 AND thread_id = ?2
        UNION
        SELECT e.child_id, s.depth + 1 FROM dag_edges e
        JOIN sub s ON e.parent_id = s.id
        WHERE e.thread_id = ?2 AND s.depth < ?3
        UNION
        SELECT n.id, s.depth + 1 FROM nodes n
        JOIN sub s ON n.parent_id = s.id
        WHERE n.thread_id = ?2 AND s.depth < ?3
    )
    SELECT id FROM sub WHERE depth > 0";
    query_all(
        tx,
        sql,
        params![root_id, thread_id, MAX_BRANCH_DEPTH],
        |r| r.get(0),
    )
}

pub(super) fn load_toposorted_descendants(
    tx: &Transaction<'_>,
    thread_id: &str,
    descendant_ids: &[String],
) -> BistreResult<Vec<DagNode>> {
    let mut edges =
        load_thread_edges_map(crate::node_lookup::SnapshotConn::from_tx(tx), thread_id)?;
    let desc_set: HashSet<&str> = descendant_ids.iter().map(String::as_str).collect();
    populate_temp_ids(
        tx,
        "desc_node_ids",
        descendant_ids.iter().map(String::as_str),
    )?;
    let select_sql =
        format!("{SELECT_DAG_NODE} WHERE thread_id = ?1 AND id IN (SELECT id FROM desc_node_ids)");
    let rows = query_all(tx, &select_sql, [thread_id], map_raw_node_row)?;
    exec_cached(tx, "DELETE FROM desc_node_ids", [])?;
    let mut nodes_by_id: HashMap<String, DagNode> = HashMap::with_capacity(rows.len());
    for row in rows {
        let id = row.1.clone();
        let parents = edges.remove(&id).unwrap_or_default();
        let node = decode_dag_node_with_parents(row, parents)?;
        nodes_by_id.insert(id, node);
    }
    toposort_subset(nodes_by_id, &desc_set)
}

pub(crate) fn toposort_subset(
    mut nodes_by_id: HashMap<String, DagNode>,
    desc_set: &HashSet<&str>,
) -> BistreResult<Vec<DagNode>> {
    let mut in_degree: HashMap<String, usize> = HashMap::with_capacity(nodes_by_id.len());
    let mut children: HashMap<String, Vec<String>> = HashMap::new();
    for (id, node) in &nodes_by_id {
        let mut deg = 0usize;
        for parent in &node.parents {
            let p_hex = parent.to_hex();
            if desc_set.contains(p_hex.as_str()) {
                deg += 1;
                children
                    .entry(p_hex.as_str().to_owned())
                    .or_default()
                    .push(id.clone());
            }
        }
        in_degree.insert(id.clone(), deg);
    }
    let mut queue: VecDeque<String> = in_degree
        .iter()
        .filter(|&(_, &deg)| deg == 0)
        .map(|(id, _)| id.clone())
        .collect();
    let mut ordered = Vec::with_capacity(nodes_by_id.len());
    while let Some(id) = queue.pop_front() {
        if let Some(node) = nodes_by_id.remove(&id) {
            ordered.push(node);
        }
        if let Some(kids) = children.get(&id) {
            for kid in kids {
                if let Some(deg) = in_degree.get_mut(kid) {
                    *deg = deg.saturating_sub(1);
                    if *deg == 0 {
                        queue.push_back(kid.clone());
                    }
                }
            }
        }
    }
    if !nodes_by_id.is_empty() {
        return Err(err_detail(
            DiagnosticKey::InvalidInput,
            "dag_cycle_detected",
        ));
    }
    Ok(ordered)
}

fn resolve_rewritten_parents(
    parents: &[NodeId],
    deleted_id: &str,
    deleted_parents: &[NodeId],
    id_map: &HashMap<String, NodeId>,
    spliced_parents: &HashMap<String, Vec<NodeId>>,
) -> Vec<NodeId> {
    let mut new_parents = Vec::with_capacity(parents.len());
    let mut seen = HashSet::new();
    for p in parents {
        let p_hex = p.to_hex();
        if p_hex.as_str() == deleted_id {
            for &gp in deleted_parents {
                if seen.insert(gp) {
                    new_parents.push(gp);
                }
            }
        } else if let Some(spliced) = spliced_parents.get(p_hex.as_str()) {
            for &gp in spliced {
                if seen.insert(gp) {
                    new_parents.push(gp);
                }
            }
        } else {
            let mapped = id_map.get(p_hex.as_str()).copied().unwrap_or(*p);
            if seen.insert(mapped) {
                new_parents.push(mapped);
            }
        }
    }
    new_parents
}

/// Updates `folded_branch_head` for a `BranchFold` node after deleting `deleted_id`.
/// Returns `true` when the folded span became empty and the fold node must be spliced out.
fn rewrite_branch_fold_head(
    parents: &[NodeId],
    deleted_id: &str,
    deleted_parents: &[NodeId],
    id_map: &HashMap<String, NodeId>,
    spliced_parents: &HashMap<String, Vec<NodeId>>,
    folded_branch_head: &mut NodeId,
) -> bool {
    let mapped_anc = parents
        .first()
        .filter(|p| *p != folded_branch_head)
        .and_then(|anc| {
            let anc_hex = anc.to_hex();
            if anc_hex.as_str() == deleted_id {
                deleted_parents.first().copied()
            } else if let Some(sp) = spliced_parents.get(anc_hex.as_str()) {
                sp.first().copied()
            } else {
                Some(id_map.get(anc_hex.as_str()).copied().unwrap_or(*anc))
            }
        });
    let head_hex = folded_branch_head.to_hex();
    let new_head = if let Some(&mapped) = id_map.get(head_hex.as_str()) {
        Some(mapped)
    } else if let Some(sp) = spliced_parents.get(head_hex.as_str()) {
        sp.first().copied()
    } else if head_hex.as_str() == deleted_id {
        deleted_parents.first().copied()
    } else {
        Some(*folded_branch_head)
    };
    let span_emptied = new_head
        .as_ref()
        .is_none_or(|head| mapped_anc.as_ref() == Some(head));
    if !span_emptied && let Some(head) = new_head {
        *folded_branch_head = head;
    }
    span_emptied
}

pub(super) fn rewrite_descendants(
    thread_id: &str,
    deleted_id: &str,
    deleted_parents: &[NodeId],
    ordered: Vec<DagNode>,
) -> BistreResult<RewriteOutcome> {
    let mut id_map: HashMap<String, NodeId> = HashMap::with_capacity(ordered.len());
    let mut spliced_parents: HashMap<String, Vec<NodeId>> = HashMap::new();
    let mut rewritten = Vec::with_capacity(ordered.len());
    for desc in ordered {
        let new_parents = resolve_rewritten_parents(
            &desc.parents,
            deleted_id,
            deleted_parents,
            &id_map,
            &spliced_parents,
        );
        let mut payload = desc.payload;
        if let NodePayload::BranchFold {
            ref mut folded_branch_head,
            ..
        } = payload
            && rewrite_branch_fold_head(
                &desc.parents,
                deleted_id,
                deleted_parents,
                &id_map,
                &spliced_parents,
                folded_branch_head,
            )
        {
            spliced_parents.insert(desc.id.to_hex().as_str().to_owned(), new_parents);
            continue;
        }
        let new_node = DagNode::new(
            thread_id.to_owned(),
            new_parents,
            payload,
            desc.created_at_ms,
        )?;
        id_map.insert(desc.id.to_hex().as_str().to_owned(), new_node.id);
        rewritten.push(new_node);
    }
    Ok(RewriteOutcome {
        rewritten,
        id_map,
        spliced_parents,
    })
}
