//! Deterministic fold-point planning, atomic turn-group partitioning, and token estimation
//! over active DAG context slices.

use serde::Deserialize;
use serde::de::IgnoredAny;

use crate::NodeRole;

use super::super::{DagNode, InMemoryDag, NodeId, NodeKind, NodePayload};
use super::plan_slots::cumulative_folded_count_from_slots;
use super::summary::MIN_FOLD_SUMMARY_CHARS;
use super::{FoldBudget, FoldPlan};

/// Deterministic storage-independent token estimator for a [`DagNode`] (`ceil(bytes / 4) + 4`).
#[must_use]
#[inline]
pub fn default_dag_node_tokens(node: &DagNode) -> u64 {
    let bytes: usize = match node.payload.as_ref() {
        NodePayload::Message {
            content,
            provider_meta_json,
            ..
        } => content
            .len()
            .saturating_add(provider_meta_json.as_deref().map_or(0, str::len)),
        NodePayload::BranchFold { summary, .. } => summary.len(),
        NodePayload::Plan {
            title, body_json, ..
        } => title.len().saturating_add(body_json.len()),
        NodePayload::ToolCall {
            tool_name,
            input_json,
            output_json,
            ..
        } => tool_name
            .len()
            .saturating_add(input_json.len())
            .saturating_add(output_json.len()),
        NodePayload::Artifact {
            filename,
            extracted_text,
            ..
        } => filename.len().saturating_add(extracted_text.len()),
        NodePayload::Diff { file_path, .. } => file_path.len(),
        NodePayload::SessionMeta { key, value } => key.len().saturating_add(value.len()),
    };
    u64::try_from(bytes.div_ceil(4))
        .unwrap_or(u64::MAX)
        .saturating_add(4)
}

#[inline]
fn dag_node_is_tool_result(node: &DagNode) -> bool {
    matches!(
        node.payload.as_ref(),
        NodePayload::Message {
            role: NodeRole::Tool,
            ..
        }
    )
}

#[derive(Deserialize)]
struct ToolCallsProbe {
    #[serde(default)]
    tool_calls: Option<Vec<IgnoredAny>>,
}

fn dag_node_has_tool_calls(node: &DagNode) -> bool {
    let NodePayload::Message {
        role: NodeRole::Assistant,
        provider_meta_json: Some(raw),
        ..
    } = node.payload.as_ref()
    else {
        return false;
    };
    if !raw.contains("\"tool_calls\"") {
        return false;
    }
    let Ok(probe) = serde_json::from_str::<ToolCallsProbe>(raw) else {
        return false;
    };
    probe.tool_calls.is_some_and(|a| !a.is_empty())
}

/// Partitions `nodes` into atomic turn groups `[start, end)` so an assistant turn with
/// tool calls is never separated from its immediately following `NodeRole::Tool` results.
#[must_use]
pub fn partition_dag_turn_groups(nodes: &[&DagNode]) -> Vec<(usize, usize)> {
    let mut groups: Vec<(usize, usize)> = Vec::with_capacity(nodes.len());
    let mut i = 0_usize;
    while let Some(&node) = nodes.get(i) {
        if dag_node_is_tool_result(node) {
            if let Some((_, end)) = groups.last_mut() {
                *end = i.saturating_add(1);
            } else {
                groups.push((i, i.saturating_add(1)));
            }
            i = i.saturating_add(1);
            continue;
        }
        let start = i;
        i = i.saturating_add(1);
        if dag_node_has_tool_calls(node) {
            while nodes.get(i).is_some_and(|n| dag_node_is_tool_result(n)) {
                i = i.saturating_add(1);
            }
        }
        groups.push((start, i));
    }
    groups
}

#[inline]
pub(super) fn sum_tokens<F: Fn(&DagNode) -> u64>(nodes: &[&DagNode], token_fn: &F) -> u64 {
    nodes
        .iter()
        .fold(0_u64, |acc, n| acc.saturating_add(token_fn(n)))
}

pub(super) fn cumulative_folded_count(nodes: &[&DagNode]) -> u32 {
    nodes.iter().fold(0_u32, |acc, n| match n.payload.as_ref() {
        NodePayload::BranchFold { folded_count, .. } => acc.saturating_add(*folded_count),
        _ => acc.saturating_add(1),
    })
}

#[inline]
pub(super) fn summary_floor_tokens() -> u64 {
    u64::try_from(MIN_FOLD_SUMMARY_CHARS / 4 + 4).unwrap_or(20)
}

