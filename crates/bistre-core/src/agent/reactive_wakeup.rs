//! `task_control` tool dispatch and reactive end-of-turn wakeup / goal-check coordination.

use std::{
    sync::Arc,
    sync::atomic::{AtomicBool, Ordering},
};

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, EngineEvent, GoalStatus, MoneyMicros, RunStatus,
    ToolRiskTier,
};
use bistre_storage::{AgentRunUpdate, StorageHandle};
use serde_json::Value;
use tokio::sync::broadcast;

use crate::{
    bg_tasks::{BackgroundTaskManager, MAX_REACTIVE_WAKEUPS},
    events::{emit, emit_logged, note_write},
    providers::until_cancelled,
    tools::ToolExecutionOutput,
    turn_context::{Steering, StreamServices, continue_with_bg_wakeups, take_steering},
};

/// Dispatches the `task_control` tool (`list`, `status`, `send_input`, `kill`).
pub async fn dispatch_task_control(
    bg_tasks: &BackgroundTaskManager,
    thread_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let action = args.get("action").and_then(Value::as_str).unwrap_or("list");
    let task_id = args.get("task_id").and_then(Value::as_str).unwrap_or("");
    match action {
        "list" => {
            let tasks = bg_tasks.list_tasks(Some(thread_id), 25)?;
            Ok(task_control_output(
                ToolRiskTier::Tier0ReadOnly,
                true,
                format!("{} background tasks", tasks.len()),
                crate::agent::bg_task_io::format_task_list(&tasks),
            ))
        }
        "status" => {
            let rec = bg_tasks
                .read_task_output_for_thread(thread_id, task_id)?
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            Ok(task_control_output(
                ToolRiskTier::Tier0ReadOnly,
                true,
                format!("status {}: {}", rec.id, rec.status.as_str()),
                crate::agent::bg_task_io::format_task_status(&rec),
            ))
        }
        "send_input" => {
            let input = args
                .get("input")
                .and_then(Value::as_str)
                .ok_or_else(|| BistreError::new(DiagnosticKey::InvalidInput))?;
            bg_tasks
                .send_input_for_thread(thread_id, task_id, input)
                .await?;
            Ok(task_control_output(
                ToolRiskTier::Tier2ExternalSideEffect,
                true,
                format!("sent input to {task_id}"),
                "Input delivered to task stdin.",
            ))
        }
        "kill" => {
            let killed = bg_tasks.kill_task_for_thread(thread_id, task_id)?;
            Ok(task_control_output(
                ToolRiskTier::Tier1ReversibleEdit,
                killed,
                format!("kill {task_id}"),
                if killed {
                    "Background task terminated."
                } else {
                    "Background task was not running."
                },
            ))
        }
        _ => Err(crate::tool_spill::err_invalid("unknown_task_action")),
    }
}

fn task_control_output(
    risk_tier: ToolRiskTier,
    ok: bool,
    summary: String,
    output_text: impl Into<String>,
) -> ToolExecutionOutput {
    ToolExecutionOutput::simple("task_control", risk_tier, ok, summary, output_text)
}

fn set_run_status(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    run_id: &str,
    status: RunStatus,
    msg: &str,
) {
    match crate::engine::run_machine::transitions::transition_agent_run(
        storage,
        run_id,
        AgentRunUpdate {
            status: Some(status),
            ..AgentRunUpdate::default()
        },
    ) {
        Ok(run) => emit(events_tx, EngineEvent::RunStateChanged { run }),
        Err(err) => tracing::warn!(key = err.key.as_key(), run_id, "{msg}"),
    }
}

fn has_pending_steering(storage: &StorageHandle, thread_id: &str, msg: &str) -> bool {
    match storage.list_pending_steering(thread_id) {
        Ok(pending) => !pending.is_empty(),
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), thread_id, "{msg}");
            false
        }
    }
}

#[expect(
    clippy::too_many_arguments,
    reason = "Forwards turn continuation context into continue_with_bg_wakeups."
)]
fn activate_bg_wakeups(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    thread_id: &str,
    run_id: &str,
    parent_id: String,
    step_index: &mut u32,
    total_cost: MoneyMicros,
    reactive_wakeups: &mut u32,
    wakeups: &[crate::bg_tasks::CompletedWakeup],
) -> (Steering, bool) {
    *reactive_wakeups = reactive_wakeups.saturating_add(1);
    crate::goal::update_live_status(storage, events_tx, thread_id, GoalStatus::Active, None);
    let st = continue_with_bg_wakeups(
        storage, events_tx, thread_id, run_id, parent_id, step_index, total_cost, wakeups,
    );
    (st, false)
}

