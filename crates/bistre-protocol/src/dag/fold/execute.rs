//! Branch fold execution and tail re-anchoring inside [`InMemoryDag`].

use core::any::TypeId;
use std::sync::Arc;

use crate::{BistreError, BistreResult, DiagnosticKey};

use super::super::encoding::{
    compute_single_parent_node_id_with_kind_prefix, with_encode_scratch,
    write_single_parent_kind_prefix,
};
use super::super::replay::{ActiveSlots, ProjectedSlots, project_folded_active_slots_into};
use super::super::{DagNode, InMemoryDag, NodeId, NodeKind, NodeParents};
use super::plan::{
    FoldPlanDecision, FoldSplit, default_dag_node_tokens, plan_branch_fold_split, sum_tokens,
};
use super::plan_slots::{plan_branch_fold_split_from_slots, sum_tokens_slots};
use super::summary::{
    deterministic_fold_summary, deterministic_fold_summary_from_slots_with_json, summary_char_cap,
    truncate_summary_owned,
};
use super::{
    FoldBranchRequest, FoldOutcome, FoldProjection, build_fold_node_from_prehashed_payload,
    build_fold_node_with_prefix,
};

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

fn unchanged_projection(head_id: NodeId, projected_tokens: u64, slots: &[u32]) -> FoldProjection {
    FoldProjection {
        outcome: FoldOutcome::Unchanged {
            head_id,
            projected_tokens,
        },
        projected_slots: ProjectedSlots::from_slice(slots),
    }
}

fn resolve_fold_split<T: Fn(&DagNode) -> u64>(
    dag: &InMemoryDag,
    active_slots: &ActiveSlots,
    req: &FoldBranchRequest<'_>,
    use_default_tokens: bool,
    token_fn: &T,
) -> Result<FoldSplit, u64> {
    let slots = active_slots.as_slots();
    if use_default_tokens {
        match plan_branch_fold_split_from_slots(
            dag,
            slots,
            active_slots.total_folded_weight(),
            active_slots.total_default_tokens(),
            &req.budget,
            req.pinned_start,
        ) {
            FoldPlanDecision::Fits(tokens) => Err(tokens),
            FoldPlanDecision::Unfoldable => {
                let pin_start = req
                    .pinned_start
                    .and_then(|pin| dag.get_slot_index(pin))
                    .and_then(|pin_slot| slots.iter().position(|&s| s == pin_slot))
                    .unwrap_or(0);
                let tokens = if pin_start == 0 {
                    active_slots
                        .total_default_tokens()
                        .unwrap_or_else(|| sum_tokens_slots(dag, slots))
                } else {
                    sum_tokens_slots(dag, slots.get(pin_start..).unwrap_or_default())
                };
                Err(tokens)
            }
            FoldPlanDecision::Split(split) => Ok(split),
        }
    } else {
        let active_nodes = active_slots.resolve_nodes(dag);
        let active = active_nodes.as_slice();
        match plan_branch_fold_split(
            active,
            &req.budget,
            req.pinned_start,
            Some((dag, slots, active_slots.total_folded_weight())),
            token_fn,
        ) {
            FoldPlanDecision::Fits(tokens) => Err(tokens),
            FoldPlanDecision::Unfoldable => {
                let pin_start = req
                    .pinned_start
                    .and_then(|pin| active.iter().position(|n| &n.id == pin))
                    .unwrap_or(0);
                let visible = active.get(pin_start..).unwrap_or_default();
                Err(sum_tokens(visible, token_fn))
            }
            FoldPlanDecision::Split(split) => Ok(split),
        }
    }
}

struct FoldNodeBuild {
    node: DagNode,
    payload_digest: [u8; 32],
    prefix_len: usize,
    default_tokens: u64,
}

