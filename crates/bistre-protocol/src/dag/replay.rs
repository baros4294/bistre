//! Pure active context projection, lossless branch unfolding, and legacy record projection
//! over the Content-Addressed Node DAG.

use serde_json::json;

use crate::{BistreError, BistreResult, DiagnosticKey, NodeRecord, NodeRole};

use super::graph::{MAX_DAG_TRAVERSAL_NODES, NO_PARENT_IDX};
use super::{DagNode, InMemoryDag, NodeId, NodeIdRefSet, NodePayload};

const MAX_PREALLOC_PROJECTION: usize = 32;

/// Projects the active context window ending at `head` in chronological (root-to-head) order
/// into caller-provided scratch buffer `out`.
pub fn project_folded_context_into<'a>(
    dag: &'a InMemoryDag,
    head: &NodeId,
    out: &mut Vec<&'a DagNode>,
) -> BistreResult<()> {
    out.clear();
    let max_nodes = dag.len().min(MAX_DAG_TRAVERSAL_NODES);
    let mut cursor = dag
        .get_slot_index(head)
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
    while cursor != NO_PARENT_IDX {
        if out.len() >= max_nodes {
            let detail = if out.len() >= MAX_DAG_TRAVERSAL_NODES {
                "dag_traversal_limit"
            } else {
                "dag_cycle_detected"
            };
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                detail,
            ));
        }
        let (node, primary_parent_idx) = dag
            .get_by_index(cursor)
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        out.push(node);
        cursor = match &node.payload {
            NodePayload::BranchFold {
                folded_branch_head, ..
            } => {
                if node.parents.first() == Some(folded_branch_head) {
                    NO_PARENT_IDX
                } else {
                    primary_parent_idx
                }
            }
            _ => primary_parent_idx,
        };
    }
    out.reverse();
    Ok(())
}

/// Projects the active context window ending at `head` in chronological (root-to-head) order.
///
/// Follows primary-parent links (`parents[0]`). When a `NodePayload::BranchFold` node is
/// encountered:
/// - If `parents[0] == folded_branch_head` (root fold), traversal stops at the fold node.
/// - Otherwise `parents[0]` is the preserved `fold_ancestor` (e.g. pinned prefix) and traversal
///   continues through it while skipping the folded branch behind `folded_branch_head`.
pub fn project_folded_context<'a>(
    dag: &'a InMemoryDag,
    head: &NodeId,
) -> BistreResult<Vec<&'a DagNode>> {
    let mut out = Vec::with_capacity(dag.len().min(MAX_PREALLOC_PROJECTION));
    project_folded_context_into(dag, head, &mut out)?;
    Ok(out)
}

/// Losslessly replays the full unfolded history ending at `head` in chronological order.
///
/// Every `NodePayload::BranchFold` node is expanded via its `folded_branch_head` back to its
/// `fold_ancestor`, iteratively handling nested folds without recursion stack growth.
pub fn unfold_branch<'a>(dag: &'a InMemoryDag, head: &NodeId) -> BistreResult<Vec<&'a DagNode>> {
    unfold_branch_until(dag, head, None)
}

/// Losslessly replays the unfolded history ending at `head` in chronological order, stopping
/// before `stop_at` (exclusive) when provided.
///
/// Every `NodePayload::BranchFold` node encountered along the span is expanded via its
/// `folded_branch_head` back to its `fold_ancestor`, iteratively handling nested folds without
/// recursion stack growth.
pub fn unfold_branch_until<'a>(
    dag: &'a InMemoryDag,
    head: &NodeId,
    stop_at: Option<&NodeId>,
) -> BistreResult<Vec<&'a DagNode>> {
    let mut out = Vec::new();
    let mut visited = NodeIdRefSet::default();
    let mut stack: Vec<(&NodeId, Option<&NodeId>)> = vec![(head, stop_at)];
    while let Some((mut cursor, stop_at)) = stack.pop() {
        while Some(cursor) != stop_at {
            if out.len() >= MAX_DAG_TRAVERSAL_NODES {
                return Err(BistreError::with_detail(
                    DiagnosticKey::InvalidInput,
                    "dag_traversal_limit",
                ));
            }
            if !visited.insert(cursor) {
                return Err(BistreError::with_detail(
                    DiagnosticKey::InvalidInput,
                    "dag_cycle_detected",
                ));
            }
            let node = dag
                .get(cursor)
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            if let NodePayload::BranchFold {
                folded_branch_head, ..
            } = &node.payload
            {
                let fold_stop = node.parents.first().filter(|p| *p != folded_branch_head);
                if let Some(anc) = fold_stop
                    && Some(anc) != stop_at
                {
                    stack.push((anc, stop_at));
                }
                stack.push((folded_branch_head, fold_stop.or(stop_at)));
                break;
            }
            out.push(node);
            match node.parents.first() {
                Some(parent) => cursor = parent,
                None => break,
            }
        }
    }
    out.reverse();
    Ok(out)
}

/// Projects a [`DagNode`] (`Message` or `BranchFold`) into a [`NodeRecord`] for prompt assembly.
#[must_use]
pub fn dag_node_to_record(node: &DagNode, parent_id: Option<String>) -> Option<NodeRecord> {
    let node_id_hex = node.id.to_hex();
    match &node.payload {
        NodePayload::Message {
            role,
            content,
            provider_meta_json,
            ..
        } => Some(NodeRecord {
            id: node_id_hex.as_str().to_owned(),
            thread_id: node.thread_id.clone(),
            parent_id,
            role: *role,
            content: content.clone(),
            provider_meta_json: provider_meta_json.clone(),
            created_at_ms: node.created_at_ms,
        }),
        NodePayload::BranchFold {
            summary,
            folded_branch_head,
            folded_count,
        } => {
            let folded_hex = folded_branch_head.to_hex();
            let meta = json!({
                "branch_fold": true,
                "reversible": true,
                "dag_fold_node_id": node_id_hex.as_str(),
                "folded_branch_head": folded_hex.as_str(),
                "folded_count": folded_count,
            })
            .to_string();
            Some(NodeRecord {
                id: node_id_hex.as_str().to_owned(),
                thread_id: node.thread_id.clone(),
                parent_id,
                role: NodeRole::System,
                content: summary.clone(),
                provider_meta_json: Some(meta),
                created_at_ms: node.created_at_ms,
            })
        }
        _ => None,
    }
}

/// Converts a projected sequence of [`DagNode`]s into linear [`NodeRecord`]s with parent links.
#[must_use]
pub fn project_dag_nodes_to_records(nodes: &[&DagNode]) -> Vec<NodeRecord> {
    let mut out = Vec::with_capacity(nodes.len());
    let mut prev_id: Option<String> = None;
    for node in nodes {
        if let Some(rec) = dag_node_to_record(node, prev_id.clone()) {
            prev_id = Some(rec.id.clone());
            out.push(rec);
        }
    }
    out
}

/// Projects active context records from `dag` at `ref_name` (such as `"main"`), returning
/// `Ok(None)` when no ref exists for `thread_id`.
pub fn project_dag_ref_records(
    dag: &InMemoryDag,
    thread_id: &str,
    ref_name: &str,
) -> BistreResult<Option<Vec<NodeRecord>>> {
    let Some(dag_ref) = dag.get_ref(thread_id, ref_name) else {
        return Ok(None);
    };
    let projected = project_folded_context(dag, &dag_ref.head_node_id)?;
    Ok(Some(project_dag_nodes_to_records(&projected)))
}