/// Resolves end-of-turn continuation: user steering first, then completed background task
/// wakeups, then zero-polling `WaitingForTasks` suspension if non-daemon background tasks or
/// async subagents remain active, and finally `goal_check` rehook only when zero tasks are
/// active and the reply ended normally.
#[expect(
    clippy::too_many_arguments,
    reason = "Coordinates steering, reactive background task suspension, and goal-check handoff."
)]
pub(crate) async fn resolve_turn_continuation(
    storage: &StorageHandle,
    services: &StreamServices,
    events_tx: &broadcast::Sender<EngineEvent>,
    cancel_flag: &Arc<AtomicBool>,
    thread_id: &str,
    run_id: &str,
    parent_id: String,
    step_index: &mut u32,
    total_cost: MoneyMicros,
    reactive_wakeups: &mut u32,
    goal_complete_offered: bool,
    abnormal_stop: bool,
    persistent_mode: bool,
) -> (Steering, bool) {
    // 1. User steering takes priority over background tasks and goal checks.
    if has_pending_steering(
        storage,
        thread_id,
        "failed to read pending steering before reactive wait",
    ) {
        let policy = crate::goal::GoalCheckPolicy {
            goal_complete_offered,
            abnormal_stop,
            has_active_tasks: true,
            persistent_mode,
        };
        let st = take_steering(
            storage, events_tx, thread_id, run_id, parent_id, step_index, total_cost, policy,
        );
        return (st, false);
    }

    // 2. Drain background completions that already finished while the turn was streaming.
    // Check MAX_REACTIVE_WAKEUPS BEFORE draining so wakeups are not silently discarded at the cap.
    if *reactive_wakeups < MAX_REACTIVE_WAKEUPS {
        let wakeups = services.bg_tasks.drain_wakeups(thread_id);
        if !wakeups.is_empty() {
            return activate_bg_wakeups(
                storage,
                events_tx,
                thread_id,
                run_id,
                parent_id,
                step_index,
                total_cost,
                reactive_wakeups,
                &wakeups,
            );
        }
    }

    // 3. Suspend reactively with 0 polling and 0 tokens while non-daemon background tasks run.
    if services.bg_tasks.has_active_non_daemon_tasks(thread_id)
        && *reactive_wakeups < MAX_REACTIVE_WAKEUPS
    {
        set_run_status(
            storage,
            events_tx,
            run_id,
            RunStatus::WaitingForTasks,
            "failed to transition agent run to waiting_for_tasks",
        );
        crate::goal::update_live_status(
            storage,
            events_tx,
            thread_id,
            GoalStatus::WaitingTasks,
            None,
        );
        let notifier = services.bg_tasks.wakeup_notifier(thread_id);
        let mut wakeups = Vec::new();
        loop {
            if cancel_flag.load(Ordering::SeqCst) {
                return (Steering::Done, true);
            }
            if has_pending_steering(
                storage,
                thread_id,
                "failed to read pending steering during reactive wait",
            ) {
                break;
            }
            wakeups = services.bg_tasks.drain_wakeups(thread_id);
            if !wakeups.is_empty() || !services.bg_tasks.has_active_non_daemon_tasks(thread_id) {
                break;
            }
            tokio::select! {
                biased;
                () = until_cancelled(cancel_flag) => {
                    return (Steering::Done, true);
                }
                () = notifier.notified() => {}
                () = services.wake.notified() => {}
            }
        }
        if cancel_flag.load(Ordering::SeqCst) {
            return (Steering::Done, true);
        }
        set_run_status(
            storage,
            events_tx,
            run_id,
            RunStatus::Running,
            "failed to restore agent run to running after reactive wakeup",
        );
        if wakeups.is_empty() {
            wakeups = services.bg_tasks.drain_wakeups(thread_id);
        }
        if !wakeups.is_empty() {
            return activate_bg_wakeups(
                storage,
                events_tx,
                thread_id,
                run_id,
                parent_id,
                step_index,
                total_cost,
                reactive_wakeups,
                &wakeups,
            );
        }
    }

    // 4. Zero active non-daemon tasks: evaluate late steering or goal_check rehook.
    let policy = crate::goal::GoalCheckPolicy {
        goal_complete_offered,
        abnormal_stop,
        has_active_tasks: services.bg_tasks.has_active_non_daemon_tasks(thread_id),
        persistent_mode,
    };
    let st = take_steering(
        storage, events_tx, thread_id, run_id, parent_id, step_index, total_cost, policy,
    );
    (st, false)
}

