//! Pure active context projection, lossless branch unfolding, and legacy record projection
//! over the Content-Addressed Node DAG.

use std::collections::HashSet;

use serde_json::json;

use crate::{BistreError, BistreResult, DiagnosticKey, NodeRecord, NodeRole};

use super::fold::{FoldPlan, build_branch_fold_node, reanchor_tail_in_dag};
use super::graph::MAX_DAG_TRAVERSAL_NODES;
use super::{DagNode, InMemoryDag, NodeId, NodePayload};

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
    let mut out = Vec::new();
    let mut visited = HashSet::new();
    let mut cursor = Some(head);
    while let Some(id) = cursor {
        if out.len() >= MAX_DAG_TRAVERSAL_NODES {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "dag_traversal_limit",
            ));
        }
        if !visited.insert(id) {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "dag_cycle_detected",
            ));
        }
        let node = dag
            .get(id)
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        out.push(node);
        cursor = match &node.payload {
            NodePayload::BranchFold {
                folded_branch_head, ..
            } => node.parents.first().filter(|p| *p != folded_branch_head),
            _ => node.parents.first(),
        };
    }
    out.reverse();
    Ok(out)
}

/// Losslessly replays the full unfolded history ending at `head` in chronological order.
///
/// Every `NodePayload::BranchFold` node is expanded via its `folded_branch_head` back to its
/// `fold_ancestor`, iteratively handling nested folds without recursion stack growth.
pub fn unfold_branch<'a>(dag: &'a InMemoryDag, head: &NodeId) -> BistreResult<Vec<&'a DagNode>> {
    let mut out = Vec::new();
    let mut visited = HashSet::new();
    let mut stack: Vec<(&NodeId, Option<&NodeId>)> = vec![(head, None)];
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
                stack.push((folded_branch_head, fold_stop));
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
    match &node.payload {
        NodePayload::Message {
            role,
            content,
            provider_meta_json,
            legacy_node_id,
            ..
        } => Some(NodeRecord {
            id: legacy_node_id
                .clone()
                .unwrap_or_else(|| node.id.as_str().to_owned()),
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
            let meta = json!({
                "compaction": true,
                "reversible": true,
                "dag_fold_node_id": node.id.as_str(),
                "folded_branch_head": folded_branch_head.as_str(),
                "compacted_count": folded_count,
            })
            .to_string();
            Some(NodeRecord {
                id: node.id.as_str().to_owned(),
                thread_id: node.thread_id.clone(),
                parent_id,
                role: NodeRole::CompactionSummary,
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

/// Projects active context records from `dag` at `ref_name` (such as `"folded"`), returning
/// `Ok(None)` when no ref exists so callers can fall back cleanly for legacy pre-fold threads.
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

/// Inputs for folding an explicit legacy node-ID span onto the Content-Addressed Node DAG.
#[derive(Debug, Clone, Copy)]
pub struct LegacyFoldSpanInput<'a> {
    pub thread_id: &'a str,
    pub folded_legacy_ids: &'a [&'a str],
    pub kept_legacy_ids: &'a [&'a str],
    pub ancestor_legacy_id: Option<&'a str>,
    pub summary: &'a str,
    pub created_at_ms: i64,
}

/// Materializes a content-addressed `NodePayload::BranchFold` node and re-anchored tail in `dag`
/// for a legacy compaction span, updating `dag_refs["folded"]`.
pub fn fold_legacy_span_in_dag(
    dag: &mut InMemoryDag,
    input: &LegacyFoldSpanInput<'_>,
) -> BistreResult<Option<(DagNode, Vec<DagNode>, NodeId)>> {
    let folded_ids: Vec<NodeId> = input
        .folded_legacy_ids
        .iter()
        .filter_map(|lid| dag.find_by_legacy_id(input.thread_id, lid))
        .map(|n| n.id.clone())
        .collect();
    let Some(folded_branch_head) = folded_ids.last().cloned() else {
        return Ok(None);
    };
    let fold_ancestor = input
        .ancestor_legacy_id
        .and_then(|aid| dag.find_by_legacy_id(input.thread_id, aid))
        .map(|n| n.id.clone());
    let kept_payloads: Vec<(NodePayload, i64)> = input
        .kept_legacy_ids
        .iter()
        .filter_map(|lid| dag.find_by_legacy_id(input.thread_id, lid))
        .map(|n| (n.payload.clone(), n.created_at_ms))
        .collect();
    let plan = FoldPlan {
        fold_ancestor,
        folded_branch_head,
        folded_count: u32::try_from(folded_ids.len()).unwrap_or(u32::MAX),
        folded_node_ids: folded_ids,
        kept_node_ids: Vec::new(),
    };
    let fold_node = build_branch_fold_node(
        input.thread_id.to_owned(),
        &plan,
        input.summary.to_owned(),
        input.created_at_ms,
    )?;
    dag.insert(fold_node.clone())?;
    let (reanchored, cursor) = reanchor_tail_in_dag(
        dag,
        input.thread_id,
        fold_node.id.clone(),
        kept_payloads,
        Some(("folded", input.created_at_ms)),
    )?;
    Ok(Some((fold_node, reanchored, cursor)))
}
