//! `task_control` tool dispatch and reactive end-of-turn wakeup / goal-check coordination.

use std::{
    sync::Arc,
    sync::atomic::{AtomicBool, Ordering},
};

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, EngineEvent, GoalStatus, MoneyMicros, RunStatus,
    ToolRiskTier,
};
use bistre_storage::StorageHandle;
use serde_json::Value;
use tokio::sync::broadcast;

use crate::{
    bg_tasks::{BackgroundTaskManager, MAX_REACTIVE_WAKEUPS},
    engine::run_machine::interpreter::persist_live_status,
    providers::until_cancelled,
    tools::ToolExecutionOutput,
    turn_context::{RunTurn, Steering, StreamServices, take_steering},
};

/// Dispatches the `task_control` tool (`list`, `status`, `send_input`, `kill`).
pub async fn dispatch_task_control(
    bg_tasks: &BackgroundTaskManager,
    thread_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let action = args.get("action").and_then(Value::as_str).unwrap_or("list");
    let task_id = args.get("task_id").and_then(Value::as_str).unwrap_or("");
    let (tier, ok, summary, out) = match action {
        "list" => {
            let tasks = bg_tasks.list_tasks(Some(thread_id), 25)?;
            (
                ToolRiskTier::Tier0ReadOnly,
                true,
                format!("{} background tasks", tasks.len()),
                crate::agent::bg_task_io::format_task_list(&tasks),
            )
        }
        "status" => {
            let rec = bg_tasks
                .read_task_output_for_thread(thread_id, task_id)?
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            (
                ToolRiskTier::Tier0ReadOnly,
                true,
                format!("status {}: {}", rec.id, rec.status.as_str()),
                crate::agent::bg_task_io::format_task_status(&rec),
            )
        }
        "send_input" => {
            let input = args
                .get("input")
                .and_then(Value::as_str)
                .ok_or_else(|| BistreError::new(DiagnosticKey::InvalidInput))?;
            bg_tasks
                .send_input_for_thread(thread_id, task_id, input)
                .await?;
            (
                ToolRiskTier::Tier2ExternalSideEffect,
                true,
                format!("sent input to {task_id}"),
                "Input delivered to task stdin.".to_owned(),
            )
        }
        "kill" => {
            let killed = bg_tasks.kill_task_for_thread(thread_id, task_id)?;
            let msg = if killed {
                "Background task terminated."
            } else {
                "Background task was not running."
            };
            (
                ToolRiskTier::Tier1ReversibleEdit,
                killed,
                format!("kill {task_id}"),
                msg.to_owned(),
            )
        }
        _ => return Err(crate::tool_spill::err_invalid("unknown_task_action")),
    };
    Ok(ToolExecutionOutput::simple(
        "task_control",
        tier,
        ok,
        summary,
        out,
    ))
}

fn has_pending_steering(storage: &StorageHandle, thread_id: &str) -> bool {
    storage
        .list_pending_steering(thread_id)
        .inspect_err(|e| tracing::warn!(key = e.key.as_key(), thread_id, "steering read failed"))
        .is_ok_and(|pending| !pending.is_empty())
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
    let mut policy = crate::goal::GoalCheckPolicy {
        goal_complete_offered,
        abnormal_stop,
        has_active_tasks: true,
        persistent_mode,
    };
    if has_pending_steering(storage, thread_id) {
        let st = take_steering(
            storage, events_tx, thread_id, run_id, parent_id, step_index, total_cost, policy,
        );
        return (st, false);
    }
    let mut wakeups = if *reactive_wakeups < MAX_REACTIVE_WAKEUPS {
        services.bg_tasks.drain_wakeups(thread_id)
    } else {
        Vec::new()
    };
    if wakeups.is_empty()
        && *reactive_wakeups < MAX_REACTIVE_WAKEUPS
        && services.bg_tasks.has_active_non_daemon_tasks(thread_id)
    {
        persist_live_status(
            storage,
            Some((events_tx, None)),
            run_id,
            RunStatus::WaitingForTasks,
            None,
        );
        crate::goal::update_live_status(
            storage,
            events_tx,
            thread_id,
            GoalStatus::WaitingTasks,
            None,
        );
        let notifier = services.bg_tasks.wakeup_notifier(thread_id);
        loop {
            if cancel_flag.load(Ordering::SeqCst) {
                return (Steering::Done, true);
            }
            if has_pending_steering(storage, thread_id) {
                break;
            }
            wakeups = services.bg_tasks.drain_wakeups(thread_id);
            if !wakeups.is_empty() || !services.bg_tasks.has_active_non_daemon_tasks(thread_id) {
                break;
            }
            tokio::select! {
                biased;
                () = until_cancelled(cancel_flag) => return (Steering::Done, true),
                () = notifier.notified() => {}
                () = services.wake.notified() => {}
            }
        }
        if cancel_flag.load(Ordering::SeqCst) {
            return (Steering::Done, true);
        }
        persist_live_status(
            storage,
            Some((events_tx, None)),
            run_id,
            RunStatus::Running,
            None,
        );
        if wakeups.is_empty() {
            wakeups = services.bg_tasks.drain_wakeups(thread_id);
        }
    }
    if !wakeups.is_empty() {
        *reactive_wakeups = reactive_wakeups.saturating_add(1);
        crate::goal::update_live_status(storage, events_tx, thread_id, GoalStatus::Active, None);
        let text = wakeups
            .iter()
            .map(crate::bg_tasks::CompletedWakeup::format_prompt_block)
            .collect::<Vec<_>>()
            .join("\n");
        let ids: Vec<&str> = wakeups.iter().map(|w| w.id.as_str()).collect();
        let meta = serde_json::json!({
            "bg_task_wakeup": true,
            crate::goal::TURN_ORIGIN_KEY: "bg_task_wakeup",
            "task_ids": ids,
            "run_id": run_id,
        })
        .to_string();
        let turn = RunTurn {
            storage,
            events_tx,
            thread_id,
            run_id,
            total_cost,
        };
        return (
            turn.continue_with(parent_id, &text, meta, "bg_task_wakeup", step_index),
            false,
        );
    }
    policy.has_active_tasks = services.bg_tasks.has_active_non_daemon_tasks(thread_id);
    let st = take_steering(
        storage, events_tx, thread_id, run_id, parent_id, step_index, total_cost, policy,
    );
    (st, false)
}

#[cfg(test)]
#[path = "reactive_wakeup_tests.rs"]
mod tests;