/// Outcome of a retryable provider-failure backoff wait.
pub(crate) enum RetryWaitOutcome {
    /// Wait finished (or user tapped `Retry now`); run should try the next attempt.
    Retry,
    /// Backoff budget exhausted; caller should fail the run with the error key.
    BudgetExhausted,
    /// Run was cancelled while waiting.
    Cancelled,
}

/// Computes bounded retry backoff, emits `RunBackoffWaiting`, and waits reactively on
/// either the backoff duration or `services.wake` (`Retry now` / cancel).
#[expect(
    clippy::too_many_arguments,
    reason = "Coordinates backoff budget, step log, provider backoff table, and reactive wake."
)]
pub(crate) async fn wait_retry_backoff(
    storage: &StorageHandle,
    services: &StreamServices,
    events_tx: &broadcast::Sender<EngineEvent>,
    cancel_flag: &Arc<AtomicBool>,
    thread_id: &str,
    run_id: &str,
    provider_id: &str,
    step_id: Option<&str>,
    elapsed_ms: i64,
    err: &BistreError,
    retry_attempt: &mut u32,
    retry_started: &mut Option<std::time::Instant>,
) -> RetryWaitOutcome {
    let budget = crate::agent::RETRY_WATCHDOG_MAX_WAIT_SECS;
    let hint_secs = crate::error_policy::retry_after_from_detail(err.detail_code.as_deref())
        .map(|ms| ms.div_ceil(1000));
    // Wall-clock since the first failure (oh-my-pi): `Retry now` and early wakes
    // spend only the time that actually passed.
    let first_failure = *retry_started.get_or_insert_with(std::time::Instant::now);
    let waited_secs = first_failure.elapsed().as_secs();
    let Some(wait_ms) = crate::agent::compute_backoff_wait_ms(
        *retry_attempt,
        hint_secs,
        waited_secs,
        budget,
        crate::agent::jitter_seed(run_id),
    ) else {
        crate::events::emit_diag(events_tx, err.key, err.detail_code.clone());
        return RetryWaitOutcome::BudgetExhausted;
    };
    *retry_attempt = retry_attempt.saturating_add(1);
    if let Some(st_id) = step_id {
        note_write(
            "run_step_complete",
            storage.complete_run_step(
                st_id.to_owned(),
                "retrying".to_owned(),
                serde_json::json!({ "error": err.key.as_key(), "retry_in_ms": wait_ms })
                    .to_string(),
                elapsed_ms,
            ),
        );
    }
    let detail_suffix = err
        .detail_code
        .as_deref()
        .filter(|d| !d.trim().is_empty())
        .map_or_default(|d| format!(";detail={d}"));
    let ev = EngineEvent::DiagnosticRaised {
        key: DiagnosticKey::RunBackoffWaiting,
        detail_code: Some(format!(
            "retry_in_ms={wait_ms};attempt={retry_attempt};reason={}{detail_suffix}",
            err.key.as_key()
        )),
    };
    emit_logged(storage, events_tx, Some(thread_id.to_owned()), ev);
    if services.advance_replay_clock(i64::try_from(wait_ms).unwrap_or(0)) {
        return if cancel_flag.load(Ordering::SeqCst) {
            RetryWaitOutcome::Cancelled
        } else {
            RetryWaitOutcome::Retry
        };
    }
    services.provider_backoff.note(
        provider_id,
        std::time::Instant::now(),
        std::time::Duration::from_millis(wait_ms),
    );
    // `Retry now` and cancel both end the wait immediately; cancel uses `until_cancelled`
    // directly and preserves the shared provider backoff for other runs.
    tokio::select! {
        biased;
        () = until_cancelled(cancel_flag) => {}
        () = tokio::time::sleep(std::time::Duration::from_millis(wait_ms)) => {}
        () = services.wake.notified() => {
            if !cancel_flag.load(Ordering::SeqCst) {
                services.provider_backoff.clear(provider_id);
            }
        }
    }
    if cancel_flag.load(Ordering::SeqCst) {
        RetryWaitOutcome::Cancelled
    } else {
        RetryWaitOutcome::Retry
    }
}

#[cfg(test)]
#[path = "reactive_wakeup_tests.rs"]
mod tests;
