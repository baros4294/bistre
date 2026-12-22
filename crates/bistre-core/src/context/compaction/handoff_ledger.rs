//! Storage-, branch-, and subagent-integration glue for stage-handoff ledgers (Spec 04).
//!
//! Pure data types, Markdown parsing/rendering, normalization, and deduplication live in
//! [`bistre_protocol::stage_handoff`].

use bistre_protocol::NodeRecord;
pub(crate) use bistre_protocol::stage_handoff::{
    STAGE_HANDOFF_META_KEY, StageHandoffLedgers, apply_ledgers_to_summary_body,
    collect_branch_ledgers, format_subagent_task_prompt,
};
use bistre_storage::StorageHandle;
use serde_json::Value;

/// Loads the active branch's stage-handoff ledgers for `thread_id`, respecting any context pin.
#[must_use]
pub(crate) fn load_thread_ledgers(storage: &StorageHandle, thread_id: &str) -> StageHandoffLedgers {
    storage
        .get_thread(thread_id)
        .and_then(|thread| {
            let Some(head_id) = thread.and_then(|t| t.active_head_node_id) else {
                return Ok(StageHandoffLedgers::default());
            };
            let branch = storage.list_branch(thread_id, &head_id)?;
            let pin = storage.get_kv_meta(&format!("thread_context_start:{thread_id}"))?;
            Ok(collect_branch_ledgers(super::from_pin(
                &branch,
                pin.as_deref(),
            )))
        })
        .unwrap_or_else(|err| {
            tracing::warn!(
                key = err.key.as_key(),
                thread_id,
                "failed to load stage handoff ledgers"
            );
            StageHandoffLedgers::default()
        })
}

/// Prepares subagent tasks and effective handoff ledgers (omitting ledgers for `blind_verifier`).
#[must_use]
pub(crate) fn prepare_subagent_handoff(
    storage: &StorageHandle,
    thread_id: &str,
    args: &Value,
    blind_verifier: bool,
    tasks: Vec<String>,
) -> (Vec<String>, StageHandoffLedgers) {
    if blind_verifier {
        let sanitized = tasks
            .into_iter()
            .map(|t| crate::agent::subagent::profiles::sanitize_blind_verifier_prompt(&t, &[]))
            .collect();
        return (sanitized, StageHandoffLedgers::default());
    }
    let mut ledgers = load_thread_ledgers(storage, thread_id);
    ledgers.merge_from(&StageHandoffLedgers::from_tool_args(args));
    (tasks, ledgers)
}

/// Condenses oldest turns of an in-memory subagent history while preserving active ledgers.
#[must_use]
pub(crate) fn compact_subagent_history_summary(
    condensed: &[NodeRecord],
    active_ledgers: &StageHandoffLedgers,
) -> String {
    let refs: Vec<&NodeRecord> = condensed.iter().collect();
    let mut carried = active_ledgers.clone();
    carried.merge_from(&collect_branch_ledgers(condensed));
    apply_ledgers_to_summary_body(super::synthesize_local_summary(&refs), &carried).0
}

#[cfg(test)]
#[path = "handoff_ledger_tests.rs"]
mod tests;
