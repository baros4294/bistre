//! Single-shot reversible thread context pruning recovery pass.

use std::path::Path;

use bistre_protocol::{BistreResult, NodeRecord, NodeRole};
use bistre_storage::StorageHandle;

use super::{PruneThreadContextResult, load_masked_tools, mask_single_node, save_masked_tools};
use crate::compaction;

/// Returns the starting index of the protected tail containing the most recent `keep_recent_turns`
/// user turns. All nodes at or after this index are left untouched during single-shot pruning.
fn protected_tail_start(history: &[NodeRecord], keep_recent_turns: u32) -> usize {
    if keep_recent_turns == 0 {
        return history.len();
    }
    let mut seen = 0_u32;
    for (idx, node) in history.iter().enumerate().rev() {
        if node.role == NodeRole::User {
            seen = seen.saturating_add(1);
            if seen >= keep_recent_turns {
                return idx;
            }
        }
    }
    0
}

/// Internal ceiling percentage of the model context window targeted by pruning (15% headroom
/// reserved for output tokens and subsequent turns).
const PRUNE_TARGET_WINDOW_PERCENT: u64 = 85;

pub(super) fn resolve_target_tokens(
    tokens_before: u64,
    limit_tokens: Option<u64>,
    explicit_target: Option<u64>,
) -> u64 {
    if let Some(target) = explicit_target {
        return target;
    }
    if let Some(limit) = limit_tokens {
        let window_target = limit
            .saturating_mul(PRUNE_TARGET_WINDOW_PERCENT)
            .saturating_div(100)
            .max(1);
        if window_target < tokens_before {
            return window_target;
        }
    }
    tokens_before.saturating_mul(70).saturating_div(100).max(1)
}

struct PruneBudget {
    target_tokens: u64,
    estimated: u64,
}

fn mask_older_tool_outputs(
    storage: &StorageHandle,
    thread_id: &str,
    eligible: &[NodeRecord],
    node_tokens: &mut [u64],
    model_ref: Option<&str>,
    budget: &mut PruneBudget,
) -> BistreResult<u32> {
    let mut masked_tools = load_masked_tools(storage, thread_id)?;
    let mut masked_dirty = false;
    let mut masked_count = 0_u32;

    for (idx, node) in eligible.iter().enumerate() {
        if budget.estimated <= budget.target_tokens {
            break;
        }
        if node.role != NodeRole::Tool || masked_tools.iter().any(|id| id == &node.id) {
            continue;
        }
        let before_tok = node_tokens.get(idx).copied().unwrap_or(0);
        let placeholder_tok = compaction::estimate_tokens_for_model(
            &format!("[tool output masked; node {}]", node.id),
            model_ref,
        );
        if before_tok <= placeholder_tok {
            continue;
        }
        if mask_single_node(
            storage,
            thread_id,
            &node.id,
            Some(NodeRole::Tool),
            &mut masked_tools,
            &mut masked_dirty,
        )
        .is_ok()
        {
            budget.estimated = budget
                .estimated
                .saturating_sub(before_tok.saturating_sub(placeholder_tok));
            if let Some(slot) = node_tokens.get_mut(idx) {
                *slot = placeholder_tok;
            }
            masked_count = masked_count.saturating_add(1);
        }
    }
    if masked_dirty {
        save_masked_tools(storage, thread_id, &masked_tools)?;
    }
    Ok(masked_count)
}

pub(super) fn exclude_older_turns(
    storage: &StorageHandle,
    thread_id: &str,
    eligible: &[NodeRecord],
    node_tokens: &[u64],
    target_tokens: u64,
    estimated: &mut u64,
) -> u32 {
    let mut dummy_tools = Vec::new();
    let mut dummy_dirty = false;
    let mut excluded_count = 0_u32;
    let mut idx = 0;

    while idx < eligible.len() && *estimated > target_tokens {
        let Some(node) = eligible.get(idx) else {
            break;
        };
        if !matches!(node.role, NodeRole::User | NodeRole::Assistant) {
            idx += 1;
            continue;
        }
        let mut turn_end = idx + 1;
        if node.role == NodeRole::User {
            while let Some(next) = eligible.get(turn_end) {
                if next.role == NodeRole::User {
                    break;
                }
                turn_end += 1;
            }
        } else {
            while eligible
                .get(turn_end)
                .is_some_and(|next| next.role == NodeRole::Tool)
            {
                turn_end += 1;
            }
        }
        let mut parent_assistant_excluded = false;
        for turn_idx in idx..turn_end {
            let Some(turn_node) = eligible.get(turn_idx) else {
                break;
            };
            let tok = node_tokens.get(turn_idx).copied().unwrap_or(0);
            match turn_node.role {
                NodeRole::User => {
                    parent_assistant_excluded = false;
                    if mask_single_node(
                        storage,
                        thread_id,
                        &turn_node.id,
                        Some(NodeRole::User),
                        &mut dummy_tools,
                        &mut dummy_dirty,
                    )
                    .is_ok()
                    {
                        excluded_count = excluded_count.saturating_add(1);
                        *estimated = estimated.saturating_sub(tok);
                    }
                }
                NodeRole::Assistant => {
                    parent_assistant_excluded = mask_single_node(
                        storage,
                        thread_id,
                        &turn_node.id,
                        Some(NodeRole::Assistant),
                        &mut dummy_tools,
                        &mut dummy_dirty,
                    )
                    .is_ok();
                    if parent_assistant_excluded {
                        excluded_count = excluded_count.saturating_add(1);
                        *estimated = estimated.saturating_sub(tok);
                    }
                }
                NodeRole::Tool if parent_assistant_excluded => {
                    // Excluding an assistant node also drops its paired tool results on projection.
                    *estimated = estimated.saturating_sub(tok);
                }
                NodeRole::Tool | NodeRole::System | NodeRole::Unknown => {}
            }
        }
        idx = turn_end;
    }
    excluded_count
}

