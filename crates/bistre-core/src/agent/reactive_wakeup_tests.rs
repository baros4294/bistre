use std::sync::Arc;
use std::time::Duration;

use bistre_protocol::{BackgroundTaskStatus, EngineEvent, GoalStatus, NodeRole, ThreadMode};
use bistre_storage::StorageHandle;
use tokio::sync::broadcast;

use crate::bg_tasks::{BackgroundTaskManager, ShellLaunchMode};
use crate::goal::{check_due_with_policy, load as load_goal, set_objective, update_live_status};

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
    let (tx, _rx) = broadcast::channel::<crate::BroadcastEvent>(32);
    let mgr = BackgroundTaskManager::new(dir.path().to_path_buf(), Arc::clone(&storage), tx);
    let cancel = Arc::new(crate::providers::AtomicStopSignal::new());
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
            ShellLaunchMode::ImmediateBackground { is_daemon: true },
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
async fn delayed_killed_finalization_after_kill_thread_tasks_does_not_inject_wakeup_turn()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine =
        crate::InProcessEngine::open_for_test(dir.path(), crate::http_clients::provider_client()?)?;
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
