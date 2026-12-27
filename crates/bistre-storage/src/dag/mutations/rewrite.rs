//! Descendant discovery, topological sorting, and content-addressed DAG rewriting.

use std::collections::{HashMap, HashSet, VecDeque};

use bistre_protocol::{BistreResult, DagNode, DiagnosticKey, NodeId, NodePayload};
use rusqlite::{Transaction, params};

use super::super::{
    decode_dag_node_with_parents, load_thread_edges_map, map_raw_node_row, select_dag_node_sql,
};
use super::temp_tables::populate_temp_ids;
use super::verify::{PostRewriteStore, compute_folded_span_count, verify_rewritten_dag};
use crate::durability::{err_detail, not_found};
use crate::node_lookup::SnapshotConn;
use crate::thread_repo::exec_cached;
use crate::{MAX_BRANCH_DEPTH, query_all, query_opt};

const SELECT_DESCENDANT_NODES_SQL: &str =
    select_dag_node_sql!(" WHERE thread_id = ?1 AND id IN (SELECT id FROM desc_node_ids)");

pub(super) struct RewriteOutcome {
    pub(super) rewritten: Vec<DagNode>,
    pub(super) id_map: HashMap<String, NodeId>,
    pub(super) spliced_parents: HashMap<String, Option<NodeId>>,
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
    let mut edges = load_thread_edges_map(SnapshotConn::from_tx(tx), thread_id)?;
    let desc_set: HashSet<&str> = descendant_ids.iter().map(String::as_str).collect();
    populate_temp_ids(
        tx,
        "desc_node_ids",
        descendant_ids.iter().map(String::as_str),
    )?;
    let rows = query_all(
        tx,
        SELECT_DESCENDANT_NODES_SQL,
        [thread_id],
        map_raw_node_row,
    )?;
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

fn resolve_parent_link(
    parent: NodeId,
    deleted_id: &str,
    deleted_primary: Option<NodeId>,
    id_map: &HashMap<String, NodeId>,
    spliced_parents: &HashMap<String, Option<NodeId>>,
) -> Option<NodeId> {
    let p_hex = parent.to_hex();
    if p_hex.as_str() == deleted_id {
        deleted_primary
    } else if let Some(&spliced) = spliced_parents.get(p_hex.as_str()) {
        spliced
    } else {
        Some(id_map.get(p_hex.as_str()).copied().unwrap_or(parent))
    }
}

fn resolve_non_fold_parents(
    parents: &[NodeId],
    deleted_id: &str,
    deleted_primary: Option<NodeId>,
    id_map: &HashMap<String, NodeId>,
    spliced_parents: &HashMap<String, Option<NodeId>>,
) -> Vec<NodeId> {
    let mut new_parents = Vec::with_capacity(parents.len());
    let mut seen = HashSet::new();
    for &p in parents {
        if let Some(mapped) =
            resolve_parent_link(p, deleted_id, deleted_primary, id_map, spliced_parents)
            && seen.insert(mapped)
        {
            new_parents.push(mapped);
        }
    }
    new_parents
}

enum FoldRewrite {
    SplicedOut {
        primary_parent: Option<NodeId>,
    },
    Rewritten {
        parents: Vec<NodeId>,
        payload: NodePayload,
    },
}

fn rewrite_branch_fold_node(
    store: &mut PostRewriteStore<'_, '_>,
    parents: &[NodeId],
    summary: String,
    folded_branch_head: NodeId,
    deleted_id: &str,
    deleted_primary: Option<NodeId>,
    id_map: &HashMap<String, NodeId>,
    spliced_parents: &HashMap<String, Option<NodeId>>,
) -> BistreResult<FoldRewrite> {
    let old_anc = parents
        .first()
        .copied()
        .filter(|p| *p != folded_branch_head);
    let new_anc = old_anc.and_then(|anc| {
        resolve_parent_link(anc, deleted_id, deleted_primary, id_map, spliced_parents)
    });
    let new_head = resolve_parent_link(
        folded_branch_head,
        deleted_id,
        deleted_primary,
        id_map,
        spliced_parents,
    );
    let Some(head) = new_head.filter(|h| new_anc != Some(*h)) else {
        return Ok(FoldRewrite::SplicedOut {
            primary_parent: new_anc,
        });
    };
    let folded_count = compute_folded_span_count(store, new_anc, head)?;
    if folded_count == 0 {
        return Ok(FoldRewrite::SplicedOut {
            primary_parent: new_anc,
        });
    }
    let mut new_parents = Vec::with_capacity(2);
    if let Some(anc) = new_anc {
        new_parents.push(anc);
    }
    new_parents.push(head);
    Ok(FoldRewrite::Rewritten {
        parents: new_parents,
        payload: NodePayload::BranchFold {
            summary,
            folded_branch_head: head,
            folded_count,
        },
    })
}

pub(super) fn rewrite_descendants(
    tx: &Transaction<'_>,
    thread_id: &str,
    deleted_id: &str,
    deleted_primary: Option<NodeId>,
    ordered: Vec<DagNode>,
) -> BistreResult<RewriteOutcome> {
    let doomed_old_ids: HashSet<String> = ordered
        .iter()
        .map(|n| n.id.to_hex().as_str().to_owned())
        .collect();
    let mut store = PostRewriteStore::new(tx, thread_id, deleted_id, doomed_old_ids, ordered.len());
    let mut id_map: HashMap<String, NodeId> = HashMap::with_capacity(ordered.len());
    let mut spliced_parents: HashMap<String, Option<NodeId>> = HashMap::new();
    let mut rewritten = Vec::with_capacity(ordered.len());

    for desc in ordered {
        let desc_hex = desc.id.to_hex().as_str().to_owned();
        let (new_parents, payload) = match std::sync::Arc::unwrap_or_clone(desc.payload) {
            NodePayload::BranchFold {
                summary,
                folded_branch_head,
                ..
            } => match rewrite_branch_fold_node(
                &mut store,
                &desc.parents,
                summary,
                folded_branch_head,
                deleted_id,
                deleted_primary,
                &id_map,
                &spliced_parents,
            )? {
                FoldRewrite::SplicedOut { primary_parent } => {
                    spliced_parents.insert(desc_hex, primary_parent);
                    continue;
                }
                FoldRewrite::Rewritten { parents, payload } => (parents, payload),
            },
            other => (
                resolve_non_fold_parents(
                    &desc.parents,
                    deleted_id,
                    deleted_primary,
                    &id_map,
                    &spliced_parents,
                ),
                other,
            ),
        };
        let new_node = DagNode::new(
            thread_id.to_owned(),
            new_parents,
            payload,
            desc.created_at_ms,
        )?;
        id_map.insert(desc_hex, new_node.id);
        store.insert_rewritten(new_node.clone());
        rewritten.push(new_node);
    }

    verify_rewritten_dag(&mut store, &rewritten)?;
    Ok(RewriteOutcome {
        rewritten,
        id_map,
        spliced_parents,
    })
}
