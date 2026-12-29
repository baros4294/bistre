//! Slot-indexed fast-path fold planning over [`InMemoryDag`] metadata slices.

use super::super::graph::SlotMeta;
use super::super::{DagNode, InMemoryDag, NodeId};
use super::FoldBudget;
use super::plan::{FoldPlanDecision, FoldSplit, default_dag_node_tokens, summary_floor_tokens};

pub(super) fn cumulative_folded_count_from_slots(dag: &InMemoryDag, slots: &[u32]) -> u32 {
    let meta_slice = dag.meta_slice();
    slots.iter().fold(0_u32, |acc, &slot| {
        let w = meta_slice.get(slot as usize).map_or(1, |m| m.folded_weight);
        acc.saturating_add(w)
    })
}

#[inline]
fn slot_default_tokens(nodes_slice: &[DagNode], meta: &SlotMeta, slot: u32) -> u64 {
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
        let mut start = end.saturating_sub(1);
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
            start = start.saturating_sub(1);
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

fn slots_fit_budget(
    dag: &InMemoryDag,
    slots: &[u32],
    pin_start: usize,
    total_default_tokens: Option<u64>,
    max_context_tokens: u64,
) -> Option<u64> {
    if max_context_tokens == 0 {
        return None;
    }
    if pin_start == 0 {
        return match total_default_tokens {
            Some(total) if total <= max_context_tokens => Some(total),
            Some(_) => None,
            None => check_token_budget_slots(dag, slots, max_context_tokens).err(),
        };
    }
    check_token_budget_slots(
        dag,
        slots.get(pin_start..).unwrap_or_default(),
        max_context_tokens,
    )
    .err()
}

fn pinned_prefix_end_slots(
    slots: &[u32],
    meta_slice: &[SlotMeta],
    pin_pos: Option<usize>,
) -> usize {
    pin_pos.map_or(0, |pos| {
        let mut end = pos.saturating_add(1);
        while slots
            .get(end)
            .and_then(|&slot| meta_slice.get(slot as usize))
            .is_some_and(SlotMeta::is_tool_result)
        {
            end = end.saturating_add(1);
        }
        end
    })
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
    if let Some(total) = slots_fit_budget(
        dag,
        slots,
        pin_start,
        total_default_tokens,
        budget.max_context_tokens,
    ) {
        return FoldPlanDecision::Fits(total);
    }
    let prefix_end = pinned_prefix_end_slots(slots, meta_slice, pin_pos);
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
    let tail_cap = (budget.max_context_tokens > 0).then(|| {
        budget
            .max_context_tokens
            .saturating_sub(pinned_tokens.saturating_add(summary_floor_tokens()))
    });
    let Some((split_idx, kept_tokens, kept_weight)) =
        select_split_index_from_slots(dag, foldable_slots, budget, tail_cap)
    else {
        return FoldPlanDecision::Unfoldable;
    };
    let Some(to_fold_slots) = foldable_slots.get(..split_idx) else {
        return FoldPlanDecision::Unfoldable;
    };
    let single_existing_fold = to_fold_slots.len() == 1
        && to_fold_slots
            .first()
            .and_then(|&slot| meta_slice.get(slot as usize))
            .is_some_and(SlotMeta::is_branch_fold);
    if to_fold_slots.is_empty() || single_existing_fold {
        return FoldPlanDecision::Unfoldable;
    }
    let Some(last_folded) = to_fold_slots
        .last()
        .and_then(|&slot| nodes_slice.get(slot as usize))
    else {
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
