//! Reversible branch-safe context compaction, Fixed Context Start Pin, and prompt-cache prefix guard.
//!
//! Invariants:
//! - Original DAG nodes are NEVER deleted or overwritten.
//! - Compaction inserts a readable `NodeRole::CompactionSummary` node carrying `first_kept_node_id`
//!   and `compacted_count` in `provider_meta_json`.
//! - Undoing compaction deletes ONLY the `CompactionSummary` marker node, instantly restoring 100%
//!   of prior verbatim history.
//! - Stale tool outputs compact in 16-step batches so prompt-cache prefixes remain stable between
//!   compaction boundaries, and cross-provider reasoning handoffs preserve up to 8,000 chars.

mod frontier;
mod handoff_ledger;
mod service;
mod tool_break_even;
mod tool_compaction;
mod turn_groups;

use bistre_protocol::compaction as proto_compaction;
use bistre_protocol::{BistreResult, NodeRecord, NodeRole};
use bistre_storage::StorageHandle;

use crate::tokenizer::{count_node_tokens, count_tokens};
pub use frontier::CompactionFrontier;
pub(crate) use handoff_ledger::{
    StageHandoffLedgers, compact_subagent_history_summary, format_subagent_task_prompt,
    prepare_subagent_handoff,
};
pub use proto_compaction::project_effective_history;
#[cfg(test)]
pub(crate) use proto_compaction::{
    AUTO_COMPACT_MAX_PERCENT, AUTO_COMPACT_MIN_PERCENT, CompactionPolicy, cache_break_even_allows,
    scaled_keep_recent_tokens,
};
pub(crate) use proto_compaction::{
    CompactionBudget, DEFAULT_KEEP_RECENT_TOKENS, DEFAULT_MIN_RECENT_TURN_GROUPS,
    auto_compact_reserve_percent, compute_frontier_policy_hash, condensed_messages,
    format_cross_provider_reasoning_handoff, from_pin, history_opens_with_summary, parse_meta_json,
    plan_image_retention, should_auto_compact,
};
pub(crate) use service::{CompactionRequest, CompactionService};
pub use tool_compaction::{
    TurnToolCompactionPolicy, compact_tool_outputs_for_turn, compact_tool_outputs_with_policy,
};
#[cfg(test)]
pub(crate) use tool_compaction::{
    compact_tool_outputs_for_turn_parsed, compact_tool_outputs_quantized,
    evict_superseded_reads_for_summary, read_index_full_build_count,
    reset_read_index_full_build_count,
};
pub(crate) use turn_groups::enforce_role_alternation_parsed;
#[cfg(test)]
pub(crate) use turn_groups::{enforce_role_alternation, enforce_role_alternation_with};

/// Exact offline BPE token count (`o200k_base` default) for compaction and prompt budgets.
pub(crate) use crate::tokenizer::count_tokens as estimate_tokens_for_text;

/// Exact offline BPE token count (`o200k_base` universal tokenizer).
pub(crate) fn estimate_tokens_for_model(text: &str, _model_id: Option<&str>) -> u64 {
    count_tokens(text)
}

/// Counts total context tokens across system prompt and active branch history using the
/// universal embedded BPE tokenizer.
pub(crate) fn estimate_branch_tokens_for_model(
    system_prompt: &str,
    history: &[NodeRecord],
    model_id: Option<&str>,
) -> u64 {
    #[cfg(test)]
    crate::engine::engine_runs_step_tests::note_full_branch_token_estimate();
    count_tokens(system_prompt).saturating_add(estimate_history_tokens_for_model(history, model_id))
}

/// Counts tokens for a single replayed history node using the embedded BPE tokenizer.
pub(crate) fn estimate_node_tokens_for_model(node: &NodeRecord, _model_id: Option<&str>) -> u64 {
    count_node_tokens(node, replayed_meta_tokens)
}

/// Counts total tokens across a slice of history nodes using the embedded BPE tokenizer.
pub(crate) fn estimate_history_tokens_for_model(
    history: &[NodeRecord],
    model_id: Option<&str>,
) -> u64 {
    history.iter().fold(0_u64, |acc, n| {
        acc.saturating_add(estimate_node_tokens_for_model(n, model_id))
    })
}

fn replayed_meta_tokens(node: &NodeRecord) -> u64 {
    let meta = crate::replay_policy::parse_turn_wire_meta(node.provider_meta_json.as_deref());
    tool_break_even::replayed_meta_tokens_from_parsed(&meta)
}

/// Reverts a reversible `CompactionSummary` node, restoring 100% of original history cleanly
/// and invalidating any persisted frontier checkpoint for `thread_id`.
pub(crate) fn undo_compaction(
    storage: &StorageHandle,
    thread_id: &str,
    compaction_node_id: &str,
) -> BistreResult<()> {
    let is_summary = storage
        .get_node(thread_id, compaction_node_id)?
        .is_some_and(|n| n.role == NodeRole::CompactionSummary);
    if !is_summary {
        return Err(crate::tool_spill::err_not_found("not_a_compaction_node"));
    }
    storage.delete_node(thread_id.to_owned(), compaction_node_id.to_owned())?;
    storage.delete_dag_ref(thread_id, "folded")?;
    CompactionFrontier::invalidate_checkpoint(storage, thread_id);
    Ok(())
}

/// Deterministic Level-3 extractive fallback summary (guaranteed convergence without an LLM):
/// preserves user objectives, salient diagnostics/symbols, and source node IDs within ~1,500 tokens.
pub(crate) fn synthesize_local_summary(nodes: &[&NodeRecord]) -> String {
    crate::compaction_salience::synthesize_local_summary_evolved(nodes, 6_000)
}

#[cfg(test)]
#[path = "compaction_tests.rs"]
mod tests;
