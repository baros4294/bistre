//! `task_control` tool dispatch and reactive end-of-turn wakeup / goal-check coordination.

use std::sync::Arc;

#[cfg(not(feature = "desktop-host"))]
use bistre_protocol::MoneyMicros;
#[cfg(feature = "desktop-host")]
use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, GoalStatus, MoneyMicros, ToolRiskTier,
};
use bistre_storage::StorageHandle;
#[cfg(feature = "desktop-host")]
use serde_json::Value;
use tokio::sync::broadcast;

#[cfg(feature = "desktop-host")]
use crate::{
    bg_tasks::{BackgroundTaskManager, MAX_REACTIVE_WAKEUPS},
    engine::run_machine::{RunEvent, interpreter::LiveRunStepper},
    providers::{AtomicStopSignal, until_cancelled},
    tools::ToolExecutionOutput,
    turn_context::{RunTurn, Steering, StreamServices, take_steering},
};
#[cfg(not(feature = "desktop-host"))]
use crate::{
    engine::run_machine::interpreter::LiveRunStepper,
    providers::AtomicStopSignal,
    turn_context::{Steering, StreamServices, take_steering},
};

/// Dispatches the `task_control` tool (`list`, `status`, `send_input`, `kill`).
#[cfg(feature = "desktop-host")]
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

#[cfg(feature = "desktop-host")]
#[derive(serde::Serialize)]
struct BgTaskWakeupMeta<'a> {
    bg_task_wakeup: bool,
    origin: &'static str,
    task_ids: &'a [&'a str],
    run_id: &'a str,
}

#[cfg(feature = "desktop-host")]
fn drain_wake_permit(wake: &tokio::sync::Notify) {
    let mut fut = std::pin::pin!(wake.notified());
    let mut cx = std::task::Context::from_waker(std::task::Waker::noop());
    if Future::poll(fut.as_mut(), &mut cx).is_ready() {
        tracing::trace!("consumed pending wake permit before steering check");
    }
}

#[cfg(feature = "desktop-host")]
fn has_pending_steering(storage: &StorageHandle, thread_id: &str) -> bool {
    storage
        .list_pending_steering(thread_id)
        .inspect_err(|e| tracing::warn!(key = e.key.as_key(), thread_id, "steering read failed"))
        .is_ok_and(|pending| !pending.is_empty())
}

#[cfg(feature = "desktop-host")]
async fn has_pending_steering_off_worker(storage: &Arc<StorageHandle>, thread_id: &str) -> bool {
    let tid = thread_id.to_owned();
    match crate::off_worker::off_worker(storage, move |st| Ok(has_pending_steering(st, &tid))).await
    {
        Ok(pending) => pending,
        Err(err) => {
            tracing::warn!(%err, thread_id, "off-worker steering check failed");
            false
        }
    }
}

#[cfg(feature = "desktop-host")]
async fn update_live_status_off_worker(
    storage: &Arc<StorageHandle>,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    thread_id: &str,
    status: GoalStatus,
) {
    let tx = events_tx.clone();
    let tid = thread_id.to_owned();
    if let Err(err) = crate::off_worker::off_worker(storage, move |st| {
        crate::goal::update_live_status(st, &tx, &tid, status, None);
        Ok(())
    })
    .await
    {
        tracing::warn!(%err, thread_id, "off-worker goal live status update failed");
    }
}

async fn take_steering_off_worker(
    storage: &Arc<StorageHandle>,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    thread_id: &str,
    run_id: &str,
    parent_id: String,
    step_index: &mut u32,
    total_cost: MoneyMicros,
    policy: crate::goal::GoalCheckPolicy,
) -> Steering {
    let tx = events_tx.clone();
    let tid = thread_id.to_owned();
    let rid = run_id.to_owned();
    let mut seq = *step_index;
    match crate::off_worker::off_worker(storage, move |st| {
        let steering = take_steering(st, &tx, &tid, &rid, parent_id, &mut seq, total_cost, policy);
        Ok((steering, seq))
    })
    .await
    {
        Ok((steering, next_seq)) => {
            *step_index = next_seq;
            steering
        }
        Err(err) => {
            tracing::warn!(%err, thread_id, "off-worker take_steering failed");
            Steering::Done
        }
    }
}