#[inline]
fn min_split_index(len: usize, is_branch_fold: impl Fn(usize) -> bool) -> usize {
    let mut idx = len;
    while idx > 0 {
        idx -= 1;
        if is_branch_fold(idx) {
            return idx.saturating_add(1);
        }
    }
    1
}

/// Selects a split index over `len` foldable items, keeping atomic turn groups intact and
/// requiring every existing `BranchFold` to stay in the folded prefix (`split_idx >= min_split`).
pub(super) fn select_split_index(
    len: usize,
    budget: &FoldBudget,
    tail_token_cap: Option<u64>,
    is_branch_fold: impl Fn(usize) -> bool,
    item_meta: impl Fn(usize) -> Option<(u64, u32, bool)>,
) -> Option<(usize, u64, u32)> {
    if len < 2 {
        return None;
    }
    let min_split = min_split_index(len, is_branch_fold);
    if min_split >= len {
        return None;
    }
    let min_groups = budget.min_recent_groups;
    let effective_keep = tail_token_cap.map_or(budget.keep_recent_tokens, |cap| {
        budget.keep_recent_tokens.min(cap)
    });
    let (mut kept_tokens, mut kept_groups, mut kept_weight, mut split_idx) =
        (0_u64, 0_usize, 0_u32, len);
    let mut end = len;
    while end > min_split {
        let mut start = end.saturating_sub(1);
        let mut group_tokens = 0_u64;
        let mut group_weight = 0_u32;
        while let Some((tokens, weight, is_tool_result)) = item_meta(start) {
            group_tokens = group_tokens.saturating_add(tokens);
            group_weight = group_weight.saturating_add(weight);
            if start == 0 || !is_tool_result {
                break;
            }
            start = start.saturating_sub(1);
        }
        if start < min_split {
            break;
        }
        let next_tokens = kept_tokens.saturating_add(group_tokens);
        let exceeds_hard_cap = tail_token_cap.is_some_and(|cap| next_tokens > cap);
        if kept_groups >= min_groups && next_tokens > effective_keep {
            break;
        }
        if kept_groups > 0 && exceeds_hard_cap {
            break;
        }
        kept_tokens = next_tokens;
        kept_weight = kept_weight.saturating_add(group_weight);
        kept_groups = kept_groups.saturating_add(1);
        split_idx = start;
        end = start;
    }
    (split_idx >= min_split && split_idx < len).then_some((split_idx, kept_tokens, kept_weight))
}

fn select_split_index_direct<F: Fn(&DagNode) -> u64>(
    foldable: &[&DagNode],
    budget: &FoldBudget,
    tail_token_cap: Option<u64>,
    token_fn: &F,
) -> Option<(usize, u64)> {
    select_split_index(
        foldable.len(),
        budget,
        tail_token_cap,
        |idx| {
            foldable
                .get(idx)
                .is_some_and(|n| n.kind == NodeKind::BranchFold)
        },
        |idx| {
            let &node = foldable.get(idx)?;
            Some((token_fn(node), 0, dag_node_is_tool_result(node)))
        },
    )
    .map(|(split_idx, kept_tokens, _)| (split_idx, kept_tokens))
}

pub(super) struct FoldSplit {
    pub prefix_end: usize,
    pub kept_start: usize,
    pub fold_ancestor: Option<NodeId>,
    pub folded_branch_head: NodeId,
    pub folded_count: u32,
    pub retained_tokens: u64,
}

pub(super) enum FoldPlanDecision {
    Fits(u64),
    Unfoldable,
    Split(FoldSplit),
}

#[inline]
fn check_token_budget<F: Fn(&DagNode) -> u64>(
    nodes: &[&DagNode],
    limit: u64,
    token_fn: &F,
) -> Result<(), u64> {
    let mut acc = 0_u64;
    for node in nodes {
        acc = acc.saturating_add(token_fn(node));
        if acc > limit {
            return Ok(());
        }
    }
    Err(acc)
}

fn pinned_prefix_end_nodes(active: &[&DagNode], pin_pos: Option<usize>) -> usize {
    pin_pos.map_or(0, |pos| {
        let mut end = pos.saturating_add(1);
        while active.get(end).is_some_and(|n| dag_node_is_tool_result(n)) {
            end = end.saturating_add(1);
        }
        end
    })
}

