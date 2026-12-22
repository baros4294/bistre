//! Single validated `RunStatus` transition table and SQLite mutation gateway.
//!
//! Every production mutation to `agent_runs` in `crates/bistre-core` flows through
//! [`transition_agent_run`] or [`apply_run_metadata_update`], preventing illegal
//! state transitions (such as `Completed -> Running`) from ever reaching SQLite.

use std::fmt;

use bistre_protocol::{
    AgentRunRecord, BistreError, BistreResult, DiagnosticKey, EngineEvent, RunStatus,
};
use bistre_storage::{AgentRunUpdate, StorageHandle};
use tokio::sync::broadcast;

use crate::events::{emit, emit_logged};

/// Typed error returned when an illegal `RunStatus` transition is attempted.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RunTransitionError {
    pub run_id: String,
    pub from: RunStatus,
    pub to: RunStatus,
}

impl fmt::Display for RunTransitionError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "illegal agent run transition for {}: {} -> {}",
            self.run_id,
            self.from.as_str(),
            self.to.as_str()
        )
    }
}

impl std::error::Error for RunTransitionError {}

impl From<RunTransitionError> for BistreError {
    fn from(err: RunTransitionError) -> Self {
        Self::with_detail(
            DiagnosticKey::InvalidInput,
            format!(
                "invalid_run_transition:{}->{}",
                err.from.as_str(),
                err.to.as_str()
            ),
        )
    }
}

/// Returns `true` when `status` is a terminal run status with no outgoing transitions.
#[must_use]
pub const fn is_terminal_status(status: RunStatus) -> bool {
    matches!(
        status,
        RunStatus::Completed | RunStatus::Incomplete | RunStatus::Failed | RunStatus::Cancelled
    )
}

/// Pure transition table validating `from -> to` for durable `RunStatus` values.
pub fn validate_run_status_transition(
    run_id: &str,
    from: RunStatus,
    to: RunStatus,
) -> Result<(), RunTransitionError> {
    use RunStatus as S;
    let allowed = match from {
        S::Running => true,
        S::WaitingApproval | S::WaitingForTasks => matches!(
            to,
            S::Running
                | S::WaitingApproval
                | S::WaitingForTasks
                | S::SleepPaused
                | S::Failed
                | S::Cancelled
                | S::Stopped
                | S::Interrupted
        ),
        S::BackoffWait => matches!(
            to,
            S::Running
                | S::BackoffWait
                | S::SleepPaused
                | S::IndeterminateHalt
                | S::Failed
                | S::Cancelled
                | S::Stopped
                | S::Interrupted
        ),
        S::SleepPaused => matches!(
            to,
            S::Running
                | S::SleepPaused
                | S::BackoffWait
                | S::IndeterminateHalt
                | S::Failed
                | S::Cancelled
                | S::Stopped
                | S::Interrupted
        ),
        S::IndeterminateHalt => matches!(
            to,
            S::Running
                | S::IndeterminateHalt
                | S::Failed
                | S::Cancelled
                | S::Stopped
                | S::Interrupted
        ),
        S::Stopped => matches!(
            to,
            S::Running | S::Stopped | S::Completed | S::Failed | S::Cancelled
        ),
        S::Interrupted => matches!(
            to,
            S::Running | S::Interrupted | S::Failed | S::Cancelled | S::Stopped
        ),
        S::ConflictPreserved => {
            matches!(
                to,
                S::ConflictPreserved | S::Completed | S::Failed | S::Cancelled | S::Stopped
            )
        }
        S::Completed | S::Incomplete | S::Failed | S::Cancelled => false,
    };
    if allowed {
        Ok(())
    } else {
        Err(RunTransitionError {
            run_id: run_id.to_owned(),
            from,
            to,
        })
    }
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
pub fn transition_agent_run_and_emit(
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
            emit(
                events_tx,
                EngineEvent::DiagnosticRaised {
                    key: err.key,
                    detail_code: err.detail_code.clone(),
                },
            );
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
