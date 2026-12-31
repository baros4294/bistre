//! Durable WAL agent run recovery, rate-limit backoff watchdog, and suspension reconciliation.
//!
//! Guarantees zero lost state across forced sleep, lid-close, Wi-Fi->5G handoff, app crash,
//! or Android OEM kills while strictly enforcing Wallet Shield precedence and idempotency.

mod policy;

use std::collections::HashSet;

use crate::engine::run_machine::recovery::{
    collect_replayable_intents, find_indeterminate_tool_evidence,
};
use crate::engine::run_machine::transitions::transition_non_terminal_run_emitting;
use crate::events::emit_logged;
use bistre_protocol::{
    AgentRunRecord, AppSettings, BistreResult, DiagnosticKey, EngineEvent, MoneyMicros, RunStatus,
    SystemPowerEvent,
};
use bistre_storage::{AgentRunUpdate, StorageHandle, ToolIntentState};
use tokio::sync::broadcast;

pub(crate) use policy::*;

/// Outcome of reconciling an interrupted durable run after wake, reconnect, or cold launch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum RecoveryAction {
    /// Safe to resume execution automatically (LLM call, Tier-0 read, or verified Tier-1 edit).
    AutoResume { run_id: String, thread_id: String },
    /// Blocked by Wallet Shield daily spending ceiling (Wallet Shield unconditionally overrides recovery).
    BlockedByWalletShield { run_id: String },
    /// A Tier-2 external/side-effecting tool was in-flight during disruption; requires explicit user choice.
    IndeterminateHalt {
        run_id: String,
        tool_name: String,
        idempotency_key: String,
    },
    /// Run is still inside a bounded `Retry-After` backoff window.
    WaitUntil {
        run_id: String,
        thread_id: String,
        retry_after_ms: i64,
    },
}

/// Handles a live `SystemPowerEvent` by flushing active runs cleanly on suspend/timeout
/// or reconciling recoverable runs immediately upon resume / network restoration.
#[cfg(test)]
pub(crate) fn handle_power_event(
    storage: &StorageHandle,
    settings: &AppSettings,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    event: SystemPowerEvent,
    spent_today: MoneyMicros,
    live_worker_threads: &HashSet<String>,
) -> BistreResult<Vec<RecoveryAction>> {
    handle_power_event_at(
        storage,
        settings,
        events_tx,
        event,
        spent_today,
        live_worker_threads,
        crate::turn_context::utc_now_unix_ms(),
    )
}

