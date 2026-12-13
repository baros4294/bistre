//! `task_control` tool dispatch and reactive end-of-turn wakeup / goal-check coordination.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, EngineEvent, GoalStatus, MoneyMicros, RunStatus,
    ToolRiskTier,
};
use bistre_storage::{AgentRunUpdate, StorageHandle};
use serde_json::Value;
use tokio::sync::broadcast;

use crate::bg_tasks::{BackgroundTaskManager, MAX_REACTIVE_WAKEUPS};
use crate::events::{emit, emit_logged, note_write};
use crate::providers::until_cancelled;
use crate::tools::ToolExecutionOutput;
use crate::turn_context::{Steering, StreamServices, continue_with_bg_wakeups, take_steering};

/// Dispatches the `task_control` tool (`list`, `status`, `send_input`, `kill`).
pub(crate) async fn dispatch_task_control(
    bg_tasks: &BackgroundTaskManager,
    thread_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let action = args.get("action").and_then(Value::as_str).unwrap_or("list");
    let task_id = args.get("task_id").and_then(Value::as_str).unwrap_or("");
    match action {
        "list" => {
            let tasks = bg_tasks.list_tasks(Some(thread_id), 25)?;
            let text = if tasks.is_empty() {
                "No background tasks in this chat.".to_owned()
            } else {
                tasks
                    .iter()
                    .map(|t| {
                        format!(
                            "- {} [{}] {}{}",
                            t.id,
                            t.status.as_str(),
                            t.label,
                            if t.is_daemon { " (daemon)" } else { "" }
                        )
                    })
                    .collect::<Vec<_>>()
                    .join("\n")
            };
            Ok(ToolExecutionOutput {
                tool_name: "task_control".to_owned(),
                risk_tier: ToolRiskTier::Tier0ReadOnly,
                ok: true,
                summary: format!("{} background tasks", tasks.len()),
                output_text: text,
                diff_text: None,
                checkpoint_id: None,
                duration_ms: 0,
                media_attachments: Vec::new(),
            })
        }
        "status" => {
            let rec = bg_tasks
                .read_task_output(task_id)?
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            let text = format!(
                "Task {} ({})\nStatus: {}\nExit code: {}\n\n{}",
                rec.id,
                rec.label,
                rec.status.as_str(),
                rec.exit_code
                    .map_or_else(|| "-".to_owned(), |c| c.to_string()),
                rec.output_tail
            );
            Ok(ToolExecutionOutput {
                tool_name: "task_control".to_owned(),
                risk_tier: ToolRiskTier::Tier0ReadOnly,
                ok: true,
                summary: format!("status {}: {}", rec.id, rec.status.as_str()),
                output_text: text,
                diff_text: None,
                checkpoint_id: None,
                duration_ms: 0,
                media_attachments: Vec::new(),
            })
        }
        "send_input" => {
            let input = args
                .get("input")
                .and_then(Value::as_str)
                .ok_or_else(|| BistreError::new(DiagnosticKey::InvalidInput))?;
            bg_tasks.send_input(task_id, input).await?;
            Ok(ToolExecutionOutput {
                tool_name: "task_control".to_owned(),
                risk_tier: ToolRiskTier::Tier1ReversibleEdit,
                ok: true,
                summary: format!("sent input to {task_id}"),
                output_text: "Input delivered to task stdin.".to_owned(),
                diff_text: None,
                checkpoint_id: None,
                duration_ms: 0,
                media_attachments: Vec::new(),
            })
        }
        "kill" => {
            let killed = bg_tasks.kill_task(task_id);
            Ok(ToolExecutionOutput {
                tool_name: "task_control".to_owned(),
                risk_tier: ToolRiskTier::Tier1ReversibleEdit,
                ok: killed,
                summary: format!("kill {task_id}"),
                output_text: if killed {
                    "Background task terminated.".to_owned()
                } else {
                    "Background task was not running.".to_owned()
                },
                diff_text: None,
                checkpoint_id: None,
                duration_ms: 0,
                media_attachments: Vec::new(),
            })
        }
        _ => Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "unknown_task_action",
        )),
    }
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
    match storage.list_pending_steering(thread_id) {
        Ok(pending) if !pending.is_empty() => {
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
        Ok(_) => {}
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                thread_id,
                "failed to read pending steering before reactive wait"
            );
        }
    }

    // 2. Drain background completions that already finished while the turn was streaming.
    let mut wakeups = services.bg_tasks.drain_wakeups(thread_id);
    if !wakeups.is_empty() && *reactive_wakeups < MAX_REACTIVE_WAKEUPS {
        *reactive_wakeups = reactive_wakeups.saturating_add(1);
        crate::goal::update_live_status(storage, events_tx, thread_id, GoalStatus::Active, None);
        let st = continue_with_bg_wakeups(
            storage, events_tx, thread_id, run_id, parent_id, step_index, total_cost, &wakeups,
        );
        return (st, false);
    }

    // 3. Suspend reactively with 0 polling and 0 tokens while non-daemon background tasks run.
    if services.bg_tasks.has_active_non_daemon_tasks(thread_id)
        && *reactive_wakeups < MAX_REACTIVE_WAKEUPS
    {
        match storage.update_agent_run(
            run_id.to_owned(),
            AgentRunUpdate {
                status: Some(RunStatus::WaitingForTasks),
                ..AgentRunUpdate::default()
            },
        ) {
            Ok(run) => emit(events_tx, EngineEvent::RunStateChanged { run }),
            Err(err) => {
                tracing::warn!(
                    key = err.key.as_key(),
                    run_id,
                    "failed to transition agent run to waiting_for_tasks"
                );
            }
        }
        crate::goal::update_live_status(
            storage,
            events_tx,
            thread_id,
            GoalStatus::WaitingTasks,
            None,
        );
        let notifier = services.bg_tasks.wakeup_notifier(thread_id);
        tokio::select! {
            () = notifier.notified() => {}
            () = services.wake.notified() => {}
            () = until_cancelled(cancel_flag) => {
                return (Steering::Done, true);
            }
        }
        if cancel_flag.load(Ordering::SeqCst) {
            return (Steering::Done, true);
        }
        match storage.update_agent_run(
            run_id.to_owned(),
            AgentRunUpdate {
                status: Some(RunStatus::Running),
                ..AgentRunUpdate::default()
            },
        ) {
            Ok(run) => emit(events_tx, EngineEvent::RunStateChanged { run }),
            Err(err) => {
                tracing::warn!(
                    key = err.key.as_key(),
                    run_id,
                    "failed to restore agent run to running after reactive wakeup"
                );
            }
        }
        wakeups = services.bg_tasks.drain_wakeups(thread_id);
        if !wakeups.is_empty() {
            *reactive_wakeups = reactive_wakeups.saturating_add(1);
            crate::goal::update_live_status(
                storage,
                events_tx,
                thread_id,
                GoalStatus::Active,
                None,
            );
            let st = continue_with_bg_wakeups(
                storage, events_tx, thread_id, run_id, parent_id, step_index, total_cost, &wakeups,
            );
            return (st, false);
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
        emit(
            events_tx,
            EngineEvent::DiagnosticRaised {
                key: err.key,
                detail_code: err.detail_code.clone(),
            },
        );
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
    services.provider_backoff.note(
        provider_id,
        std::time::Instant::now(),
        std::time::Duration::from_millis(wait_ms),
    );
    // `Retry now` and cancel both notify `wake`, ending the wait immediately;
    // cancel preserves the shared provider backoff for other runs.
    tokio::select! {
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
mod tests {
    use std::sync::Arc;
    use std::sync::atomic::AtomicBool;
    use std::time::Duration;

    use bistre_protocol::{BackgroundTaskStatus, EngineEvent, GoalStatus, NodeRole, ThreadMode};
    use bistre_storage::StorageHandle;
    use tokio::sync::broadcast;

    use crate::bg_tasks::BackgroundTaskManager;
    use crate::goal::{
        check_due_with_policy, load as load_goal, set_objective, update_live_status,
    };

    #[tokio::test]
    async fn daemon_tasks_do_not_trigger_auto_wakeup_while_normal_tasks_do() {
        let Ok(dir) = tempfile::tempdir() else {
            return;
        };
        let Ok(storage) = StorageHandle::open(dir.path().join("bistre.sqlite")) else {
            return;
        };
        let Ok(thread) = storage.create_thread(None, "bg", ThreadMode::Act, None, None) else {
            return;
        };
        let (tx, _rx) = broadcast::channel::<EngineEvent>(32);
        let mgr = BackgroundTaskManager::new(dir.path().to_path_buf(), Arc::clone(&storage), tx);
        let cancel = Arc::new(AtomicBool::new(false));
        let notify = mgr.wakeup_notifier(&thread.id);

        let cmd = match crate::process_util::preferred_shell() {
            crate::process_util::ShellKind::Pwsh | crate::process_util::ShellKind::PowerShell => {
                "Start-Sleep -Milliseconds 1500; Write-Output done-task"
            }
            crate::process_util::ShellKind::Cmd => "ping -n 4 127.0.0.1 > nul & echo done-task",
            crate::process_util::ShellKind::Sh => "sleep 1.5 && echo done-task",
        };
        let out = mgr
            .run_or_background_shell(
                dir.path(),
                &thread.id,
                "run-1",
                cmd,
                Some("Delayed echo"),
                200,
                false,
                false,
                &cancel,
            )
            .await;
        assert!(out.is_ok());
        assert!(mgr.has_active_non_daemon_tasks(&thread.id));

        let woke = tokio::time::timeout(Duration::from_secs(10), async {
            loop {
                let events = mgr.drain_wakeups(&thread.id);
                if !events.is_empty() {
                    return events;
                }
                notify.notified().await;
            }
        })
        .await;
        assert!(woke.is_ok());
        if let Ok(events) = woke {
            assert_eq!(events.len(), 1);
            assert_eq!(events[0].status, BackgroundTaskStatus::Completed);
            assert!(events[0].output_tail.contains("done-task"));
        }

        // Daemon task must not register as a waking task.
        let daemon_cmd = match crate::process_util::preferred_shell() {
            crate::process_util::ShellKind::Pwsh | crate::process_util::ShellKind::PowerShell => {
                "Start-Sleep -Seconds 5"
            }
            crate::process_util::ShellKind::Cmd => "ping -n 6 127.0.0.1 > nul",
            crate::process_util::ShellKind::Sh => "sleep 5",
        };
        let daemon = mgr
            .run_or_background_shell(
                dir.path(),
                &thread.id,
                "run-1",
                daemon_cmd,
                Some("Dev server"),
                40,
                true,
                true,
                &cancel,
            )
            .await;
        assert!(daemon.is_ok());
        assert!(!mgr.has_active_non_daemon_tasks(&thread.id));
        mgr.kill_thread_tasks(&thread.id);
    }

    #[test]
    fn goal_policy_respects_abnormal_stop_and_active_tasks() {
        let Ok(dir) = tempfile::tempdir() else {
            return;
        };
        let Ok(storage) = StorageHandle::open(dir.path().join("bistre.sqlite")) else {
            return;
        };
        let Ok(thread) = storage.create_thread(None, "goal", ThreadMode::Act, None, None) else {
            return;
        };
        let Ok(user) = storage.append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            "go".to_owned(),
            None,
        ) else {
            return;
        };
        let Ok(reply) = storage.append_node(
            thread.id.clone(),
            Some(user.id),
            NodeRole::Assistant,
            "working".to_owned(),
            None,
        ) else {
            return;
        };
        let saved = set_objective(&storage, &thread.id, "--checks 4 Ship v1.4");
        assert!(saved.is_ok());
        if let Ok(Some(g)) = saved {
            assert_eq!(g.status, GoalStatus::Active);
            assert_eq!(g.max_checks, 4);
            assert_eq!(g.objective, "Ship v1.4");
        }
        assert!(
            check_due_with_policy(&storage, &thread.id, &reply.id, true, true, false)
                .is_ok_and(|v| v.is_none())
        );
        assert!(
            check_due_with_policy(&storage, &thread.id, &reply.id, true, false, true)
                .is_ok_and(|v| v.is_none())
        );
        assert!(
            check_due_with_policy(&storage, &thread.id, &reply.id, false, false, false)
                .is_ok_and(|v| v.is_none())
        );
        let due = check_due_with_policy(&storage, &thread.id, &reply.id, true, false, false);
        assert!(due.is_ok_and(|v| v == Some(1)));
        let (tx, mut rx) = broadcast::channel::<EngineEvent>(8);
        update_live_status(&storage, &tx, &thread.id, GoalStatus::Checking, Some(1));
        assert!(matches!(
            rx.try_recv(),
            Ok(EngineEvent::GoalUpdated {
                status: GoalStatus::Checking,
                check_count: 1,
                ..
            })
        ));
        if let Ok(Some(reloaded)) = load_goal(&storage, &thread.id) {
            assert_eq!(reloaded.check_count, 1);
            assert_eq!(reloaded.status, GoalStatus::Checking);
        }
    }
}