fn compute_folded_count(
    to_fold: &[&DagNode],
    prefix_end: usize,
    kept_start: usize,
    dag_and_slots: Option<(&InMemoryDag, &[u32], u32)>,
) -> u32 {
    match dag_and_slots {
        Some((dag, slots, total_weight)) if prefix_end == 0 => {
            let kept_weight = cumulative_folded_count_from_slots(
                dag,
                slots.get(kept_start..).unwrap_or_default(),
            );
            total_weight.saturating_sub(kept_weight)
        }
        Some((dag, slots, _)) => cumulative_folded_count_from_slots(
            dag,
            slots.get(prefix_end..kept_start).unwrap_or_default(),
        ),
        None => cumulative_folded_count(to_fold),
    }
}

pub(super) fn plan_branch_fold_split<F: Fn(&DagNode) -> u64>(
    active: &[&DagNode],
    budget: &FoldBudget,
    pinned_start: Option<&NodeId>,
    dag_and_slots: Option<(&InMemoryDag, &[u32], u32)>,
    token_fn: &F,
) -> FoldPlanDecision {
    let pin_pos = pinned_start.and_then(|pin| active.iter().position(|n| &n.id == pin));
    let pin_start = pin_pos.unwrap_or(0);
    if budget.max_context_tokens > 0
        && let Err(total_tokens) = check_token_budget(
            active.get(pin_start..).unwrap_or_default(),
            budget.max_context_tokens,
            token_fn,
        )
    {
        return FoldPlanDecision::Fits(total_tokens);
    }
    let prefix_end = pinned_prefix_end_nodes(active, pin_pos);
    let fold_ancestor = prefix_end
        .checked_sub(1)
        .and_then(|idx| active.get(idx))
        .map(|n| n.id);
    let foldable = active.get(prefix_end..).unwrap_or_default();
    if foldable.len() < 2 {
        return FoldPlanDecision::Unfoldable;
    }
    let pinned_tokens = if prefix_end > pin_start {
        sum_tokens(
            active.get(pin_start..prefix_end).unwrap_or_default(),
            token_fn,
        )
    } else {
        0
    };
    let tail_cap = (budget.max_context_tokens > 0).then(|| {
        budget
            .max_context_tokens
            .saturating_sub(pinned_tokens.saturating_add(summary_floor_tokens()))
    });
    let Some((split_idx, kept_tokens)) =
        select_split_index_direct(foldable, budget, tail_cap, token_fn)
    else {
        return FoldPlanDecision::Unfoldable;
    };
    let Some(to_fold) = foldable.get(..split_idx) else {
        return FoldPlanDecision::Unfoldable;
    };
    let single_existing_fold = to_fold.len() == 1
        && to_fold
            .first()
            .is_some_and(|n| n.kind == NodeKind::BranchFold);
    if to_fold.is_empty() || single_existing_fold {
        return FoldPlanDecision::Unfoldable;
    }
    let Some(last_folded) = to_fold.last() else {
        return FoldPlanDecision::Unfoldable;
    };
    let kept_start = prefix_end.saturating_add(split_idx);
    let folded_count = compute_folded_count(to_fold, prefix_end, kept_start, dag_and_slots);
    FoldPlanDecision::Split(FoldSplit {
        prefix_end,
        kept_start,
        fold_ancestor,
        folded_branch_head: last_folded.id,
        folded_count,
        retained_tokens: pinned_tokens.saturating_add(kept_tokens),
    })
}

/// Deterministically selects a fold point over `active` respecting `budget` and `pinned_start`.
///
/// Returns `None` when `active` already fits within `budget.max_context_tokens` or when no
/// non-trivial prefix can be folded without violating atomic turn-group or idempotency bounds.
#[must_use]
pub fn plan_branch_fold(
    active: &[&DagNode],
    budget: &FoldBudget,
    pinned_start: Option<&NodeId>,
    token_fn: impl Fn(&DagNode) -> u64,
) -> Option<FoldPlan> {
    let FoldPlanDecision::Split(split) =
        plan_branch_fold_split(active, budget, pinned_start, None, &token_fn)
    else {
        return None;
    };
    let to_fold = active.get(split.prefix_end..split.kept_start)?;
    let kept = active.get(split.kept_start..)?;
    Some(FoldPlan {
        fold_ancestor: split.fold_ancestor,
        folded_branch_head: split.folded_branch_head,
        folded_node_ids: to_fold.iter().map(|n| n.id).collect(),
        kept_node_ids: kept.iter().map(|n| n.id).collect(),
        folded_count: split.folded_count,
    })
}
