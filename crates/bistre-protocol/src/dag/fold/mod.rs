//! Pure, storage-independent Branch Folding engine over the Content-Addressed Node DAG.
//!
//! Replaces multi-tier compaction heuristics with deterministic fold-point selection,
//! content-addressed `NodePayload::BranchFold` nodes, active context projection, and
//! lossless branch unfolding.

pub mod plan;
pub mod summary;

use crate::{BistreError, BistreResult, DiagnosticKey};

use super::replay::project_folded_context_into;
use super::{DagNode, InMemoryDag, NodeId, NodePayload};

pub use plan::{default_dag_node_tokens, partition_dag_turn_groups, plan_branch_fold};
use plan::{plan_branch_fold_split, sum_tokens};
pub use summary::{
    DEFAULT_FOLD_SUMMARY_CHARS, MIN_FOLD_SUMMARY_CHARS, deterministic_fold_summary,
    truncate_summary_chars,
};
use summary::{summary_char_cap, truncate_summary_owned};

const FOLD_PROJECT_PREALLOC: usize = 128;
const INLINE_KEPT_CAP: usize = 16;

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

/// Outcome of executing [`fold_branch_in_dag`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FoldOutcome {
    /// Active context already fits within budget or has no foldable prefix.
    Unchanged {
        head_id: NodeId,
        projected_tokens: u64,
    },
    /// A new content-addressed `BranchFold` node was created and recent turns re-anchored.
    Folded {
        fold_node: Box<DagNode>,
        new_head_id: NodeId,
        reanchored_tail: Vec<DagNode>,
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

struct KeptIds {
    inline: [NodeId; INLINE_KEPT_CAP],
    inline_len: usize,
    overflow: Vec<NodeId>,
}

impl KeptIds {
    fn from_nodes(nodes: &[&DagNode]) -> Self {
        let mut inline = [NodeId::from_hash(blake3::Hash::from_bytes([0_u8; 32])); INLINE_KEPT_CAP];
        if nodes.len() <= INLINE_KEPT_CAP {
            for (dst, node) in inline.iter_mut().zip(nodes.iter()) {
                *dst = node.id;
            }
            Self {
                inline,
                inline_len: nodes.len(),
                overflow: Vec::new(),
            }
        } else {
            Self {
                inline,
                inline_len: 0,
                overflow: nodes.iter().map(|n| n.id).collect(),
            }
        }
    }

    fn as_slice(&self) -> &[NodeId] {
        if self.overflow.is_empty() {
            self.inline.get(..self.inline_len).unwrap_or_default()
        } else {
            self.overflow.as_slice()
        }
    }
}

fn reanchor_tail_in_dag(
    dag: &mut InMemoryDag,
    thread_id: &str,
    fold_node_id: NodeId,
    kept_ids: &[NodeId],
    ref_info: Option<(&str, i64)>,
) -> BistreResult<(Vec<DagNode>, NodeId)> {
    let mut cursor = fold_node_id;
    let mut reanchored = Vec::with_capacity(kept_ids.len());
    for kept_id in kept_ids {
        let old = dag
            .get(kept_id)
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        let payload = old.payload.clone();
        let ts = old.created_at_ms;
        let node = DagNode::new(thread_id.to_owned(), vec![cursor], payload, ts)?;
        cursor = node.id;
        dag.insert_verified(node.clone())?;
        reanchored.push(node);
    }
    if let Some((ref_name, ts)) = ref_info {
        dag.set_ref_in_place(thread_id, ref_name, cursor, ts)?;
    }
    Ok((reanchored, cursor))
}

/// Executes a deterministic branch fold inside `dag`, persisting the content-addressed
/// `BranchFold` node, re-anchoring kept tail nodes on top of it, and updating `req.ref_name`.
pub fn fold_branch_in_dag(
    dag: &mut InMemoryDag,
    req: &FoldBranchRequest<'_>,
    summarize: impl FnOnce(&[&DagNode], usize) -> String,
    token_fn: impl Fn(&DagNode) -> u64,
) -> BistreResult<FoldOutcome> {
    let mut active = Vec::with_capacity(dag.len().min(FOLD_PROJECT_PREALLOC));
    project_folded_context_into(dag, req.head_id, &mut active)?;
    let Some(split) = plan_branch_fold_split(&active, &req.budget, req.pinned_start, &token_fn)
    else {
        let pin_start = req
            .pinned_start
            .and_then(|pin| active.iter().position(|n| &n.id == pin))
            .unwrap_or(0);
        let visible_active = active.get(pin_start..).unwrap_or_default();
        return Ok(FoldOutcome::Unchanged {
            head_id: *req.head_id,
            projected_tokens: sum_tokens(visible_active, &token_fn),
        });
    };
    let to_fold = active
        .get(split.prefix_end..split.kept_start)
        .unwrap_or_default();
    let kept = active.get(split.kept_start..).unwrap_or_default();
    let retained_tokens = split.retained_tokens;
    let char_cap = summary_char_cap(&req.budget, retained_tokens);
    let bounded_summary = truncate_summary_owned(summarize(to_fold, char_cap), char_cap);
    let kept_ids = KeptIds::from_nodes(kept);
    drop(active);

    let fold_node = build_fold_node_from_parts(
        req.thread_id.to_owned(),
        split.fold_ancestor,
        split.folded_branch_head,
        split.folded_count,
        bounded_summary,
        req.created_at_ms,
    )?;
    let projected_tokens = retained_tokens.saturating_add(token_fn(&fold_node));
    let fold_node_id = fold_node.id;
    dag.insert_verified(fold_node.clone())?;
    let (reanchored_tail, cursor) = reanchor_tail_in_dag(
        dag,
        req.thread_id,
        fold_node_id,
        kept_ids.as_slice(),
        req.ref_name.map(|r| (r, req.created_at_ms)),
    )?;
    Ok(FoldOutcome::Folded {
        fold_node: Box::new(fold_node),
        new_head_id: cursor,
        reanchored_tail,
        projected_tokens,
    })
}
