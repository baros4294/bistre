//! Durable WAL agent run recovery, rate-limit backoff watchdog, and suspension reconciliation.
//!
//! Guarantees zero lost state across forced sleep, lid-close, Wi-Fi->5G handoff, app crash,
//! or Android OEM kills while strictly enforcing Wallet Shield precedence and idempotency.

mod policy;

use std::collections::HashSet;

use crate::engine::run_machine::transitions::transition_non_terminal_run_emitting;
use crate::events::emit_logged;
use bistre_protocol::run_machine::{
    IntentSettlementPolicy, collect_replayable_intents, decide_run_recovery,
};
pub(crate) use bistre_protocol::run_machine::{ReconcileScope, RecoveryAction};
use bistre_protocol::{
    AgentRunRecord, AppSettings, BistreResult, EngineEvent, MoneyMicros, SystemPowerEvent,
};
use bistre_storage::{AgentRunUpdate, StorageHandle, ToolIntentState};
use tokio::sync::broadcast;

pub(crate) use policy::*;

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
        if live_worker_threads.contains(&run.thread_id) {
            continue;
        }
        if let Some(action) =
            reconcile_single_run(storage, events_tx, &run, scope, now_ms, wallet_blocked)?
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
    tr: &bistre_protocol::run_machine::RunRecoveryTransition,
) -> BistreResult<bool> {
    let patch = AgentRunUpdate {
        status: Some(tr.status),
        retry_after_ms: tr.clear_retry_after.then_some(None),
        error_key: Some(tr.error_key.map(|k| k.as_key().to_owned())),
        stop_reason: tr.stop_reason.clone().map(Some),
        ..AgentRunUpdate::default()
    };
    let tid = Some(run.thread_id.clone());
    transition_non_terminal_run_emitting(storage, events_tx, tid, &run.id, patch, true)
        .map(|updated| updated.is_some())
}

fn reconcile_single_run(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    run: &AgentRunRecord,
    scope: ReconcileScope,
    now_ms: i64,
    wallet_blocked: bool,
) -> BistreResult<Option<RecoveryAction>> {
    let steps = storage.list_run_steps(&run.id)?;
    let intents = storage.list_tool_execution_intents(&run.id)?;
    let Some(decision) = decide_run_recovery(run, &steps, &intents, scope, wallet_blocked, now_ms)
    else {
        return Ok(None);
    };
    if let Some(tr) = &decision.transition
        && !apply_reconcile_transition(storage, events_tx, run, tr)?
    {
        return Ok(None);
    }
    settle_intents_for_policy(storage, &intents, decision.intent_policy, now_ms)?;
    if let Some((key, detail)) = decision.diagnostic {
        crate::events::emit_diag(events_tx, key, detail);
    }
    Ok(decision.action)
}

fn settle_intents_for_policy(
    storage: &StorageHandle,
    intents: &[bistre_storage::ToolExecutionIntent],
    policy: IntentSettlementPolicy,
    now_ms: i64,
) -> BistreResult<()> {
    match policy {
        IntentSettlementPolicy::None => {}
        IntentSettlementPolicy::ResetReplaySafeToPending => {
            for safe_intent in collect_replayable_intents(intents) {
                if safe_intent.state == ToolIntentState::Executing {
                    storage.transition_tool_execution_intent(
                        safe_intent.run_id,
                        safe_intent.tool_call_id,
                        ToolIntentState::Pending,
                        now_ms,
                    )?;
                }
            }
        }
        IntentSettlementPolicy::FailPending => {
            for intent in intents
                .iter()
                .filter(|intent| intent.state == ToolIntentState::Pending)
            {
                storage.transition_tool_execution_intent(
                    intent.run_id.clone(),
                    intent.tool_call_id.clone(),
                    ToolIntentState::Failed,
                    now_ms,
                )?;
            }
        }
        IntentSettlementPolicy::SettleWalletBlock => {
            for intent in intents.iter().filter(|intent| {
                matches!(
                    intent.state,
                    ToolIntentState::Pending | ToolIntentState::Executing
                )
            }) {
                let next_state =
                    if !intent.replay_safe && intent.state == ToolIntentState::Executing {
                        ToolIntentState::Indeterminate
                    } else {
                        ToolIntentState::Failed
                    };
                storage.transition_tool_execution_intent(
                    intent.run_id.clone(),
                    intent.tool_call_id.clone(),
                    next_state,
                    now_ms,
                )?;
            }
        }
        IntentSettlementPolicy::MarkNonIdempotentIndeterminate => {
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
        }
    }
    Ok(())
}

#[cfg(test)]
#[path = "runner/runner_tests.rs"]
mod tests;
