//! Deterministic fold-point planning, atomic turn-group partitioning, and token estimation
//! over active DAG context slices.

use serde::de::IgnoredAny;

use crate::NodeRole;

use super::super::{DagNode, InMemoryDag, NodeId, NodeKind, NodePayload};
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

#[derive(bistre_protocol_macros::MapDeserialize)]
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
            i += 1;
            continue;
        }
        let start = i;
        i += 1;
        if dag_node_has_tool_calls(node) {
            while nodes.get(i).is_some_and(|n| dag_node_is_tool_result(n)) {
                i += 1;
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

fn select_split_index_direct<F: Fn(&DagNode) -> u64>(
    foldable: &[&DagNode],
    budget: &FoldBudget,
    tail_token_cap: Option<u64>,
    token_fn: &F,
) -> Option<(usize, u64)> {
    if foldable.len() < 2 {
        return None;
    }
    let min_groups = budget.min_recent_groups;
    let effective_keep = tail_token_cap.map_or(budget.keep_recent_tokens, |cap| {
        budget.keep_recent_tokens.min(cap)
    });
    let (mut kept_tokens, mut kept_groups, mut split_idx) = (0_u64, 0_usize, foldable.len());
    let mut end = foldable.len();
    while end > 0 {
        let mut start = end - 1;
        let mut group_tokens = 0_u64;
        while let Some(&node) = foldable.get(start) {
            group_tokens = group_tokens.saturating_add(token_fn(node));
            if start == 0 || !dag_node_is_tool_result(node) {
                break;
            }
            start -= 1;
        }
        // If we are at the very first group (`start == 0`), folding nothing is invalid.
        if start == 0 {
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
        kept_groups = kept_groups.saturating_add(1);
        split_idx = start;
        end = start;
    }
    (split_idx > 0 && split_idx < foldable.len()).then_some((split_idx, kept_tokens))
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

fn cumulative_folded_count_from_slots(dag: &InMemoryDag, slots: &[u32]) -> u32 {
    let meta_slice = dag.meta_slice();
    slots.iter().fold(0_u32, |acc, &slot| {
        let w = meta_slice.get(slot as usize).map_or(1, |m| m.folded_weight);
        acc.saturating_add(w)
    })
}

#[inline]
fn slot_default_tokens(
    nodes_slice: &[DagNode],
    meta: &super::super::graph::SlotMeta,
    slot: u32,
) -> u64 {
    meta.default_tokens_exact().unwrap_or_else(|| {
        nodes_slice
            .get(slot as usize)
            .map_or(0, default_dag_node_tokens)
    })
}

#[inline]
pub(super) fn sum_tokens_slots(dag: &InMemoryDag, slots: &[u32]) -> u64 {
    let nodes_slice = dag.nodes_slice();
    let meta_slice = dag.meta_slice();
    slots.iter().fold(0_u64, |acc, &slot| {
        let tok = meta_slice
            .get(slot as usize)
            .map_or(0, |m| slot_default_tokens(nodes_slice, m, slot));
        acc.saturating_add(tok)
    })
}

#[inline]
fn check_token_budget_slots(dag: &InMemoryDag, slots: &[u32], limit: u64) -> Result<(), u64> {
    let nodes_slice = dag.nodes_slice();
    let meta_slice = dag.meta_slice();
    let mut acc = 0_u64;
    for &slot in slots {
        let tok = meta_slice
            .get(slot as usize)
            .map_or(0, |m| slot_default_tokens(nodes_slice, m, slot));
        acc = acc.saturating_add(tok);
        if acc > limit {
            return Ok(());
        }
    }
    Err(acc)
}

fn select_split_index_from_slots(
    dag: &InMemoryDag,
    foldable_slots: &[u32],
    budget: &FoldBudget,
    tail_token_cap: Option<u64>,
) -> Option<(usize, u64, u32)> {
    if foldable_slots.len() < 2 {
        return None;
    }
    let nodes_slice = dag.nodes_slice();
    let meta_slice = dag.meta_slice();
    let min_groups = budget.min_recent_groups;
    let effective_keep = tail_token_cap.map_or(budget.keep_recent_tokens, |cap| {
        budget.keep_recent_tokens.min(cap)
    });
    let (mut kept_tokens, mut kept_groups, mut kept_weight, mut split_idx) =
        (0_u64, 0_usize, 0_u32, foldable_slots.len());
    let mut end = foldable_slots.len();
    while end > 0 {
        let mut start = end - 1;
        let mut group_tokens = 0_u64;
        let mut group_weight = 0_u32;
        while let Some(&slot) = foldable_slots.get(start) {
            let Some(meta) = meta_slice.get(slot as usize) else {
                break;
            };
            group_tokens =
                group_tokens.saturating_add(slot_default_tokens(nodes_slice, meta, slot));
            group_weight = group_weight.saturating_add(meta.folded_weight);
            if start == 0 || !meta.is_tool_result() {
                break;
            }
            start -= 1;
        }
        if start == 0 {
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
    (split_idx > 0 && split_idx < foldable_slots.len()).then_some((
        split_idx,
        kept_tokens,
        kept_weight,
    ))
}

pub(super) fn plan_branch_fold_split_from_slots(
    dag: &InMemoryDag,
    slots: &[u32],
    total_folded_weight: u32,
    total_default_tokens: Option<u64>,
    budget: &FoldBudget,
    pinned_start: Option<&NodeId>,
) -> FoldPlanDecision {
    let nodes_slice = dag.nodes_slice();
    let meta_slice = dag.meta_slice();
    let pin_pos = pinned_start
        .and_then(|pin| dag.get_slot_index(pin))
        .and_then(|pin_slot| slots.iter().position(|&s| s == pin_slot));
    let pin_start = pin_pos.unwrap_or(0);
    if budget.max_context_tokens > 0 {
        if pin_start == 0 {
            match total_default_tokens {
                Some(total) if total <= budget.max_context_tokens => {
                    return FoldPlanDecision::Fits(total);
                }
                Some(_) => {}
                None => {
                    if let Err(total) =
                        check_token_budget_slots(dag, slots, budget.max_context_tokens)
                    {
                        return FoldPlanDecision::Fits(total);
                    }
                }
            }
        } else if let Err(total) = check_token_budget_slots(
            dag,
            slots.get(pin_start..).unwrap_or_default(),
            budget.max_context_tokens,
        ) {
            return FoldPlanDecision::Fits(total);
        }
    }
    let prefix_end = pin_pos.map_or(0, |pos| {
        let mut end = pos.saturating_add(1);
        while slots
            .get(end)
            .and_then(|&slot| meta_slice.get(slot as usize))
            .is_some_and(super::super::graph::SlotMeta::is_tool_result)
        {
            end = end.saturating_add(1);
        }
        end
    });
    let fold_ancestor = prefix_end
        .checked_sub(1)
        .and_then(|idx| slots.get(idx))
        .and_then(|&slot| nodes_slice.get(slot as usize))
        .map(|n| n.id);
    let foldable_slots = slots.get(prefix_end..).unwrap_or_default();
    if foldable_slots.len() < 2 {
        return FoldPlanDecision::Unfoldable;
    }
    let pinned_tokens = if prefix_end > pin_start {
        sum_tokens_slots(dag, slots.get(pin_start..prefix_end).unwrap_or_default())
    } else {
        0
    };
    let summary_floor_tokens = u64::try_from(MIN_FOLD_SUMMARY_CHARS / 4 + 4).unwrap_or(20);
    let tail_cap = (budget.max_context_tokens > 0).then(|| {
        budget
            .max_context_tokens
            .saturating_sub(pinned_tokens.saturating_add(summary_floor_tokens))
    });
    let Some((split_idx, kept_tokens, kept_weight)) =
        select_split_index_from_slots(dag, foldable_slots, budget, tail_cap)
    else {
        return FoldPlanDecision::Unfoldable;
    };
    let Some(to_fold_slots) = foldable_slots.get(..split_idx) else {
        return FoldPlanDecision::Unfoldable;
    };
    if to_fold_slots.is_empty()
        || (to_fold_slots.len() == 1
            && to_fold_slots
                .first()
                .and_then(|&slot| meta_slice.get(slot as usize))
                .is_some_and(super::super::graph::SlotMeta::is_branch_fold))
    {
        return FoldPlanDecision::Unfoldable;
    }
    let Some(&last_folded_slot) = to_fold_slots.last() else {
        return FoldPlanDecision::Unfoldable;
    };
    let Some(last_folded) = nodes_slice.get(last_folded_slot as usize) else {
        return FoldPlanDecision::Unfoldable;
    };
    let kept_start = prefix_end.saturating_add(split_idx);
    let folded_count = if prefix_end == 0 {
        total_folded_weight.saturating_sub(kept_weight)
    } else {
        cumulative_folded_count_from_slots(dag, to_fold_slots)
    };
    FoldPlanDecision::Split(FoldSplit {
        prefix_end,
        kept_start,
        fold_ancestor,
        folded_branch_head: last_folded.id,
        folded_count,
        retained_tokens: pinned_tokens.saturating_add(kept_tokens),
    })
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
    let prefix_end = pin_pos.map_or(0, |pos| {
        let mut end = pos.saturating_add(1);
        while active.get(end).is_some_and(|n| dag_node_is_tool_result(n)) {
            end = end.saturating_add(1);
        }
        end
    });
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
    let summary_floor_tokens = u64::try_from(MIN_FOLD_SUMMARY_CHARS / 4 + 4).unwrap_or(20);
    let tail_cap = (budget.max_context_tokens > 0).then(|| {
        budget
            .max_context_tokens
            .saturating_sub(pinned_tokens.saturating_add(summary_floor_tokens))
    });
    let Some((split_idx, kept_tokens)) =
        select_split_index_direct(foldable, budget, tail_cap, token_fn)
    else {
        return FoldPlanDecision::Unfoldable;
    };
    let Some(to_fold) = foldable.get(..split_idx) else {
        return FoldPlanDecision::Unfoldable;
    };
    if to_fold.is_empty()
        || (to_fold.len() == 1
            && to_fold
                .first()
                .is_some_and(|n| n.kind == NodeKind::BranchFold))
    {
        return FoldPlanDecision::Unfoldable;
    }
    let Some(last_folded) = to_fold.last() else {
        return FoldPlanDecision::Unfoldable;
    };
    let kept_start = prefix_end.saturating_add(split_idx);
    let folded_count = match dag_and_slots {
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
    };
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