fn build_fold_node_for_split(
    dag: &InMemoryDag,
    buf: &mut Vec<u8>,
    req: &FoldBranchRequest<'_>,
    thread_id: Arc<str>,
    split: &FoldSplit,
    to_fold_slots: &[u32],
    char_cap: usize,
    custom_summary: Option<String>,
) -> BistreResult<FoldNodeBuild> {
    if let Some(bounded_summary) = custom_summary {
        let default_tokens = u64::try_from(bounded_summary.len().div_ceil(4))
            .unwrap_or(u64::MAX)
            .saturating_add(4);
        let (node, payload_digest, prefix_len) =
            build_fold_node_with_prefix(buf, req, thread_id, split, bounded_summary)?;
        return Ok(FoldNodeBuild {
            node,
            payload_digest,
            prefix_len,
            default_tokens,
        });
    }
    let bounded_summary = deterministic_fold_summary_from_slots_with_json(
        dag,
        to_fold_slots,
        split.folded_branch_head,
        split.folded_count,
        char_cap,
        buf,
    );
    let payload_digest = *blake3::hash(buf).as_bytes();
    let default_tokens = u64::try_from(bounded_summary.len().div_ceil(4))
        .unwrap_or(u64::MAX)
        .saturating_add(4);
    let (node, prefix_len) = build_fold_node_from_prehashed_payload(
        buf,
        req,
        thread_id,
        split,
        bounded_summary,
        payload_digest,
    );
    Ok(FoldNodeBuild {
        node,
        payload_digest,
        prefix_len,
        default_tokens,
    })
}

struct FoldCommitSpec<'a> {
    req: &'a FoldBranchRequest<'a>,
    split: &'a FoldSplit,
    fold_ancestor_slot: Option<u32>,
    folded_branch_head_slot: u32,
    to_fold_slots: &'a [u32],
    kept_slots: &'a [u32],
    char_cap: usize,
    use_default_tokens: bool,
}

fn commit_fold_and_reanchor<T: Fn(&DagNode) -> u64>(
    dag: &mut InMemoryDag,
    spec: &FoldCommitSpec<'_>,
    shared_thread_id: &Arc<str>,
    custom_summary: Option<String>,
    mut projected_slots: ProjectedSlots,
    token_fn: &T,
) -> BistreResult<FoldProjection> {
    with_encode_scratch(|buf| {
        let built = build_fold_node_for_split(
            dag,
            buf,
            spec.req,
            Arc::clone(shared_thread_id),
            spec.split,
            spec.to_fold_slots,
            spec.char_cap,
            custom_summary,
        )?;
        dag.reserve_additional(spec.kept_slots.len().saturating_add(1));
        let fold_tokens = if spec.use_default_tokens {
            built.default_tokens
        } else {
            token_fn(&built.node)
        };
        let projected_tokens = spec.split.retained_tokens.saturating_add(fold_tokens);
        let fold_node_id = built.node.id;
        let fold_slot_idx = dag.insert_fold_node_with_known_parents(
            built.node,
            spec.fold_ancestor_slot,
            spec.folded_branch_head_slot,
            spec.split.folded_count,
            built.default_tokens,
            built.payload_digest,
        )?;
        projected_slots.push(fold_slot_idx);
        let mut ctx = ReanchorContext {
            buf,
            prefix_len: built.prefix_len,
            thread_id: shared_thread_id,
            req: spec.req,
        };
        let (reanchored_tail_ids, cursor) = reanchor_tail_in_dag_with_scratch(
            dag,
            &mut ctx,
            (fold_slot_idx, fold_node_id),
            spec.kept_slots,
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
    let split = match resolve_fold_split(dag, &active_slots, req, use_default_tokens, &token_fn) {
        Ok(split) => split,
        Err(projected_tokens) => {
            return Ok(unchanged_projection(
                *req.head_id,
                projected_tokens,
                active_slots.as_slots(),
            ));
        }
    };
    let slots = active_slots.as_slots();
    let char_cap = summary_char_cap(&req.budget, split.retained_tokens);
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
    let projected_slots = if split.prefix_end == 0 {
        ProjectedSlots::new()
    } else {
        ProjectedSlots::from_slice(slots.get(..split.prefix_end).unwrap_or_default())
    };
    let shared_thread_id = dag
        .get_node_by_index(folded_branch_head_slot)
        .filter(|n| n.thread_id.as_ref() == req.thread_id)
        .map_or_else(|| Arc::from(req.thread_id), |n| Arc::clone(&n.thread_id));
    let spec = FoldCommitSpec {
        req,
        split: &split,
        fold_ancestor_slot,
        folded_branch_head_slot,
        to_fold_slots: slots
            .get(split.prefix_end..split.kept_start)
            .unwrap_or_default(),
        kept_slots: slots.get(split.kept_start..).unwrap_or_default(),
        char_cap,
        use_default_tokens,
    };
    commit_fold_and_reanchor(
        dag,
        &spec,
        &shared_thread_id,
        custom_summary,
        projected_slots,
        &token_fn,
    )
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
