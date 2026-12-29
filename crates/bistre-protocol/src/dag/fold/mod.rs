//! Pure, storage-independent Branch Folding engine over the Content-Addressed Node DAG.
//!
//! Replaces multi-tier compaction heuristics with deterministic fold-point selection,
//! content-addressed `NodePayload::BranchFold` nodes, active context projection, and
//! lossless branch unfolding.

mod execute;
pub mod plan;
mod plan_slots;
pub mod summary;

use std::sync::Arc;

use crate::BistreResult;

use super::encoding::{
    compute_node_id_with_prefix_digest, compute_payload_digest_into, write_thread_prefix,
};
use super::replay::ProjectedSlots;
use super::{DagNode, NodeId, NodeKind, NodeParents, NodePayload};
use plan::FoldSplit;

pub use execute::{fold_and_project_branch_in_dag, fold_branch_in_dag};
pub use plan::{default_dag_node_tokens, partition_dag_turn_groups, plan_branch_fold};
pub use summary::{
    DEFAULT_FOLD_SUMMARY_CHARS, MIN_FOLD_SUMMARY_CHARS, deterministic_fold_summary,
    truncate_summary_chars,
};

/// Deterministic context-budget parameters controlling branch folding.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FoldBudget {
    /// Strict target upper bound in tokens for the projected active context (0 = force fold by tail budget).
    pub max_context_tokens: u64,
    /// Verbatim token budget preserved at the recent tail of the branch.
    pub keep_recent_tokens: u64,
    /// Minimum number of recent atomic turn groups preserved verbatim at the tail.
    pub min_recent_groups: usize,
    /// Maximum characters permitted in the fold summary body.
    pub max_summary_chars: usize,
}

impl FoldBudget {
    /// Builds a deterministic fold budget scaled for a context window of `max_context_tokens`.
    #[must_use]
    pub fn for_window(max_context_tokens: u64) -> Self {
        let keep_recent = (max_context_tokens / 4).max(1);
        Self {
            max_context_tokens,
            keep_recent_tokens: keep_recent,
            min_recent_groups: 2,
            max_summary_chars: DEFAULT_FOLD_SUMMARY_CHARS,
        }
    }

    /// Builds an explicit fold budget with custom recent-tail retention.
    #[must_use]
    pub const fn with_recent(
        max_context_tokens: u64,
        keep_recent_tokens: u64,
        min_recent_groups: usize,
    ) -> Self {
        Self {
            max_context_tokens,
            keep_recent_tokens,
            min_recent_groups,
            max_summary_chars: DEFAULT_FOLD_SUMMARY_CHARS,
        }
    }
}

/// Deterministic fold plan produced by [`plan_branch_fold`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FoldPlan {
    /// Preserved ancestor immediately preceding the folded span (e.g. pinned prefix), if any.
    pub fold_ancestor: Option<NodeId>,
    /// Content-addressed head of the folded span.
    pub folded_branch_head: NodeId,
    /// Chronological IDs of active nodes collapsed into the fold.
    pub folded_node_ids: Vec<NodeId>,
    /// Chronological IDs of recent tail nodes re-anchored after the fold.
    pub kept_node_ids: Vec<NodeId>,
    /// Cumulative number of original nodes covered by this fold.
    pub folded_count: u32,
}

/// Input parameters for [`fold_branch_in_dag`].
#[derive(Debug, Clone, Copy)]
pub struct FoldBranchRequest<'a> {
    pub thread_id: &'a str,
    pub head_id: &'a NodeId,
    pub budget: FoldBudget,
    pub pinned_start: Option<&'a NodeId>,
    pub ref_name: Option<&'a str>,
    pub created_at_ms: i64,
}

/// Result of executing [`fold_and_project_branch_in_dag`], pairing the fold outcome with the
/// directly emitted chronological active projected slots without a second graph walk.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FoldProjection {
    pub outcome: FoldOutcome,
    pub projected_slots: ProjectedSlots,
}

