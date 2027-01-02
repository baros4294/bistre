use std::sync::Arc;
use std::time::Duration;

use bistre_protocol::{BackgroundTaskStatus, EngineEvent, GoalStatus, NodeRole, ThreadMode};
use bistre_storage::StorageHandle;
use tokio::sync::broadcast;

use crate::bg_tasks::{BackgroundTaskManager, ShellLaunchMode};
use crate::goal::{check_due_with_policy, load as load_goal, set_objective, update_live_status};

#[tokio::test]
async fn daemon_tasks_not_trigger_auto() {
    let Ok(dir) = tempfile::tempdir() else {
        return;
    };
    let Ok(storage) = StorageHandle::open(dir.path().join("bistre.sqlite")) else {
        return;
    };
    let Ok(thread) = storage.create_thread(None, "bg", ThreadMode::Act, None, None) else {
        return;
    };
    let (tx, _rx) = broadcast::channel::<crate::BroadcastEvent>(32);
    let mgr = BackgroundTaskManager::new(dir.path().to_path_buf(), Arc::clone(&storage), tx);
    let cancel = Arc::new(crate::providers::AtomicStopSignal::new());
    let notify = mgr.wakeup_notifier(&thread.id);

    let cmd = match bistre_platform::process_util::preferred_shell() {
        bistre_platform::process_util::ShellKind::Pwsh
        | bistre_platform::process_util::ShellKind::PowerShell => {
            "Start-Sleep -Milliseconds 1500; Write-Output done-task"
        }
        bistre_platform::process_util::ShellKind::Cmd => {
            "ping -n 4 127.0.0.1 > nul & echo done-task"
        }
        bistre_platform::process_util::ShellKind::Sh => "sleep 1.5 && echo done-task",
    };
    let out = mgr
        .run_or_background_shell(
            dir.path(),
            &thread.id,
            "run-1",
            cmd,
            Some("Delayed echo"),
            ShellLaunchMode::from_flags(None, None, Some(200)),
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
        assert!(events.first().is_some_and(|e| {
            e.status == BackgroundTaskStatus::Completed && e.output_tail.contains("done-task")
        }));
    }

    // Daemon task must not register as a waking task.
    let daemon_cmd = match bistre_platform::process_util::preferred_shell() {
        bistre_platform::process_util::ShellKind::Pwsh
        | bistre_platform::process_util::ShellKind::PowerShell => "Start-Sleep -Seconds 5",
        bistre_platform::process_util::ShellKind::Cmd => "ping -n 6 127.0.0.1 > nul",
        bistre_platform::process_util::ShellKind::Sh => "sleep 5",
    };
    let daemon = mgr
        .run_or_background_shell(
            dir.path(),
            &thread.id,
            "run-1",
            daemon_cmd,
            Some("Dev server"),
            ShellLaunchMode::ImmediateBackground { is_daemon: true },
            &cancel,
        )
        .await;
    assert!(daemon.is_ok());
    assert!(!mgr.has_active_non_daemon_tasks(&thread.id));
    mgr.kill_thread_tasks(&thread.id);
}

