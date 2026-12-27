//! Single validated `RunStatus` transition table and SQLite mutation gateway.
//!
//! Every production mutation to `agent_runs` in `crates/bistre-core` flows through
//! [`transition_agent_run`] or [`apply_run_metadata_update`], preventing illegal
//! state transitions (such as `Completed -> Running`) from ever reaching SQLite.

pub use bistre_protocol::run_machine::transitions::{
    RunTransitionError, validate_run_status_transition,
};
use bistre_protocol::{
    AgentRunRecord, BistreError, BistreResult, DiagnosticKey, EngineEvent, RunStatus,
};
use bistre_storage::{AgentRunUpdate, StorageHandle};
use tokio::sync::broadcast;

use crate::events::{emit, emit_logged};

/// Returns `true` when `status` is a terminal `RunStatus` that admits no further transitions.
pub(crate) const fn is_terminal_run_status(status: RunStatus) -> bool {
    matches!(
        status,
        RunStatus::Completed | RunStatus::Incomplete | RunStatus::Failed | RunStatus::Cancelled
    )
}

/// Validates and persists a status transition (or metadata patch) for `run_id`.
///
/// Fails closed with a typed [`BistreError`] and leaves SQLite unchanged when the
/// requested transition violates [`validate_run_status_transition`].
pub fn transition_agent_run(
    storage: &StorageHandle,
    run_id: &str,
    patch: AgentRunUpdate,
) -> BistreResult<AgentRunRecord> {
    let current = storage
        .get_agent_run(run_id)?
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
    if let Some(target) = patch.status {
        validate_run_status_transition(run_id, current.status, target).map_err(|err| {
            tracing::warn!(
                run_id = %err.run_id,
                from = err.from.as_str(),
                to = err.to.as_str(),
                "rejected illegal agent run status transition"
            );
            BistreError::from(err)
        })?;
    }
    storage.update_agent_run(run_id.to_owned(), patch)
}

/// Persists non-status metadata fields (`step_index`, `cost_micros`, partial buffers) on an
/// existing run without changing its `RunStatus`.
pub fn apply_run_metadata_update(
    storage: &StorageHandle,
    run_id: &str,
    mut patch: AgentRunUpdate,
) -> BistreResult<AgentRunRecord> {
    patch.status = None;
    transition_agent_run(storage, run_id, patch)
}

/// Validates and persists a run update, emitting `EngineEvent::RunStateChanged` on success
/// or a structured `EngineEvent::DiagnosticRaised` on failure.
pub fn transition_agent_run_emitting(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    thread_id: Option<String>,
    run_id: &str,
    patch: AgentRunUpdate,
    logged: bool,
) -> BistreResult<AgentRunRecord> {
    match transition_agent_run(storage, run_id, patch) {
        Ok(updated) => {
            let ev = EngineEvent::RunStateChanged {
                run: updated.clone(),
            };
            if logged {
                emit_logged(storage, events_tx, thread_id, ev);
            } else {
                emit(events_tx, ev);
            }
            Ok(updated)
        }
        Err(err) => {
            crate::events::emit_diag(events_tx, err.key, err.detail_code.clone());
            Err(err)
        }
    }
}

/// Validates and persists `patch` unless `run_id` was concurrently deleted or already
/// reached a terminal `RunStatus`, in which case it returns `Ok(None)` without emitting
/// a stale transition diagnostic.
pub(crate) fn transition_non_terminal_run_emitting(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    thread_id: Option<String>,
    run_id: &str,
    patch: AgentRunUpdate,
    logged: bool,
) -> BistreResult<Option<AgentRunRecord>> {
    let Some(current) = storage.get_agent_run(run_id)? else {
        return Ok(None);
    };
    if is_terminal_run_status(current.status) {
        return Ok(None);
    }
    match transition_agent_run(storage, run_id, patch) {
        Ok(updated) => {
            let ev = EngineEvent::RunStateChanged {
                run: updated.clone(),
            };
            if logged {
                emit_logged(storage, events_tx, thread_id, ev);
            } else {
                emit(events_tx, ev);
            }
            Ok(Some(updated))
        }
        Err(err) => {
            if storage
                .get_agent_run(run_id)?
                .is_none_or(|latest| is_terminal_run_status(latest.status))
            {
                return Ok(None);
            }
            crate::events::emit_diag(events_tx, err.key, err.detail_code.clone());
            Err(err)
        }
    }
}

/// Persists step-advance metadata (`step_index`, cleared partial buffer, `cost_micros`)
/// without altering `RunStatus`.
pub(crate) fn record_step_advance_metadata(
    storage: &StorageHandle,
    run_id: &str,
    step_index: u32,
    cost_micros: bistre_protocol::MoneyMicros,
) -> BistreResult<AgentRunRecord> {
    apply_run_metadata_update(
        storage,
        run_id,
        AgentRunUpdate {
            step_index: Some(step_index),
            partial_text_buffer: Some(String::new()),
            cost_micros: Some(cost_micros),
            ..AgentRunUpdate::default()
        },
    )
}