/// Handles a live `SystemPowerEvent` using an explicit `now_ms` timestamp so replay clocks
/// drive `retry_after_ms` deadlines deterministically.
pub(crate) fn handle_power_event_at(
    storage: &StorageHandle,
    settings: &AppSettings,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    event: SystemPowerEvent,
    spent_today: MoneyMicros,
    live_worker_threads: &HashSet<String>,
    now_ms: i64,
) -> BistreResult<Vec<RecoveryAction>> {
    match event {
        SystemPowerEvent::WillSuspend | SystemPowerEvent::OsTimeoutImminent => {
            let paused = storage.mark_active_runs_sleep_paused()?;
            if paused > 0 {
                tracing::info!(
                    paused_runs = paused,
                    "checkpointed active runs to sleep_paused before OS suspend/timeout"
                );
                match storage.list_agent_runs(None, true, 50) {
                    Ok(runs) => {
                        for run in runs {
                            let ev = EngineEvent::RunStateChanged { run };
                            emit_logged(storage, events_tx, None, ev);
                        }
                    }
                    // The runs are checkpointed; only the UI refresh is lost, and it reloads runs
                    // on resume.
                    Err(err) => crate::events::warn_err(
                        &err,
                        "listing runs after suspend checkpoint failed",
                    ),
                }
            }
            Ok(Vec::new())
        }
        SystemPowerEvent::DidResume => {
            crate::providers::note_app_resumed();
            reconcile_runs_filtered(
                storage,
                settings,
                events_tx,
                spent_today,
                ReconcileScope::LiveWake,
                live_worker_threads,
                now_ms,
            )
        }
        SystemPowerEvent::NetworkRestored => {
            crate::providers::note_app_resumed();
            reconcile_runs_filtered(
                storage,
                settings,
                events_tx,
                spent_today,
                ReconcileScope::NetworkRestore,
                live_worker_threads,
                now_ms,
            )
        }
        SystemPowerEvent::AppResumed => {
            crate::providers::note_app_resumed();
            Ok(Vec::new())
        }
        SystemPowerEvent::NetworkLost | SystemPowerEvent::PowerSourceChanged { .. } => {
            Ok(Vec::new())
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ReconcileScope {
    ColdBoot,
    LiveWake,
    NetworkRestore,
}

impl ReconcileScope {
    const fn skip_waiting_for_tasks(self) -> bool {
        match self {
            Self::ColdBoot => false,
            Self::LiveWake | Self::NetworkRestore => true,
        }
    }
}

/// Reconciles unfinished durable runs on daemon or app cold boot using an explicit `now_ms`.
pub(crate) fn reconcile_cold_boot_at(
    storage: &StorageHandle,
    settings: &AppSettings,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    spent_today: MoneyMicros,
    live_worker_threads: &HashSet<String>,
    now_ms: i64,
) -> BistreResult<Vec<RecoveryAction>> {
    reconcile_runs_filtered(
        storage,
        settings,
        events_tx,
        spent_today,
        ReconcileScope::ColdBoot,
        live_worker_threads,
        now_ms,
    )
}

/// Inspects unfinished SQLite WAL runs after wake/restart and computes deterministic safe recovery actions.
///
/// Safety invariants:
/// 1. Wallet Shield daily cap unconditionally overrides auto-resume.
/// 2. Any in-flight Tier-2 side-effecting tool transitions to `RunStatus::IndeterminateHalt`
///    and emits `DiagnosticKey::RunIndeterminateHalt` so paid/destructive actions NEVER double-run.
/// 3. Tier-0 reads, verified Tier-1 edits, and stateless LLM calls resume safely.
#[cfg(test)]
pub(crate) fn reconcile_interrupted_runs(
    storage: &StorageHandle,
    settings: &AppSettings,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    spent_today: MoneyMicros,
) -> BistreResult<Vec<RecoveryAction>> {
    reconcile_cold_boot_at(
        storage,
        settings,
        events_tx,
        spent_today,
        &HashSet::new(),
        crate::turn_context::utc_now_unix_ms(),
    )
}

fn reconcile_runs_filtered(
    storage: &StorageHandle,
    settings: &AppSettings,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    spent_today: MoneyMicros,
    scope: ReconcileScope,
    live_worker_threads: &HashSet<String>,
    now_ms: i64,
) -> BistreResult<Vec<RecoveryAction>> {
    let active_runs = storage.list_agent_runs(None, true, 100)?;
    let wallet_blocked = settings
        .wallet_daily_ceiling_micros
        .is_some_and(|cap| spent_today >= cap);

    let mut actions = Vec::new();
    for run in active_runs {
        if run.status == RunStatus::IndeterminateHalt
            || (scope == ReconcileScope::NetworkRestore && run.status == RunStatus::Running)
            || (scope.skip_waiting_for_tasks() && run.status == RunStatus::WaitingForTasks)
            || live_worker_threads.contains(&run.thread_id)
        {
            continue;
        }
        if let Some(action) = reconcile_single_run(storage, events_tx, run, now_ms, wallet_blocked)?
        {
            actions.push(action);
        }
    }

    Ok(actions)
}

fn apply_reconcile_transition(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    run: &AgentRunRecord,
    status: RunStatus,
    err_key: Option<DiagnosticKey>,
) -> BistreResult<bool> {
    let patch = AgentRunUpdate {
        status: Some(status),
        retry_after_ms: (status != RunStatus::BackoffWait).then_some(None),
        error_key: Some(err_key.map(|k| k.as_key().to_owned())),
        ..AgentRunUpdate::default()
    };
    let tid = Some(run.thread_id.clone());
    transition_non_terminal_run_emitting(storage, events_tx, tid, &run.id, patch, true)
        .map(|updated| updated.is_some())
}

fn reconcile_single_run(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    run: AgentRunRecord,
    now_ms: i64,
    wallet_blocked: bool,
) -> BistreResult<Option<RecoveryAction>> {
    if wallet_blocked {
        if !apply_reconcile_transition(
            storage,
            events_tx,
            &run,
            RunStatus::Failed,
            Some(DiagnosticKey::WalletCeilingExceeded),
        )? {
            return Ok(None);
        }
        settle_executing_intents_on_wallet_block(storage, &run.id, now_ms)?;
        crate::events::emit_diag(
            events_tx,
            DiagnosticKey::WalletCeilingExceeded,
            Some(run.id.clone()),
        );
        return Ok(Some(RecoveryAction::BlockedByWalletShield {
            run_id: run.id,
        }));
    }

    if run.status == RunStatus::WaitingApproval {
        if !apply_reconcile_transition(
            storage,
            events_tx,
            &run,
            RunStatus::Interrupted,
            Some(DiagnosticKey::ToolApprovalRequired),
        )? {
            return Ok(None);
        }
        settle_pending_intents_on_orphaned_approval(storage, &run.id, now_ms)?;
        crate::events::emit_diag(events_tx, DiagnosticKey::ToolApprovalRequired, Some(run.id));
        return Ok(None);
    }

    if let Some(retry_until) = run.retry_after_ms
        && matches!(run.status, RunStatus::BackoffWait | RunStatus::SleepPaused)
        && retry_until > now_ms
    {
        if run.status == RunStatus::SleepPaused
            && !apply_reconcile_transition(storage, events_tx, &run, RunStatus::BackoffWait, None)?
        {
            return Ok(None);
        }
        return Ok(Some(RecoveryAction::WaitUntil {
            run_id: run.id,
            thread_id: run.thread_id,
            retry_after_ms: retry_until,
        }));
    }

    let steps = storage.list_run_steps(&run.id)?;
    let intents = storage.list_tool_execution_intents(&run.id)?;
    if let Some(in_flight) = find_indeterminate_tool_evidence(&intents, &steps) {
        return halt_indeterminate_run(storage, events_tx, &run, &intents, in_flight, now_ms);
    }

    if !apply_reconcile_transition(storage, events_tx, &run, RunStatus::Running, None)? {
        return Ok(None);
    }
    for safe_intent in collect_replayable_intents(&intents) {
        if safe_intent.state == ToolIntentState::Executing {
            storage.transition_tool_execution_intent(
                safe_intent.run_id,
                safe_intent.tool_call_id,
                ToolIntentState::Pending,
                now_ms,
            )?;
        }
    }

    Ok(Some(RecoveryAction::AutoResume {
        run_id: run.id,
        thread_id: run.thread_id,
    }))
}

fn settle_pending_intents_on_orphaned_approval(
    storage: &StorageHandle,
    run_id: &str,
    now_ms: i64,
) -> BistreResult<()> {
    let intents = storage.list_tool_execution_intents(run_id)?;
    for intent in intents
        .into_iter()
        .filter(|intent| intent.state == ToolIntentState::Pending)
    {
        storage.transition_tool_execution_intent(
            intent.run_id,
            intent.tool_call_id,
            ToolIntentState::Failed,
            now_ms,
        )?;
    }
    Ok(())
}

fn settle_executing_intents_on_wallet_block(
    storage: &StorageHandle,
    run_id: &str,
    now_ms: i64,
) -> BistreResult<()> {
    let intents = storage.list_tool_execution_intents(run_id)?;
    for intent in intents
        .into_iter()
        .filter(|intent| intent.state == ToolIntentState::Executing)
    {
        let next_state = if intent.replay_safe {
            ToolIntentState::Failed
        } else {
            ToolIntentState::Indeterminate
        };
        storage.transition_tool_execution_intent(
            intent.run_id,
            intent.tool_call_id,
            next_state,
            now_ms,
        )?;
    }
    Ok(())
}

fn halt_indeterminate_run(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    run: &AgentRunRecord,
    intents: &[bistre_storage::ToolExecutionIntent],
    in_flight: crate::engine::run_machine::recovery::IndeterminateToolEvidence,
    now_ms: i64,
) -> BistreResult<Option<RecoveryAction>> {
    if !apply_reconcile_transition(
        storage,
        events_tx,
        run,
        RunStatus::IndeterminateHalt,
        Some(DiagnosticKey::RunIndeterminateHalt),
    )? {
        return Ok(None);
    }
    for intent in intents
        .iter()
        .filter(|intent| !intent.replay_safe && intent.state == ToolIntentState::Executing)
    {
        storage.transition_tool_execution_intent(
            intent.run_id.clone(),
            intent.tool_call_id.clone(),
            ToolIntentState::Indeterminate,
            now_ms,
        )?;
    }
    crate::events::emit_diag(
        events_tx,
        DiagnosticKey::RunIndeterminateHalt,
        Some(in_flight.tool_name.clone()),
    );
    Ok(Some(RecoveryAction::IndeterminateHalt {
        run_id: run.id.clone(),
        tool_name: in_flight.tool_name,
        idempotency_key: in_flight.idempotency_key,
    }))
}

#[cfg(test)]
#[path = "runner/runner_tests.rs"]
mod tests;