/// Resolves end-of-turn continuation: user steering first, then completed background task
/// wakeups, then zero-polling `WaitingForTasks` suspension if non-daemon background tasks or
/// async subagents remain active, and finally `goal_check` rehook only when zero tasks are
/// active and the reply ended normally.
#[cfg(feature = "desktop-host")]
pub(crate) async fn resolve_turn_continuation(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    cancel_flag: &Arc<AtomicStopSignal>,
    thread_id: &str,
    run_id: &str,
    parent_id: String,
    step_index: &mut u32,
    total_cost: MoneyMicros,
    reactive_wakeups: &mut u32,
    goal_complete_offered: bool,
    abnormal_stop: bool,
    persistent_mode: bool,
    run_stepper: Option<&LiveRunStepper<'_>>,
) -> (Steering, bool, bool) {
    let mut policy = crate::goal::GoalCheckPolicy {
        goal_complete_offered,
        abnormal_stop,
        has_active_tasks: true,
        persistent_mode,
    };
    if has_pending_steering_off_worker(storage, thread_id).await {
        drain_wake_permit(&services.wake);
        let st = take_steering_off_worker(
            storage, events_tx, thread_id, run_id, parent_id, step_index, total_cost, policy,
        )
        .await;
        return (st, false, false);
    }
    let mut wakeups = if *reactive_wakeups < MAX_REACTIVE_WAKEUPS {
        services.bg_tasks.drain_wakeups(thread_id)
    } else {
        Vec::new()
    };
    let mut waited_for_tasks = false;
    if wakeups.is_empty()
        && *reactive_wakeups < MAX_REACTIVE_WAKEUPS
        && services.bg_tasks.has_active_non_daemon_tasks(thread_id)
    {
        waited_for_tasks = true;
        if let Some(stepper) = run_stepper {
            stepper.step_event(RunEvent::WaitingForTasksEntered);
        }
        update_live_status_off_worker(storage, events_tx, thread_id, GoalStatus::WaitingTasks)
            .await;
        let notifier = services.bg_tasks.wakeup_notifier(thread_id);
        loop {
            if cancel_flag.is_stopped() {
                return (Steering::Done, true, true);
            }
            drain_wake_permit(&services.wake);
            if has_pending_steering_off_worker(storage, thread_id).await {
                break;
            }
            wakeups = services.bg_tasks.drain_wakeups(thread_id);
            if !wakeups.is_empty() || !services.bg_tasks.has_active_non_daemon_tasks(thread_id) {
                break;
            }
            tokio::select! {
                biased;
                () = until_cancelled(cancel_flag) => return (Steering::Done, true, true),
                () = notifier.notified() => {}
                () = services.wake.notified() => {}
            }
        }
        if cancel_flag.is_stopped() {
            return (Steering::Done, true, true);
        }
        if wakeups.is_empty() {
            wakeups = services.bg_tasks.drain_wakeups(thread_id);
        }
    }
    if !wakeups.is_empty() {
        *reactive_wakeups = reactive_wakeups.saturating_add(1);
        update_live_status_off_worker(storage, events_tx, thread_id, GoalStatus::Active).await;
        let text = wakeups
            .iter()
            .map(crate::bg_tasks::CompletedWakeup::format_prompt_block)
            .collect::<Vec<_>>()
            .join("\n");
        let ids: Vec<&str> = wakeups.iter().map(|w| w.id.as_str()).collect();
        let meta = match serde_json::to_string(&BgTaskWakeupMeta {
            bg_task_wakeup: true,
            origin: "bg_task_wakeup",
            task_ids: &ids,
            run_id,
        }) {
            Ok(json) => json,
            Err(err) => {
                tracing::warn!(%err, "failed to serialize background task wakeup metadata");
                r#"{"bg_task_wakeup":true,"origin":"bg_task_wakeup"}"#.to_owned()
            }
        };
        let tx = events_tx.clone();
        let tid = thread_id.to_owned();
        let rid = run_id.to_owned();
        let mut seq = *step_index;
        let st = match crate::off_worker::off_worker(storage, move |st| {
            let turn = RunTurn {
                storage: st,
                events_tx: &tx,
                thread_id: &tid,
                run_id: &rid,
                total_cost,
            };
            let next = turn.continue_with(parent_id, &text, meta, "bg_task_wakeup", &mut seq);
            Ok((next, seq))
        })
        .await
        {
            Ok((next, next_seq)) => {
                *step_index = next_seq;
                next
            }
            Err(err) => {
                tracing::warn!(%err, thread_id, "off-worker bg_task_wakeup continue failed");
                Steering::Done
            }
        };
        return (st, false, waited_for_tasks);
    }
    policy.has_active_tasks = services.bg_tasks.has_active_non_daemon_tasks(thread_id);
    drain_wake_permit(&services.wake);
    let st = take_steering_off_worker(
        storage, events_tx, thread_id, run_id, parent_id, step_index, total_cost, policy,
    )
    .await;
    (st, false, waited_for_tasks)
}

#[cfg(not(feature = "desktop-host"))]
pub(crate) async fn resolve_turn_continuation(
    storage: &Arc<StorageHandle>,
    _services: &StreamServices,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    _cancel_flag: &Arc<AtomicStopSignal>,
    thread_id: &str,
    run_id: &str,
    parent_id: String,
    step_index: &mut u32,
    total_cost: MoneyMicros,
    _reactive_wakeups: &mut u32,
    goal_complete_offered: bool,
    abnormal_stop: bool,
    persistent_mode: bool,
    _run_stepper: Option<&LiveRunStepper<'_>>,
) -> (Steering, bool, bool) {
    let policy = crate::goal::GoalCheckPolicy {
        goal_complete_offered,
        abnormal_stop,
        has_active_tasks: false,
        persistent_mode,
    };
    let st = take_steering_off_worker(
        storage, events_tx, thread_id, run_id, parent_id, step_index, total_cost, policy,
    )
    .await;
    (st, false, false)
}

#[cfg(all(test, feature = "desktop-host"))]
#[path = "reactive_wakeup_tests.rs"]
mod tests;
