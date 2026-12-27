//! Pure, storage-independent Branch Folding engine over the Content-Addressed Node DAG.
//!
//! Replaces multi-tier compaction heuristics with deterministic fold-point selection,
//! content-addressed `NodePayload::BranchFold` nodes, active context projection, and
//! lossless branch unfolding.

pub mod plan;
pub mod summary;

use core::any::TypeId;
use std::sync::Arc;

use crate::{BistreError, BistreResult, DiagnosticKey};

use super::encoding::{
    compute_node_id_with_prefix_digest, compute_payload_digest_into,
    compute_single_parent_node_id_with_kind_prefix, with_encode_scratch,
    write_single_parent_kind_prefix, write_thread_prefix,
};
use super::replay::{ActiveSlots, ProjectedSlots, project_folded_active_slots_into};
use super::{DagNode, InMemoryDag, NodeId, NodeKind, NodeParents, NodePayload};

use plan::{
    FoldPlanDecision, FoldSplit, plan_branch_fold_split, plan_branch_fold_split_from_slots,
    sum_tokens, sum_tokens_slots,
};
pub use plan::{default_dag_node_tokens, partition_dag_turn_groups, plan_branch_fold};
pub use summary::{
    DEFAULT_FOLD_SUMMARY_CHARS, MIN_FOLD_SUMMARY_CHARS, deterministic_fold_summary,
    truncate_summary_chars,
};
use summary::{
    deterministic_fold_summary_from_slots_with_json, summary_char_cap, truncate_summary_owned,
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

struct ReanchorContext<'a> {
    buf: &'a mut Vec<u8>,
    prefix_len: usize,
    thread_id: &'a Arc<str>,
    req: &'a FoldBranchRequest<'a>,
}

#[inline]
fn type_id_of_val<U: 'static>(_: U) -> TypeId {
    TypeId::of::<U>()
}

#[inline]
fn is_default_token_fn<T: 'static>() -> bool {
    TypeId::of::<T>() == type_id_of_val(default_dag_node_tokens)
}

#[inline]
fn is_default_summarizer<S: 'static>() -> bool {
    TypeId::of::<S>() == type_id_of_val(deterministic_fold_summary)
}

fn reanchor_tail_in_dag_with_scratch(
    dag: &mut InMemoryDag,
    ctx: &mut ReanchorContext<'_>,
    fold_anchor: (u32, NodeId),
    kept_slots: &[u32],
    projected_slots: &mut ProjectedSlots,
) -> BistreResult<(Vec<(NodeId, NodeId)>, NodeId)> {
    let (mut cursor_slot, mut cursor) = fold_anchor;
    let mut reanchored_ids = Vec::with_capacity(kept_slots.len());
    let mut cached_kind: Option<(NodeKind, usize)> = None;
    for &kept_slot in kept_slots {
        let old = dag
            .get_node_by_index(kept_slot)
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        let old_meta = *dag
            .get_meta_ref_by_index(kept_slot)
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        let old_summary_line = dag
            .get_summary_line_by_index(kept_slot)
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        let payload_digest = *dag
            .get_payload_digest_by_index(kept_slot)
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        let old_id = old.id;
        let kind = old.kind;
        let ts = old.created_at_ms;
        let payload = Arc::clone(&old.payload);
        let parent_id = cursor;
        let kind_prefix_len = match cached_kind {
            Some((prev_kind, len)) if prev_kind == kind => len,
            _ => {
                let len = write_single_parent_kind_prefix(ctx.buf, ctx.prefix_len, kind);
                cached_kind = Some((kind, len));
                len
            }
        };
        let new_id = compute_single_parent_node_id_with_kind_prefix(
            ctx.buf,
            kind_prefix_len,
            &parent_id,
            &payload_digest,
        );
        let node = DagNode {
            id: new_id,
            thread_id: Arc::clone(ctx.thread_id),
            parents: NodeParents::one(parent_id),
            kind,
            payload,
            created_at_ms: ts,
        };
        cursor_slot = dag.insert_reanchored_tail_at_slot(
            node,
            cursor_slot,
            parent_id,
            old_meta,
            old_summary_line,
            payload_digest,
        )?;
        projected_slots.push(cursor_slot);
        cursor = new_id;
        reanchored_ids.push((old_id, new_id));
    }
    if let Some(ref_name) = ctx.req.ref_name {
        dag.set_ref_at_known_slot(
            ctx.req.thread_id,
            ref_name,
            cursor_slot,
            cursor,
            ctx.req.created_at_ms,
        )?;
    }
    Ok((reanchored_ids, cursor))
}