fn build_handoff_summary(
    storage: &StorageHandle,
    thread_id: &str,
    title: &str,
    history: &[NodeRecord],
) -> BistreResult<Option<String>> {
    const MAX_HANDOFF_CHARS: usize = 3_600;
    const MAX_SNIPPET_CHARS: usize = 480;
    let mut sections: Vec<String> = Vec::new();
    let trimmed_title = title.trim();
    if !trimmed_title.is_empty() {
        sections.push(format!("Continuation from: {trimmed_title}"));
    }
    if let Some(goal) = crate::goal::load(storage, thread_id)? {
        let obj = goal.objective.trim();
        if !obj.is_empty() {
            sections.push(format!("Goal: {obj}"));
        }
    }
    let mut recent: Vec<String> = Vec::new();
    for node in history.iter().rev() {
        if !matches!(node.role, NodeRole::User | NodeRole::Assistant) {
            continue;
        }
        let text = node.content.trim();
        if text.is_empty() {
            continue;
        }
        let role = if node.role == NodeRole::User {
            "User"
        } else {
            "Assistant"
        };
        let clipped: String = text.chars().take(MAX_SNIPPET_CHARS).collect();
        let ellipsis = if text.chars().count() > MAX_SNIPPET_CHARS {
            "..."
        } else {
            ""
        };
        recent.push(format!("{role}: {clipped}{ellipsis}"));
        if recent.len() >= 6 {
            break;
        }
    }
    recent.reverse();
    if recent.is_empty() {
        return Ok(None);
    }
    sections.push(recent.join("\n\n"));
    let joined = sections.join("\n\n");
    let clipped: String = joined.chars().take(MAX_HANDOFF_CHARS).collect();
    Ok(Some(clipped))
}

fn apply_prune_passes(
    storage: &StorageHandle,
    thread_id: &str,
    eligible: &[NodeRecord],
    model_ref: Option<&str>,
    target: u64,
    tokens_before: u64,
) -> BistreResult<(u32, u32)> {
    let mut budget = PruneBudget {
        target_tokens: target,
        estimated: tokens_before,
    };
    let mut node_tokens: Vec<u64> = eligible
        .iter()
        .map(|node| compaction::estimate_node_tokens_for_model(node, model_ref))
        .collect();
    let masked = mask_older_tool_outputs(
        storage,
        thread_id,
        eligible,
        &mut node_tokens,
        model_ref,
        &mut budget,
    )?;
    let excluded = if budget.estimated > budget.target_tokens {
        exclude_older_turns(
            storage,
            thread_id,
            eligible,
            &node_tokens,
            budget.target_tokens,
            &mut budget.estimated,
        )
    } else {
        0
    };
    Ok((masked, excluded))
}

/// Reversibly prunes older tool outputs and turns on `thread_id` in one shot until estimated
/// tokens drop to or below the target threshold, keeping the most recent `keep_recent_turns`
/// turns intact and preserving 100% of immutable SQLite DAG history.
pub(crate) fn prune_thread_context(
    storage: &StorageHandle,
    data_dir: Option<&Path>,
    thread_id: &str,
    keep_recent_turns: u32,
    target_tokens: Option<u64>,
    rates_for: &dyn Fn(&str) -> Option<crate::registry::ModelRates>,
) -> BistreResult<PruneThreadContextResult> {
    let thread = storage.get_thread(thread_id)?.ok_or_else(|| {
        bistre_protocol::BistreError::new(bistre_protocol::DiagnosticKey::StorageNotFound)
    })?;
    let Some(leaf_id) = thread.active_head_node_id.as_deref() else {
        return Ok(PruneThreadContextResult::default());
    };
    let before = crate::context_breakdown::build_invariant_breakdown(
        storage, data_dir, thread_id, leaf_id, rates_for,
    )?;
    let tokens_before = before.base.total_sent();
    let target = resolve_target_tokens(tokens_before, before.base.limit_tokens, target_tokens);
    if target_tokens.is_some() && tokens_before <= target {
        return Ok(PruneThreadContextResult {
            tokens_before,
            tokens_after: tokens_before,
            target_tokens: target,
            reached_target: true,
            ..PruneThreadContextResult::default()
        });
    }
    let history = crate::turn_context::project_turn_history(storage, thread_id, leaf_id, true)?;
    let protected_start = protected_tail_start(&history, keep_recent_turns);
    let eligible = history.get(..protected_start).unwrap_or_default();
    let (masked_tool_count, excluded_node_count) = apply_prune_passes(
        storage,
        thread_id,
        eligible,
        before.model.as_deref(),
        target,
        tokens_before,
    )?;
    let after = crate::context_breakdown::build_invariant_breakdown(
        storage, data_dir, thread_id, leaf_id, rates_for,
    )?;
    let tokens_after = after.base.total_sent();
    let reached_target = tokens_after <= target;
    let handoff_summary = if reached_target {
        None
    } else {
        build_handoff_summary(storage, thread_id, &thread.title, &history)?
    };
    Ok(PruneThreadContextResult {
        pruned: tokens_after < tokens_before,
        tokens_before,
        tokens_after,
        target_tokens: target,
        masked_tool_count,
        excluded_node_count,
        reached_target,
        handoff_summary,
    })
}