/// Outcome of executing a branch fold over a DAG branch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FoldOutcome {
    /// Active context already fits within budget or has no foldable prefix.
    Unchanged {
        head_id: NodeId,
        projected_tokens: u64,
    },
    /// A new content-addressed `BranchFold` node was created and recent turns re-anchored.
    Folded {
        fold_node_id: NodeId,
        new_head_id: NodeId,
        reanchored_tail_ids: Vec<(NodeId, NodeId)>,
        projected_tokens: u64,
    },
}

fn build_fold_node_from_parts(
    thread_id: String,
    fold_ancestor: Option<NodeId>,
    folded_branch_head: NodeId,
    folded_count: u32,
    summary: String,
    created_at_ms: i64,
) -> BistreResult<DagNode> {
    let mut parents = Vec::with_capacity(2);
    if let Some(anc) = fold_ancestor
        && anc != folded_branch_head
    {
        parents.push(anc);
    }
    parents.push(folded_branch_head);
    let payload = NodePayload::BranchFold {
        summary,
        folded_branch_head,
        folded_count,
    };
    DagNode::new(thread_id, parents, payload, created_at_ms)
}

/// Builds a content-addressed [`DagNode`] with `NodePayload::BranchFold` linking
/// `fold_ancestor` (when present) and `folded_branch_head`.
pub fn build_branch_fold_node(
    thread_id: String,
    plan: &FoldPlan,
    summary: String,
    created_at_ms: i64,
) -> BistreResult<DagNode> {
    build_fold_node_from_parts(
        thread_id,
        plan.fold_ancestor,
        plan.folded_branch_head,
        plan.folded_count,
        summary,
        created_at_ms,
    )
}

#[inline]
fn build_fold_node_from_prehashed_payload(
    buf: &mut Vec<u8>,
    req: &FoldBranchRequest<'_>,
    thread_id: Arc<str>,
    split: &FoldSplit,
    summary: String,
    payload_digest: [u8; 32],
) -> (DagNode, usize) {
    let parents = match split.fold_ancestor {
        Some(anc) if anc != split.folded_branch_head => {
            NodeParents::two(anc, split.folded_branch_head)
        }
        _ => NodeParents::one(split.folded_branch_head),
    };
    let payload = NodePayload::BranchFold {
        summary,
        folded_branch_head: split.folded_branch_head,
        folded_count: split.folded_count,
    };
    let prefix_len = write_thread_prefix(buf, req.thread_id);
    let id = compute_node_id_with_prefix_digest(
        buf,
        prefix_len,
        NodeKind::BranchFold,
        &parents,
        &payload_digest,
    );
    (
        DagNode {
            id,
            thread_id,
            parents,
            kind: NodeKind::BranchFold,
            payload: Arc::new(payload),
            created_at_ms: req.created_at_ms,
        },
        prefix_len,
    )
}

fn build_fold_node_with_prefix(
    buf: &mut Vec<u8>,
    req: &FoldBranchRequest<'_>,
    thread_id: Arc<str>,
    split: &FoldSplit,
    summary: String,
) -> BistreResult<(DagNode, [u8; 32], usize)> {
    let parents = match split.fold_ancestor {
        Some(anc) if anc != split.folded_branch_head => {
            NodeParents::two(anc, split.folded_branch_head)
        }
        _ => NodeParents::one(split.folded_branch_head),
    };
    let payload = NodePayload::BranchFold {
        summary,
        folded_branch_head: split.folded_branch_head,
        folded_count: split.folded_count,
    };
    let payload_digest = compute_payload_digest_into(buf, &payload)?;
    let prefix_len = write_thread_prefix(buf, req.thread_id);
    let id = compute_node_id_with_prefix_digest(
        buf,
        prefix_len,
        NodeKind::BranchFold,
        &parents,
        &payload_digest,
    );
    Ok((
        DagNode {
            id,
            thread_id,
            parents,
            kind: NodeKind::BranchFold,
            payload: Arc::new(payload),
            created_at_ms: req.created_at_ms,
        },
        payload_digest,
        prefix_len,
    ))
}