/// Executes a deterministic branch fold inside `dag` and emits the active projected slots
/// directly from the preserved prefix, new fold node, and re-anchored tail in one pass.
pub fn fold_and_project_branch_in_dag<S, T>(
    dag: &mut InMemoryDag,
    req: &FoldBranchRequest<'_>,
    summarize: S,
    token_fn: T,
) -> BistreResult<FoldProjection>
where
    S: FnOnce(&[&DagNode], usize) -> String + 'static,
    T: Fn(&DagNode) -> u64 + 'static,
{
    let use_default_tokens = is_default_token_fn::<T>();
    let use_default_summary = is_default_summarizer::<S>();
    let mut active_slots = ActiveSlots::new();
    project_folded_active_slots_into(dag, req.head_id, &mut active_slots)?;
    let slots = active_slots.as_slots();

    let split = if use_default_tokens {
        match plan_branch_fold_split_from_slots(
            dag,
            slots,
            active_slots.total_folded_weight(),
            active_slots.total_default_tokens(),
            &req.budget,
            req.pinned_start,
        ) {
            FoldPlanDecision::Fits(projected_tokens) => {
                let projected_slots = ProjectedSlots::from_slice(slots);
                return Ok(FoldProjection {
                    outcome: FoldOutcome::Unchanged {
                        head_id: *req.head_id,
                        projected_tokens,
                    },
                    projected_slots,
                });
            }
            FoldPlanDecision::Unfoldable => {
                let pin_start = req
                    .pinned_start
                    .and_then(|pin| dag.get_slot_index(pin))
                    .and_then(|pin_slot| slots.iter().position(|&s| s == pin_slot))
                    .unwrap_or(0);
                let projected_tokens = if pin_start == 0 {
                    active_slots
                        .total_default_tokens()
                        .unwrap_or_else(|| sum_tokens_slots(dag, slots))
                } else {
                    sum_tokens_slots(dag, slots.get(pin_start..).unwrap_or_default())
                };
                let projected_slots = ProjectedSlots::from_slice(slots);
                return Ok(FoldProjection {
                    outcome: FoldOutcome::Unchanged {
                        head_id: *req.head_id,
                        projected_tokens,
                    },
                    projected_slots,
                });
            }
            FoldPlanDecision::Split(split) => split,
        }
    } else {
        let active_nodes = active_slots.resolve_nodes(dag);
        let active = active_nodes.as_slice();
        match plan_branch_fold_split(
            active,
            &req.budget,
            req.pinned_start,
            Some((dag, slots, active_slots.total_folded_weight())),
            &token_fn,
        ) {
            FoldPlanDecision::Fits(projected_tokens) => {
                let projected_slots = ProjectedSlots::from_slice(slots);
                return Ok(FoldProjection {
                    outcome: FoldOutcome::Unchanged {
                        head_id: *req.head_id,
                        projected_tokens,
                    },
                    projected_slots,
                });
            }
            FoldPlanDecision::Unfoldable => {
                let pin_start = req
                    .pinned_start
                    .and_then(|pin| active.iter().position(|n| &n.id == pin))
                    .unwrap_or(0);
                let visible_active = active.get(pin_start..).unwrap_or_default();
                let projected_tokens = sum_tokens(visible_active, &token_fn);
                let projected_slots = ProjectedSlots::from_slice(slots);
                return Ok(FoldProjection {
                    outcome: FoldOutcome::Unchanged {
                        head_id: *req.head_id,
                        projected_tokens,
                    },
                    projected_slots,
                });
            }
            FoldPlanDecision::Split(split) => split,
        }
    };

    let retained_tokens = split.retained_tokens;
    let char_cap = summary_char_cap(&req.budget, retained_tokens);
    let custom_summary = if use_default_summary {
        None
    } else {
        let active_nodes = active_slots.resolve_nodes(dag);
        let to_fold = active_nodes
            .get(split.prefix_end..split.kept_start)
            .unwrap_or_default();
        Some(truncate_summary_owned(
            summarize(to_fold, char_cap),
            char_cap,
        ))
    };
    let fold_ancestor_slot = split
        .prefix_end
        .checked_sub(1)
        .and_then(|idx| slots.get(idx).copied());
    let folded_branch_head_slot = split
        .kept_start
        .checked_sub(1)
        .and_then(|idx| slots.get(idx).copied())
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
    let mut projected_slots = if split.prefix_end == 0 {
        ProjectedSlots::new()
    } else {
        ProjectedSlots::from_slice(slots.get(..split.prefix_end).unwrap_or_default())
    };
    let kept_slots = slots.get(split.kept_start..).unwrap_or_default();
    let shared_thread_id = dag
        .get_node_by_index(folded_branch_head_slot)
        .filter(|n| n.thread_id.as_ref() == req.thread_id)
        .map_or_else(|| Arc::from(req.thread_id), |n| Arc::clone(&n.thread_id));

    with_encode_scratch(|buf| {
        let (fold_node, fold_payload_digest, prefix_len, fold_default_tokens) =
            if let Some(bounded_summary) = custom_summary {
                let fold_default_tokens = u64::try_from(bounded_summary.len().div_ceil(4))
                    .unwrap_or(u64::MAX)
                    .saturating_add(4);
                let (node, digest, p_len) = build_fold_node_with_prefix(
                    buf,
                    req,
                    Arc::clone(&shared_thread_id),
                    &split,
                    bounded_summary,
                )?;
                (node, digest, p_len, fold_default_tokens)
            } else {
                let to_fold_slots = slots
                    .get(split.prefix_end..split.kept_start)
                    .unwrap_or_default();
                let bounded_summary = deterministic_fold_summary_from_slots_with_json(
                    dag,
                    to_fold_slots,
                    split.folded_branch_head,
                    split.folded_count,
                    char_cap,
                    buf,
                );
                let payload_digest = *blake3::hash(buf).as_bytes();
                let fold_default_tokens = u64::try_from(bounded_summary.len().div_ceil(4))
                    .unwrap_or(u64::MAX)
                    .saturating_add(4);
                let (node, p_len) = build_fold_node_from_prehashed_payload(
                    buf,
                    req,
                    Arc::clone(&shared_thread_id),
                    &split,
                    bounded_summary,
                    payload_digest,
                );
                (node, payload_digest, p_len, fold_default_tokens)
            };

        dag.reserve_additional(kept_slots.len().saturating_add(1));

        let fold_tokens = if use_default_tokens {
            fold_default_tokens
        } else {
            token_fn(&fold_node)
        };
        let projected_tokens = retained_tokens.saturating_add(fold_tokens);
        let fold_node_id = fold_node.id;
        let fold_slot_idx = dag.insert_fold_node_with_known_parents(
            fold_node,
            fold_ancestor_slot,
            folded_branch_head_slot,
            split.folded_count,
            fold_default_tokens,
            fold_payload_digest,
        )?;
        projected_slots.push(fold_slot_idx);
        let mut ctx = ReanchorContext {
            buf,
            prefix_len,
            thread_id: &shared_thread_id,
            req,
        };
        let (reanchored_tail_ids, cursor) = reanchor_tail_in_dag_with_scratch(
            dag,
            &mut ctx,
            (fold_slot_idx, fold_node_id),
            kept_slots,
            &mut projected_slots,
        )?;
        Ok(FoldProjection {
            outcome: FoldOutcome::Folded {
                fold_node_id,
                new_head_id: cursor,
                reanchored_tail_ids,
                projected_tokens,
            },
            projected_slots,
        })
    })
}

/// Executes a deterministic branch fold inside `dag`, persisting the content-addressed
/// `BranchFold` node, re-anchoring kept tail nodes on top of it, and updating `req.ref_name`.
pub fn fold_branch_in_dag<S, T>(
    dag: &mut InMemoryDag,
    req: &FoldBranchRequest<'_>,
    summarize: S,
    token_fn: T,
) -> BistreResult<FoldOutcome>
where
    S: FnOnce(&[&DagNode], usize) -> String + 'static,
    T: Fn(&DagNode) -> u64 + 'static,
{
    fold_and_project_branch_in_dag(dag, req, summarize, token_fn).map(|proj| proj.outcome)
}
