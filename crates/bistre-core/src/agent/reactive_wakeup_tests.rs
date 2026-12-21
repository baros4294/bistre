use std::sync::Arc;
use std::sync::atomic::AtomicBool;
use std::time::Duration;

use bistre_protocol::{BackgroundTaskStatus, EngineEvent, GoalStatus, NodeRole, ThreadMode};
use bistre_storage::StorageHandle;
use tokio::sync::broadcast;

use crate::bg_tasks::BackgroundTaskManager;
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