#[test]
fn goal_policy_obey_abnormal_stop() {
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
    for (a, b, c) in [
        (true, true, false),
        (true, false, true),
        (false, false, false),
    ] {
        assert!(
            check_due_with_policy(&storage, &thread.id, &reply.id, a, b, c)
                .is_ok_and(|v| v.is_none())
        );
    }
    let due = check_due_with_policy(&storage, &thread.id, &reply.id, true, false, false);
    assert!(due.is_ok_and(|v| v == Some(1)));
    let (tx, mut rx) = broadcast::channel::<crate::BroadcastEvent>(8);
    update_live_status(&storage, &tx, &thread.id, GoalStatus::Checking, Some(1));
    assert!(matches!(
        rx.try_recv().map(crate::BroadcastEvent::into_event),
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

#[tokio::test]
async fn delayed_killed_finalization_kill() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine = crate::InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let storage = engine.storage();
    let thread = storage.create_thread(None, "wakeup-race", ThreadMode::Act, None, None)?;
    let user = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "new prompt".to_owned(),
        None,
    )?;
    let reply = storage.append_node(
        thread.id.clone(),
        Some(user.id),
        NodeRole::Assistant,
        "done".to_owned(),
        None,
    )?;
    let wake = Arc::new(tokio::sync::Notify::new());
    let services = engine.stream_services(&wake)?;
    let (events_tx, _rx) = broadcast::channel::<crate::BroadcastEvent>(16);
    let cancel_flag = Arc::new(crate::providers::AtomicStopSignal::new());

    let mut old_sup =
        services
            .bg_tasks
            .register_test_supervisor("task_stale", &thread.id, "run-1", false);
    services.bg_tasks.kill_thread_tasks(&thread.id);
    assert!(old_sup.kill_rx.try_recv().is_ok());

    // Simulate delayed supervisor exit completing after the next run has already started.
    old_sup.finalize_with(BackgroundTaskStatus::Killed, None, "late teardown output");
    assert!(services.bg_tasks.drain_wakeups(&thread.id).is_empty());

    let mut step_index = 1;
    let mut reactive_wakeups = 0;
    let (steering, interrupted, waited) = super::resolve_turn_continuation(
        &storage,
        &services,
        &events_tx,
        &cancel_flag,
        &thread.id,
        "run-2",
        reply.id,
        &mut step_index,
        bistre_protocol::MoneyMicros::ZERO,
        &mut reactive_wakeups,
        false,
        false,
        false,
        None,
    )
    .await;

    assert!(matches!(steering, crate::turn_context::Steering::Done));
    assert!(!interrupted);
    assert!(!waited);
    assert_eq!(reactive_wakeups, 0);

    let nodes = storage.list_nodes(&thread.id)?;
    assert_eq!(nodes.len(), 2);
    assert!(!nodes.iter().any(|n| {
        n.provider_meta_json
            .as_deref()
            .is_some_and(|m| m.contains("bg_task_wakeup"))
    }));
    let persisted = storage.get_background_task("task_stale")?;
    assert!(persisted.is_some_and(|r| r.status == BackgroundTaskStatus::Killed));
    Ok(())
}

#[tokio::test]
async fn followup_wakes_waiting_tasks() -> Result<(), Box<dyn std::error::Error>> {
    use bistre_protocol::{RunStatus, SteeringLane, UnattendedPolicy};
    use bistre_storage::{AgentRunUpdate, CreateAgentRunParams};
    use std::time::Duration;

    let dir = tempfile::tempdir()?;
    let engine = crate::InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let storage = engine.storage();
    let thread = storage.create_thread(None, "followup-wake", ThreadMode::Act, None, None)?;
    let user = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "start job".to_owned(),
        None,
    )?;
    let reply = storage.append_node(
        thread.id.clone(),
        Some(user.id),
        NodeRole::Assistant,
        "waiting for job".to_owned(),
        None,
    )?;
    let run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: Some(reply.id.clone()),
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    storage.update_agent_run(
        run.id.clone(),
        AgentRunUpdate {
            status: Some(RunStatus::WaitingForTasks),
            ..AgentRunUpdate::default()
        },
    )?;

    let wake = Arc::new(tokio::sync::Notify::new());
    let (cancel_flag, _done_tx) =
        engine
            .run_registry
            .register(&thread.id, run.id.clone(), Arc::clone(&wake));
    let services = engine.stream_services(&wake)?;
    let _active_task =
        services
            .bg_tasks
            .register_test_supervisor("task_running", &thread.id, &run.id, false);
    let _goal = set_objective(&storage, &thread.id, "await background task")?;
    let (events_tx, mut events_rx) = broadcast::channel::<crate::BroadcastEvent>(16);

    let (st_task, tid_task, rid_task, parent_task) = (
        Arc::clone(&storage),
        thread.id.clone(),
        run.id.clone(),
        reply.id.clone(),
    );
    let (out_tx, out_rx) = tokio::sync::oneshot::channel();
    let wait_handle = crate::task_spawn::spawn_erased(async move {
        let mut step_index = 1;
        let mut reactive_wakeups = 0;
        let res = super::resolve_turn_continuation(
            &st_task,
            &services,
            &events_tx,
            &cancel_flag,
            &tid_task,
            &rid_task,
            parent_task,
            &mut step_index,
            bistre_protocol::MoneyMicros::ZERO,
            &mut reactive_wakeups,
            false,
            false,
            false,
            None,
        )
        .await;
        drop(out_tx.send(res));
    });

    tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            if let Ok(ev) = events_rx.recv().await
                && matches!(
                    ev.into_event(),
                    EngineEvent::GoalUpdated {
                        status: GoalStatus::WaitingTasks,
                        ..
                    }
                )
            {
                break;
            }
        }
    })
    .await?;
    engine
        .enqueue_steering_inner(
            thread.id.clone(),
            "check this followup now".to_owned(),
            SteeringLane::FollowUp,
            Vec::new(),
            Vec::new(),
        )
        .await?;

    let (steering, interrupted, waited) =
        tokio::time::timeout(Duration::from_secs(2), out_rx).await??;
    wait_handle.await?;
    assert!(!interrupted);
    assert!(waited);
    assert!(matches!(
        steering,
        crate::turn_context::Steering::Continue { .. }
    ));

    // BackoffWait and WaitingApproval must remain unaffected by FollowUp messages.
    // Clear any late wake permit deposited if the previous FollowUp wakeup raced with loop exit.
    super::drain_wake_permit(&wake);
    for untouched_status in [RunStatus::BackoffWait, RunStatus::WaitingApproval] {
        storage.update_agent_run(
            run.id.clone(),
            AgentRunUpdate {
                status: Some(RunStatus::Running),
                ..AgentRunUpdate::default()
            },
        )?;
        storage.update_agent_run(
            run.id.clone(),
            AgentRunUpdate {
                status: Some(untouched_status),
                ..AgentRunUpdate::default()
            },
        )?;
        let notified = wake.notified();
        tokio::pin!(notified);
        notified.as_mut().enable();
        engine
            .enqueue_steering_inner(
                thread.id.clone(),
                format!("followup during {}", untouched_status.as_str()),
                SteeringLane::FollowUp,
                Vec::new(),
                Vec::new(),
            )
            .await?;
        assert!(
            tokio::time::timeout(Duration::from_millis(50), notified)
                .await
                .is_err(),
            "FollowUp must not wake {untouched_status:?}"
        );
    }
    Ok(())
}
