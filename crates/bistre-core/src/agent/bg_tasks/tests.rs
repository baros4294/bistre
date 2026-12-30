use std::sync::atomic::AtomicBool;

use bistre_protocol::{BackgroundTaskStatus, DiagnosticKey};

use super::lifecycle::{
    CancelReason, TaskLifecycleEvent, TaskLifecycleMachine, TaskLifecycleState, TransitionEffect,
};
use super::*;
use crate::{
    agent::bg_task_io::{MAX_TAIL_BYTES, OutputAccumulator},
    providers::trigger_cancel,
};
use bistre_protocol::EngineEvent;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn long_sleep_cmd() -> &'static str {
    if cfg!(windows) {
        "ping -n 30 127.0.0.1"
    } else {
        "sleep 30"
    }
}

#[test]
fn lifecycle_replay_covers_normal_completion_and_promotion() -> TestResult {
    let completed = TaskLifecycleMachine::replay(&[
        TaskLifecycleEvent::Start { promoted: false },
        TaskLifecycleEvent::Promote,
        TaskLifecycleEvent::ChildExited { exit_code: Some(0) },
        TaskLifecycleEvent::PipesDrained,
    ])?;
    assert!(completed.is_terminal());
    assert!(completed.is_promoted());
    assert_eq!(
        completed.state(),
        TaskLifecycleState::Terminal {
            status: BackgroundTaskStatus::Completed,
            exit_code: Some(0),
            promoted: true,
        }
    );

    let failed = TaskLifecycleMachine::replay(&[
        TaskLifecycleEvent::Start { promoted: false },
        TaskLifecycleEvent::ChildExited { exit_code: Some(9) },
        TaskLifecycleEvent::PipesDrained,
    ])?;
    assert_eq!(
        failed.state(),
        TaskLifecycleState::Terminal {
            status: BackgroundTaskStatus::Failed,
            exit_code: Some(9),
            promoted: false,
        }
    );
    Ok(())
}

#[test]
fn lifecycle_replay_enforces_cancellation_and_rejects_invalid_transitions() -> TestResult {
    let mut machine = TaskLifecycleMachine::new();
    assert!(machine.apply(TaskLifecycleEvent::Promote).is_err());
    assert!(machine.apply(TaskLifecycleEvent::PipesDrained).is_err());

    assert_eq!(
        machine.apply(TaskLifecycleEvent::Start { promoted: false })?,
        TransitionEffect::Started { promoted: false }
    );
    assert_eq!(
        machine.apply(TaskLifecycleEvent::RequestCancel {
            reason: CancelReason::SyncCancel,
        })?,
        TransitionEffect::CancelRequested
    );
    assert_eq!(
        machine.apply(TaskLifecycleEvent::RequestCancel {
            reason: CancelReason::UserKill,
        })?,
        TransitionEffect::Noop
    );
    assert!(machine.apply(TaskLifecycleEvent::Promote).is_err());
    assert_eq!(
        machine.apply(TaskLifecycleEvent::ChildExited { exit_code: None })?,
        TransitionEffect::Draining
    );
    assert_eq!(
        machine.apply(TaskLifecycleEvent::PipesDrained)?,
        TransitionEffect::Finalized {
            status: BackgroundTaskStatus::Killed,
            exit_code: None,
            promoted: false,
        }
    );
    assert_eq!(
        machine.apply(TaskLifecycleEvent::AbortCleanup)?,
        TransitionEffect::Noop
    );
    Ok(())
}

#[test]
fn lifecycle_rejects_promotion_after_child_exit_and_supports_abort_cleanup() -> TestResult {
    let mut completing = TaskLifecycleMachine::replay(&[
        TaskLifecycleEvent::Start { promoted: false },
        TaskLifecycleEvent::ChildExited { exit_code: Some(0) },
    ])?;
    assert!(completing.apply(TaskLifecycleEvent::Promote).is_err());
    assert_eq!(
        completing.apply(TaskLifecycleEvent::AbortCleanup)?,
        TransitionEffect::Finalized {
            status: BackgroundTaskStatus::Killed,
            exit_code: None,
            promoted: false,
        }
    );
    assert!(completing.is_terminal());
    Ok(())
}

#[test]
fn output_accumulator_bounds_tail_ring_and_full_log() {
    let snap = Arc::new(Mutex::new(BackgroundTaskRecord {
        id: "task_bound".to_owned(),
        thread_id: "t1".to_owned(),
        run_id: None,
        label: "bound".to_owned(),
        command: "yes".to_owned(),
        status: BackgroundTaskStatus::Running,
        is_daemon: false,
        exit_code: None,
        output_tail: String::new(),
        output_overflow_path: None,
        started_at_ms: 0,
        finished_at_ms: None,
    }));
    let promoted = Arc::new(AtomicBool::new(false));
    let mut acc = OutputAccumulator::new();
    let chunk = vec![b'x'; 8 * 1024];
    for _ in 0..4 {
        assert!(acc.ingest(&chunk, &snap, &promoted).is_none());
    }
    assert_eq!(acc.full_log.len(), 32 * 1024);
    assert!(acc.ring.len() <= MAX_TAIL_BYTES);
}

#[tokio::test]
async fn short_shell_command_completes_synchronously_without_backgrounding() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bg.sqlite"))?;
    let thread = storage.create_thread(None, "bg", bistre_protocol::ThreadMode::Act, None, None)?;
    let (tx, _rx) = broadcast::channel(32);
    let mgr = BackgroundTaskManager::new(dir.path().to_path_buf(), Arc::clone(&storage), tx);
    let cancel = Arc::new(AtomicStopSignal::new());
    let out = mgr
        .run_or_background_shell(
            dir.path(),
            &thread.id,
            "run-1",
            "echo hello_sync",
            Some("Echo test"),
            ShellLaunchMode::from_flags(None, None, Some(10_000)),
            &cancel,
        )
        .await?;
    assert!(out.ok);
    assert!(out.output_text.contains("hello_sync"));
    assert!(!mgr.has_active_non_daemon_tasks(&thread.id));
    assert_eq!(mgr.list_tasks(Some(&thread.id), 10)?.len(), 0);
    Ok(())
}

#[tokio::test]
async fn background_shell_task_persists_and_delivers_reactive_wakeup() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bg2.sqlite"))?;
    let thread =
        storage.create_thread(None, "bg2", bistre_protocol::ThreadMode::Act, None, None)?;
    let (tx, _rx) = broadcast::channel(32);
    let mgr = BackgroundTaskManager::new(dir.path().to_path_buf(), Arc::clone(&storage), tx);
    let cancel = Arc::new(AtomicStopSignal::new());
    let notifier = mgr.wakeup_notifier(&thread.id);

    let out = mgr
        .run_or_background_shell(
            dir.path(),
            &thread.id,
            "run-2",
            "echo wake_payload",
            Some("Background echo"),
            ShellLaunchMode::ImmediateBackground { is_daemon: false },
            &cancel,
        )
        .await?;
    assert!(out.ok);
    assert!(out.output_text.contains("Background task started:"));

    let mut wakeups = mgr.drain_wakeups(&thread.id);
    if wakeups.is_empty() {
        tokio::time::timeout(Duration::from_secs(5), notifier.notified()).await?;
        wakeups = mgr.drain_wakeups(&thread.id);
    }
    let [wakeup] = wakeups.as_slice() else {
        return Err(format!("expected 1 wakeup, got {}", wakeups.len()).into());
    };
    assert_eq!(wakeup.status, BackgroundTaskStatus::Completed);
    assert!(wakeup.output_tail.contains("wake_payload"));

    let listed = mgr.list_tasks(Some(&thread.id), 10)?;
    let [item] = listed.as_slice() else {
        return Err(format!("expected 1 listed task, got {}", listed.len()).into());
    };
    assert_eq!(item.status, BackgroundTaskStatus::Completed);
    Ok(())
}

#[tokio::test]
async fn sync_wait_cancellation_kills_child_and_leaves_zero_active_tasks() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bg_cancel.sqlite"))?;
    let thread = storage.create_thread(
        None,
        "bg_cancel",
        bistre_protocol::ThreadMode::Act,
        None,
        None,
    )?;
    let (tx, _rx) = broadcast::channel(16);
    let mgr = BackgroundTaskManager::new(dir.path().to_path_buf(), Arc::clone(&storage), tx);
    let cancel = Arc::new(AtomicStopSignal::new());
    let cancel_clone = Arc::clone(&cancel);
    crate::task_spawn::spawn_erased(async move {
        tokio::time::sleep(Duration::from_millis(80)).await;
        trigger_cancel(&cancel_clone);
    });

    let err = mgr
        .run_or_background_shell(
            dir.path(),
            &thread.id,
            "run-cancel",
            long_sleep_cmd(),
            Some("Cancel sleep"),
            ShellLaunchMode::from_flags(None, None, Some(10_000)),
            &cancel,
        )
        .await;
    let Err(err) = err else {
        return Err("expected RunInterrupted error on sync cancel".into());
    };
    assert_eq!(err.key, DiagnosticKey::RunInterrupted);
    assert!(mgr.wait_supervisors_idle(Duration::from_secs(5)).await);
    assert_eq!(mgr.active_task_count(), 0);
    storage.shutdown()?;
    Ok(())
}

#[tokio::test]
async fn sync_wait_timeout_auto_promotes_and_delivers_wakeup() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bg_promote.sqlite"))?;
    let thread = storage.create_thread(
        None,
        "bg_promote",
        bistre_protocol::ThreadMode::Act,
        None,
        None,
    )?;
    let (tx, _rx) = broadcast::channel(16);
    let mgr = BackgroundTaskManager::new(dir.path().to_path_buf(), Arc::clone(&storage), tx);
    let cancel = Arc::new(AtomicStopSignal::new());
    let notifier = mgr.wakeup_notifier(&thread.id);
    let cmd = if cfg!(windows) {
        "ping -n 2 127.0.0.1 > NUL && echo promoted_ok"
    } else {
        "sleep 0.25 && echo promoted_ok"
    };

    let out = mgr
        .run_or_background_shell(
            dir.path(),
            &thread.id,
            "run-promote",
            cmd,
            Some("Auto promote"),
            ShellLaunchMode::from_flags(None, None, Some(40)),
            &cancel,
        )
        .await?;
    assert!(out.ok);
    assert!(out.output_text.contains("Background task started:"));

    let mut wakeups = mgr.drain_wakeups(&thread.id);
    if wakeups.is_empty() {
        tokio::time::timeout(Duration::from_secs(5), notifier.notified()).await?;
        wakeups = mgr.drain_wakeups(&thread.id);
    }
    let [wakeup] = wakeups.as_slice() else {
        return Err(format!("expected 1 wakeup, got {}", wakeups.len()).into());
    };
    assert_eq!(wakeup.status, BackgroundTaskStatus::Completed);
    assert!(wakeup.output_tail.contains("promoted_ok"));
    assert!(mgr.wait_supervisors_idle(Duration::from_secs(5)).await);
    assert_eq!(mgr.active_task_count(), 0);
    storage.shutdown()?;
    Ok(())
}

#[tokio::test]
async fn kill_all_and_drain_flushes_final_killed_record_before_returning() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bg_drain.sqlite"))?;
    let thread = storage.create_thread(
        None,
        "bg_drain",
        bistre_protocol::ThreadMode::Act,
        None,
        None,
    )?;
    let (tx, _rx) = broadcast::channel(32);
    let mgr = BackgroundTaskManager::new(dir.path().to_path_buf(), Arc::clone(&storage), tx);
    let cancel = Arc::new(AtomicStopSignal::new());
    let out = mgr
        .run_or_background_shell(
            dir.path(),
            &thread.id,
            "run-drain",
            long_sleep_cmd(),
            Some("Long sleep"),
            ShellLaunchMode::ImmediateBackground { is_daemon: false },
            &cancel,
        )
        .await?;
    assert!(out.ok);

    assert!(mgr.terminate_all_tasks(Duration::from_secs(5)).await);

    let listed = storage.list_background_tasks(Some(&thread.id), 10)?;
    let [item] = listed.as_slice() else {
        return Err(format!("expected 1 listed task, got {}", listed.len()).into());
    };
    assert_eq!(item.status, BackgroundTaskStatus::Killed);
    assert!(item.finished_at_ms.is_some());
    storage.shutdown()?;
    Ok(())
}

#[tokio::test]
async fn kill_all_and_drain_returns_false_when_supervisor_times_out() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bg_timeout.sqlite"))?;
    let (tx, _rx) = broadcast::channel(8);
    let mgr = BackgroundTaskManager::new(dir.path().to_path_buf(), Arc::clone(&storage), tx);
    lock_or_recover(&mgr.supervisors, "bg_task_supervisors").spawn(std::future::pending());

    let drained = mgr.terminate_all_tasks(Duration::from_millis(40)).await;
    assert!(!drained);
    storage.shutdown()?;
    Ok(())
}

fn count_prod_sloc(src: &str) -> usize {
    let mut in_block_comment = false;
    let mut count = 0;
    for line in src.lines() {
        let trimmed = line.trim();
        if in_block_comment {
            if let Some(idx) = trimmed.find("*/") {
                in_block_comment = false;
                let rest = trimmed.get(idx + 2..).unwrap_or("").trim();
                if !rest.is_empty() && !rest.starts_with("//") {
                    count += 1;
                }
            }
            continue;
        }
        if trimmed.is_empty() || trimmed.starts_with("//") {
            continue;
        }
        if trimmed.starts_with("/*") {
            if !trimmed.contains("*/") {
                in_block_comment = true;
            }
            continue;
        }
        count += 1;
    }
    count
}

#[test]
fn bg_tasks_prod_submodules_stay_within_450_sloc_budget() -> TestResult {
    const MIN_PROD_SLOC: usize = 30;
    const MAX_PROD_SLOC: usize = 450;

    let manifest = Path::new(env!("CARGO_MANIFEST_DIR"));
    assert!(std::fs::symlink_metadata(manifest.join("src/agent/bg_tasks.rs")).is_err());

    let dir = manifest.join("src/agent/bg_tasks");
    let mut checked = 0usize;
    let mut violations = Vec::new();
    for entry in std::fs::read_dir(&dir)? {
        let entry = entry?;
        let path = entry.path();
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        let is_rs = path
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("rs"));
        if !is_rs || name == "tests.rs" || name.ends_with("_tests.rs") {
            continue;
        }
        let src = std::fs::read_to_string(&path)?;
        let sloc = count_prod_sloc(&src);
        checked += 1;
        if !(MIN_PROD_SLOC..=MAX_PROD_SLOC).contains(&sloc) {
            violations.push(format!(
                "src/agent/bg_tasks/{name}: {sloc} prod SLOC (expected {MIN_PROD_SLOC}..={MAX_PROD_SLOC})"
            ));
        }
    }
    assert!(
        checked >= 4,
        "expected at least 4 production submodules under {}, got {checked}",
        dir.display()
    );
    assert!(
        violations.is_empty(),
        "450-SLOC guard violations: {}",
        violations.join("; ")
    );
    Ok(())
}

#[cfg(feature = "desktop-host")]
#[test]
fn delayed_finalization_after_kill_thread_tasks_persists_killed_without_stale_wakeup() -> TestResult
{
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bg_epoch.sqlite"))?;
    let thread = storage.create_thread(
        None,
        "bg_epoch",
        bistre_protocol::ThreadMode::Act,
        None,
        None,
    )?;
    let (tx, mut rx) = broadcast::channel(32);
    let mgr = BackgroundTaskManager::new(dir.path().to_path_buf(), Arc::clone(&storage), tx);

    let mut old_sup = mgr.register_test_supervisor("task_old", &thread.id, "run-1", false);
    assert!(matches!(
        rx.try_recv().map(crate::BroadcastEvent::into_event),
        Ok(EngineEvent::BackgroundTaskUpdated { ref task })
            if task.id == "task_old" && task.status == BackgroundTaskStatus::Running
    ));

    mgr.kill_thread_tasks(&thread.id);
    assert!(old_sup.kill_rx.try_recv().is_ok());

    // A new task in the next epoch still delivers its wakeup even if the old supervisor finishes later.
    let new_sup = mgr.register_test_supervisor("task_new", &thread.id, "run-2", false);
    assert!(matches!(
        rx.try_recv().map(crate::BroadcastEvent::into_event),
        Ok(EngineEvent::BackgroundTaskUpdated { ref task })
            if task.id == "task_new" && task.status == BackgroundTaskStatus::Running
    ));

    old_sup.finalize_with(BackgroundTaskStatus::Killed, None, "stale output");
    assert!(mgr.drain_wakeups(&thread.id).is_empty());
    assert!(matches!(
        rx.try_recv().map(crate::BroadcastEvent::into_event),
        Ok(EngineEvent::BackgroundTaskUpdated { ref task })
            if task.id == "task_old" && task.status == BackgroundTaskStatus::Killed
    ));
    let persisted = storage.get_background_task("task_old")?;
    assert!(persisted.is_some_and(|r| {
        r.status == BackgroundTaskStatus::Killed && r.finished_at_ms.is_some()
    }));

    new_sup.finalize_with(BackgroundTaskStatus::Completed, Some(0), "fresh output");
    let wakeups = mgr.drain_wakeups(&thread.id);
    let [wakeup] = wakeups.as_slice() else {
        return Err(format!("expected 1 fresh wakeup, got {}", wakeups.len()).into());
    };
    assert_eq!(wakeup.id, "task_new");
    assert_eq!(wakeup.status, BackgroundTaskStatus::Completed);
    storage.shutdown()?;
    Ok(())
}

#[cfg(feature = "desktop-host")]
#[test]
fn delayed_finalization_after_kill_all_suppresses_stale_wakeup_and_single_kill_preserves_it()
-> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bg_epoch_all.sqlite"))?;
    let thread = storage.create_thread(
        None,
        "bg_epoch_all",
        bistre_protocol::ThreadMode::Act,
        None,
        None,
    )?;
    let (tx, _rx) = broadcast::channel(32);
    let mgr = BackgroundTaskManager::new(dir.path().to_path_buf(), Arc::clone(&storage), tx);

    let mut single_sup = mgr.register_test_supervisor("task_single", &thread.id, "run-1", false);
    assert!(mgr.kill_task_for_thread(&thread.id, "task_single")?);
    assert!(single_sup.kill_rx.try_recv().is_ok());
    single_sup.finalize_with(BackgroundTaskStatus::Killed, None, "single kill");
    let single_wakeups = mgr.drain_wakeups(&thread.id);
    assert_eq!(single_wakeups.len(), 1);
    assert!(
        single_wakeups
            .first()
            .is_some_and(|w| w.id == "task_single" && w.status == BackgroundTaskStatus::Killed)
    );

    let mut all_sup = mgr.register_test_supervisor("task_all", &thread.id, "run-1", false);
    mgr.kill_all();
    assert!(all_sup.kill_rx.try_recv().is_ok());
    all_sup.finalize_with(BackgroundTaskStatus::Killed, None, "shutdown kill");
    assert!(mgr.drain_wakeups(&thread.id).is_empty());
    let persisted = storage.get_background_task("task_all")?;
    assert!(persisted.is_some_and(|r| r.status == BackgroundTaskStatus::Killed));
    storage.shutdown()?;
    Ok(())
}

#[cfg(feature = "desktop-host")]
#[test]
fn force_background_launch_offloads_sqlite_writes_on_current_thread() -> TestResult {
    use crate::off_worker::test_util::{
        assert_future_runs_on_blocking_pool, run_with_single_blocking_thread,
    };

    run_with_single_blocking_thread(|| async {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("bg_offload_force.sqlite"))?;
        let thread = storage.create_thread(
            None,
            "bg_offload_force",
            bistre_protocol::ThreadMode::Act,
            None,
            None,
        )?;
        let (tx, mut rx) = broadcast::channel(32);
        let mgr = BackgroundTaskManager::new(dir.path().to_path_buf(), Arc::clone(&storage), tx);
        let cancel = Arc::new(AtomicStopSignal::new());
        let notifier = mgr.wakeup_notifier(&thread.id);

        let out = assert_future_runs_on_blocking_pool(mgr.run_or_background_shell(
            dir.path(),
            &thread.id,
            "run-offload-force",
            "echo offload_force_ok",
            Some("Offload force"),
            ShellLaunchMode::ImmediateBackground { is_daemon: false },
            &cancel,
        ))
        .await??;

        assert!(out.ok);
        assert!(matches!(
            rx.try_recv().map(crate::BroadcastEvent::into_event),
            Ok(EngineEvent::BackgroundTaskUpdated { ref task })
                if task.status == BackgroundTaskStatus::Running
        ));

        let mut wakeups = mgr.drain_wakeups(&thread.id);
        if wakeups.is_empty() {
            tokio::time::timeout(Duration::from_secs(5), notifier.notified()).await?;
            wakeups = mgr.drain_wakeups(&thread.id);
        }
        let [wakeup] = wakeups.as_slice() else {
            return Err(format!("expected 1 wakeup, got {}", wakeups.len()).into());
        };
        assert_eq!(wakeup.status, BackgroundTaskStatus::Completed);
        assert!(wakeup.output_tail.contains("offload_force_ok"));
        assert!(mgr.wait_supervisors_idle(Duration::from_secs(5)).await);
        let persisted = storage.get_background_task(&wakeup.id)?;
        assert!(persisted.is_some_and(|r| r.status == BackgroundTaskStatus::Completed));
        storage.shutdown()?;
        Ok(())
    })
}

#[cfg(feature = "desktop-host")]
#[test]
fn sync_promotion_offloads_sqlite_writes_on_current_thread() -> TestResult {
    use crate::off_worker::test_util::{BlockingPoolGate, run_with_single_blocking_thread};

    run_with_single_blocking_thread(|| async {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("bg_offload_promote.sqlite"))?;
        let thread = storage.create_thread(
            None,
            "bg_offload_promote",
            bistre_protocol::ThreadMode::Act,
            None,
            None,
        )?;
        let (tx, mut rx) = broadcast::channel(32);
        let mgr = BackgroundTaskManager::new(dir.path().to_path_buf(), Arc::clone(&storage), tx);
        let cancel = Arc::new(AtomicStopSignal::new());
        let notifier = mgr.wakeup_notifier(&thread.id);
        let cmd = if cfg!(windows) {
            "ping -n 2 127.0.0.1 > NUL && echo offload_promote_ok"
        } else {
            "sleep 0.2 && echo offload_promote_ok"
        };

        let gate = BlockingPoolGate::acquire()?;
        let mut fut = Box::pin(mgr.run_or_background_shell(
            dir.path(),
            &thread.id,
            "run-offload-promote",
            cmd,
            Some("Offload promote"),
            ShellLaunchMode::from_flags(None, None, Some(40)),
            &cancel,
        ));
        assert!(
            tokio::time::timeout(Duration::from_millis(120), &mut fut)
                .await
                .is_err(),
            "sync promotion must block on the occupied blocking pool instead of writing inline"
        );
        assert!(
            rx.try_recv().is_err(),
            "promotion event must wait for offloaded SQLite persistence"
        );
        gate.release().await?;
        let out = fut.await?;

        assert!(out.ok);
        assert!(out.output_text.contains("Background task started:"));
        assert!(matches!(
            rx.try_recv().map(crate::BroadcastEvent::into_event),
            Ok(EngineEvent::BackgroundTaskUpdated { ref task })
                if task.status == BackgroundTaskStatus::Running
        ));

        let mut wakeups = mgr.drain_wakeups(&thread.id);
        if wakeups.is_empty() {
            tokio::time::timeout(Duration::from_secs(5), notifier.notified()).await?;
            wakeups = mgr.drain_wakeups(&thread.id);
        }
        let [wakeup] = wakeups.as_slice() else {
            return Err(format!("expected 1 wakeup, got {}", wakeups.len()).into());
        };
        assert_eq!(wakeup.status, BackgroundTaskStatus::Completed);
        assert!(wakeup.output_tail.contains("offload_promote_ok"));
        assert!(mgr.wait_supervisors_idle(Duration::from_secs(5)).await);
        let persisted = storage.get_background_task(&wakeup.id)?;
        assert!(persisted.is_some_and(|r| r.status == BackgroundTaskStatus::Completed));
        storage.shutdown()?;
        Ok(())
    })
}

#[cfg(feature = "desktop-host")]
#[test]
fn supervisor_progress_and_finalization_offload_on_current_thread() -> TestResult {
    use crate::off_worker::test_util::{
        assert_future_runs_on_blocking_pool, run_with_single_blocking_thread,
    };

    run_with_single_blocking_thread(|| async {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("bg_offload_sup.sqlite"))?;
        let thread = storage.create_thread(
            None,
            "bg_offload_sup",
            bistre_protocol::ThreadMode::Act,
            None,
            None,
        )?;
        let (tx, mut rx) = broadcast::channel(32);
        let mgr = BackgroundTaskManager::new(dir.path().to_path_buf(), Arc::clone(&storage), tx);
        let notifier = mgr.wakeup_notifier(&thread.id);
        let sup = mgr.register_test_supervisor("task_sup_offload", &thread.id, "run-sup", false);
        assert!(matches!(
            rx.try_recv().map(crate::BroadcastEvent::into_event),
            Ok(EngineEvent::BackgroundTaskUpdated { ref task })
                if task.id == "task_sup_offload" && task.status == BackgroundTaskStatus::Running
        ));

        let mut acc = OutputAccumulator::new();
        acc.expire_throttle();
        let updated = acc
            .ingest(b"progress_line\n", &sup.ctx.snapshot, &sup.ctx.promoted)
            .ok_or("expected throttled progress snapshot")?;

        assert_future_runs_on_blocking_pool(supervisor::persist_and_emit_async(
            &storage,
            &mgr.events_tx,
            "bg_task_progress",
            updated,
        ))
        .await?;
        assert!(matches!(
            rx.try_recv().map(crate::BroadcastEvent::into_event),
            Ok(EngineEvent::BackgroundTaskUpdated { ref task })
                if task.id == "task_sup_offload" && task.output_tail.contains("progress_line")
        ));

        assert_future_runs_on_blocking_pool(sup.finalize_with_async(
            BackgroundTaskStatus::Completed,
            Some(0),
            "final_line",
        ))
        .await?;
        assert!(matches!(
            rx.try_recv().map(crate::BroadcastEvent::into_event),
            Ok(EngineEvent::BackgroundTaskUpdated { ref task })
                if task.id == "task_sup_offload" && task.status == BackgroundTaskStatus::Completed
        ));
        tokio::time::timeout(Duration::from_secs(1), notifier.notified()).await?;
        let wakeups = mgr.drain_wakeups(&thread.id);
        assert_eq!(wakeups.len(), 1);
        let persisted = storage.get_background_task("task_sup_offload")?;
        assert!(persisted.is_some_and(|r| {
            r.status == BackgroundTaskStatus::Completed && r.output_tail == "final_line"
        }));
        storage.shutdown()?;
        Ok(())
    })
}

#[cfg(feature = "desktop-host")]
#[tokio::test]
async fn live_task_count_tracks_non_terminal_tasks_and_pending_wakeups() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = Arc::new(StorageHandle::open(dir.path().join("live_count.sqlite"))?);
    let thread = storage.create_thread(
        None,
        "LiveCount",
        bistre_protocol::ThreadMode::Act,
        None,
        None,
    )?;
    let (events_tx, _events_rx) = broadcast::channel(16);
    let mgr = BackgroundTaskManager::new(dir.path().to_path_buf(), Arc::clone(&storage), events_tx);
    assert_eq!(mgr.live_task_count(), 0);

    let sup = mgr.register_test_supervisor("task_live_1", &thread.id, "run_1", false);
    assert_eq!(mgr.live_task_count(), 1);

    sup.finalize_with_async(BackgroundTaskStatus::Completed, Some(0), "done")
        .await;
    // Task left `tasks`, but its reactive wakeup is still queued for delivery.
    assert_eq!(mgr.active_task_count(), 0);
    assert_eq!(mgr.live_task_count(), 1);

    let drained = mgr.drain_wakeups(&thread.id);
    assert_eq!(drained.len(), 1);
    assert_eq!(mgr.live_task_count(), 0);
    storage.shutdown()?;
    Ok(())
}

#[cfg(feature = "desktop-host")]
#[tokio::test]
async fn dropping_run_or_background_shell_during_initial_persist_cleans_up_task_and_child()
-> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = Arc::new(StorageHandle::open(dir.path().join("launch_drop.sqlite"))?);
    let thread = storage.create_thread(
        None,
        "LaunchDrop",
        bistre_protocol::ThreadMode::Act,
        None,
        None,
    )?;
    let (events_tx, _events_rx) = broadcast::channel(16);
    let mgr = Arc::new(BackgroundTaskManager::new(
        dir.path().to_path_buf(),
        Arc::clone(&storage),
        events_tx,
    ));
    let cancel = Arc::new(AtomicStopSignal::new());

    // Block SQLite writes so `persist_initial_and_emit_async` parks after `register_live_task`.
    let (entered_tx, entered_rx) = std::sync::mpsc::channel();
    let (release_tx, release_rx) = std::sync::mpsc::channel();
    let st_barrier = Arc::clone(&storage);
    let barrier_thread = std::thread::spawn(move || {
        st_barrier.hold_write_barrier_for_test(
            move || {
                if entered_tx.send(()).is_err() {
                    tracing::debug!("launch drop barrier entered receiver dropped");
                }
            },
            move || {
                if release_rx.recv().is_err() {
                    tracing::debug!("launch drop barrier release sender dropped");
                }
            },
        )
    });
    entered_rx.recv()?;

    let mgr_task = Arc::clone(&mgr);
    let root = dir.path().to_path_buf();
    let tid = thread.id.clone();
    let cancel_task = Arc::clone(&cancel);
    let launch_handle = crate::task_spawn::spawn_erased(async move {
        let res = mgr_task
            .run_or_background_shell(
                &root,
                &tid,
                "run-drop-1",
                long_sleep_cmd(),
                Some("Drop during persist"),
                ShellLaunchMode::ImmediateBackground { is_daemon: false },
                &cancel_task,
            )
            .await;
        assert!(res.is_ok(), "unexpected launch error before abort: {res:?}");
    });

    // Wait until `register_live_task` has inserted the Running entry and parked on SQLite persist.
    for _ in 0..200 {
        if mgr.active_task_count() == 1 {
            break;
        }
        tokio::task::yield_now().await;
    }
    assert_eq!(mgr.active_task_count(), 1);

    // Abort (drop) the in-flight launch future before `persist_initial_and_emit_async` completes.
    launch_handle.abort();
    assert!(launch_handle.await.is_err());

    // Immediately after drop, zero Running entries remain in `manager.state.tasks`.
    assert_eq!(mgr.active_task_count(), 0);
    assert!(!mgr.has_active_non_daemon_tasks(&thread.id));

    // Release the SQLite write barrier and confirm no stuck Running row was committed.
    release_tx.send(())?;
    barrier_thread
        .join()
        .map_err(|_| "barrier thread panicked")??;
    let persisted = storage.list_background_tasks(Some(&thread.id), 10)?;
    assert!(
        persisted
            .iter()
            .all(|task| task.status != BackgroundTaskStatus::Running),
        "no background task row may remain Running after launch abort: {persisted:?}"
    );
    storage.shutdown()?;
    Ok(())
}

#[tokio::test]
async fn send_input_rejects_oversized_payload_and_read_output_enforces_tail_bound() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = Arc::new(StorageHandle::open(dir.path().join("bg-bounds.db"))?);
    let (events_tx, _) = broadcast::channel(16);
    let mgr = BackgroundTaskManager::new(dir.path().to_path_buf(), Arc::clone(&storage), events_tx);
    let thread =
        storage.create_thread(None, "Bounds", bistre_protocol::ThreadMode::Act, None, None)?;

    let oversized = "x".repeat(MAX_STDIN_BYTES + 1);
    let err = mgr
        .send_input_for_thread(&thread.id, "any-task", &oversized)
        .await;
    assert_eq!(
        err.as_ref().err().map(|e| e.detail_code.as_deref()),
        Some(Some("task_stdin_too_large"))
    );

    let huge_tail = "y".repeat(MAX_TASK_OUTPUT_TAIL_BYTES + 1024);
    assert!(storage.upsert_background_task(BackgroundTaskRecord {
        id: "task_huge_tail".to_owned(),
        thread_id: thread.id.clone(),
        run_id: Some("run_huge".to_owned()),
        label: "Huge tail".to_owned(),
        command: "echo".to_owned(),
        status: BackgroundTaskStatus::Completed,
        exit_code: Some(0),
        started_at_ms: 1_000,
        finished_at_ms: Some(2_000),
        output_tail: huge_tail,
        output_overflow_path: Some("/outside/not-allowed.log".to_owned()),
        is_daemon: false,
    })?);

    let loaded = mgr
        .read_task_output_for_thread(&thread.id, "task_huge_tail")?
        .ok_or("task missing")?;
    assert!(loaded.output_tail.len() <= MAX_TASK_OUTPUT_TAIL_BYTES);
    let listed = mgr.list_tasks(Some(&thread.id), 10)?;
    assert_eq!(listed.len(), 1);
    assert!(
        listed
            .first()
            .is_some_and(|r| r.output_tail.len() <= MAX_TASK_OUTPUT_TAIL_BYTES)
    );
    storage.shutdown()?;
    Ok(())
}

#[cfg(feature = "desktop-host")]
#[test]
fn shell_launch_mode_normalizes_background_daemon_and_wait_flags() -> TestResult {
    use std::num::NonZeroU64;

    use crate::agent::shell_launch::ShellToolArgs;

    assert_eq!(
        ShellLaunchMode::from_flags(None, None, Some(0)),
        ShellLaunchMode::ImmediateBackground { is_daemon: false }
    );
    assert_eq!(
        ShellLaunchMode::from_flags(None, Some(true), None),
        ShellLaunchMode::ImmediateBackground { is_daemon: true }
    );
    assert_eq!(
        ShellLaunchMode::from_flags(Some(true), None, Some(5_000)),
        ShellLaunchMode::ImmediateBackground { is_daemon: false }
    );
    assert_eq!(
        ShellLaunchMode::from_flags(Some(true), Some(true), None),
        ShellLaunchMode::ImmediateBackground { is_daemon: true }
    );
    assert_eq!(
        ShellLaunchMode::from_flags(None, None, Some(250)),
        ShellLaunchMode::SyncThenPromote {
            wait_ms: NonZeroU64::new(250).ok_or("non-zero literal")?,
        }
    );
    assert_eq!(
        ShellLaunchMode::from_flags(Some(false), Some(false), None),
        ShellLaunchMode::SyncThenPromote {
            wait_ms: NonZeroU64::new(DEFAULT_SHELL_WAIT_MS).ok_or("non-zero default")?,
        }
    );

    let zero_wait = ShellToolArgs::parse_json(r#"{"command":"echo hi","wait_ms":0}"#)?;
    assert_eq!(
        zero_wait.launch_mode(),
        ShellLaunchMode::ImmediateBackground { is_daemon: false }
    );
    let daemon_only = ShellToolArgs::parse_json(r#"{"command":"echo hi","is_daemon":true}"#)?;
    assert_eq!(
        daemon_only.launch_mode(),
        ShellLaunchMode::ImmediateBackground { is_daemon: true }
    );
    let positive_wait = ShellToolArgs::parse_json(r#"{"command":"echo hi","wait_ms":150}"#)?;
    assert_eq!(
        positive_wait.launch_mode(),
        ShellLaunchMode::SyncThenPromote {
            wait_ms: NonZeroU64::new(150).ok_or("non-zero literal")?,
        }
    );
    Ok(())
}

#[cfg(feature = "desktop-host")]
#[tokio::test]
async fn zero_wait_ms_launches_immediate_background_persists_and_delivers_wakeup() -> TestResult {
    use crate::agent::shell_launch::ShellToolArgs;

    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bg_zero_wait.sqlite"))?;
    let thread = storage.create_thread(
        None,
        "bg_zero_wait",
        bistre_protocol::ThreadMode::Act,
        None,
        None,
    )?;
    let (tx, mut rx) = broadcast::channel(32);
    let mgr = BackgroundTaskManager::new(dir.path().to_path_buf(), Arc::clone(&storage), tx);
    let cancel = Arc::new(AtomicStopSignal::new());
    let notifier = mgr.wakeup_notifier(&thread.id);

    let args = ShellToolArgs::parse_json(r#"{"command":"echo zero_wait_ok","wait_ms":0}"#)?;
    let out = mgr
        .run_or_background_shell(
            dir.path(),
            &thread.id,
            "run-zero-wait",
            &args.command,
            Some("Zero wait"),
            args.launch_mode(),
            &cancel,
        )
        .await?;
    assert!(out.ok);
    assert!(out.output_text.contains("Background task started:"));
    assert!(matches!(
        rx.try_recv()
            .as_ref()
            .map(crate::engine::events::BroadcastEvent::event),
        Ok(EngineEvent::BackgroundTaskUpdated { task })
            if task.status == BackgroundTaskStatus::Running
    ));

    let mut wakeups = mgr.drain_wakeups(&thread.id);
    if wakeups.is_empty() {
        tokio::time::timeout(Duration::from_secs(5), notifier.notified()).await?;
        wakeups = mgr.drain_wakeups(&thread.id);
    }
    let [wakeup] = wakeups.as_slice() else {
        return Err(format!("expected 1 wakeup, got {}", wakeups.len()).into());
    };
    assert_eq!(wakeup.status, BackgroundTaskStatus::Completed);
    assert!(wakeup.output_tail.contains("zero_wait_ok"));
    assert!(mgr.wait_supervisors_idle(Duration::from_secs(5)).await);

    let stored = storage
        .get_background_task(&wakeup.id)?
        .ok_or("missing persisted zero-wait task")?;
    assert_eq!(stored.status, BackgroundTaskStatus::Completed);
    assert!(stored.finished_at_ms.is_some());
    storage.shutdown()?;
    Ok(())
}

#[cfg(feature = "desktop-host")]
#[tokio::test]
async fn daemon_without_background_returns_immediately_persists_and_omits_wakeup() -> TestResult {
    use std::time::Instant;

    use crate::agent::shell_launch::ShellToolArgs;

    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bg_daemon_only.sqlite"))?;
    let thread = storage.create_thread(
        None,
        "bg_daemon_only",
        bistre_protocol::ThreadMode::Act,
        None,
        None,
    )?;
    let (tx, _rx) = broadcast::channel(32);
    let mgr = BackgroundTaskManager::new(dir.path().to_path_buf(), Arc::clone(&storage), tx);
    let cancel = Arc::new(AtomicStopSignal::new());

    let args = ShellToolArgs::parse_json(r#"{"command":"echo daemon_done","is_daemon":true}"#)?;
    let started = Instant::now();
    let out = mgr
        .run_or_background_shell(
            dir.path(),
            &thread.id,
            "run-daemon-only",
            &args.command,
            Some("Daemon only"),
            args.launch_mode(),
            &cancel,
        )
        .await?;
    assert!(started.elapsed() < Duration::from_secs(5));
    assert!(out.ok);
    assert!(out.output_text.contains("Background task started:"));
    assert!(mgr.wait_supervisors_idle(Duration::from_secs(5)).await);

    assert!(mgr.drain_wakeups(&thread.id).is_empty());
    let listed = mgr.list_tasks(Some(&thread.id), 10)?;
    let [item] = listed.as_slice() else {
        return Err(format!("expected 1 daemon task, got {}", listed.len()).into());
    };
    assert!(item.is_daemon);
    assert_eq!(item.status, BackgroundTaskStatus::Completed);
    assert!(item.finished_at_ms.is_some());
    storage.shutdown()?;
    Ok(())
}

#[cfg(feature = "desktop-host")]
#[test]
fn promotion_race_with_child_exit_keeps_terminal_status_and_event_order() -> TestResult {
    use crate::off_worker::test_util::{BlockingPoolGate, run_with_single_blocking_thread};

    run_with_single_blocking_thread(|| async {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("bg_promote_race.sqlite"))?;
        let thread = storage.create_thread(
            None,
            "bg_promote_race",
            bistre_protocol::ThreadMode::Act,
            None,
            None,
        )?;
        let (tx, mut rx) = broadcast::channel(64);
        let mgr = BackgroundTaskManager::new(dir.path().to_path_buf(), Arc::clone(&storage), tx);
        let cancel = Arc::new(AtomicStopSignal::new());
        let cmd = if cfg!(windows) {
            "ping -n 2 127.0.0.1 > NUL && echo race_done"
        } else {
            "sleep 0.08 && echo race_done"
        };

        let gate = BlockingPoolGate::acquire()?;
        let mut fut = Box::pin(mgr.run_or_background_shell(
            dir.path(),
            &thread.id,
            "run-promote-race",
            cmd,
            Some("Promote race"),
            ShellLaunchMode::from_flags(None, None, Some(20)),
            &cancel,
        ));
        // Hold the blocking pool long enough for the child process to exit while promotion awaits SQLite.
        assert!(
            tokio::time::timeout(Duration::from_millis(200), &mut fut)
                .await
                .is_err()
        );
        gate.release().await?;

        let out = fut.await?;
        assert!(out.ok);
        assert!(out.output_text.contains("Background task started:"));
        assert!(mgr.wait_supervisors_idle(Duration::from_secs(5)).await);

        let mut seen_terminal = false;
        let mut statuses = Vec::new();
        while let Ok(ev) = rx.try_recv() {
            if let EngineEvent::BackgroundTaskUpdated { task } = ev.event() {
                assert!(
                    !(seen_terminal && task.status == BackgroundTaskStatus::Running),
                    "Running event emitted after terminal event: {statuses:?}"
                );
                if task.status != BackgroundTaskStatus::Running {
                    seen_terminal = true;
                }
                statuses.push(task.status);
            }
        }
        assert!(seen_terminal);
        assert_eq!(
            statuses.last().copied(),
            Some(BackgroundTaskStatus::Completed)
        );

        let listed = mgr.list_tasks(Some(&thread.id), 10)?;
        let [item] = listed.as_slice() else {
            return Err(format!("expected 1 listed task, got {}", listed.len()).into());
        };
        assert_eq!(item.status, BackgroundTaskStatus::Completed);
        let read = mgr
            .read_task_output(&item.id)?
            .ok_or("missing read_task_output record")?;
        assert_eq!(read.status, BackgroundTaskStatus::Completed);
        let stored = storage
            .get_background_task(&item.id)?
            .ok_or("missing sqlite task record")?;
        assert_eq!(stored.status, BackgroundTaskStatus::Completed);
        storage.shutdown()?;
        Ok(())
    })
}

#[cfg(feature = "desktop-host")]
#[tokio::test]
async fn persist_and_emit_async_suppresses_event_when_monotonic_upsert_rejects_regression()
-> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bg_suppress_event.sqlite"))?;
    let thread = storage.create_thread(
        None,
        "bg_suppress_event",
        bistre_protocol::ThreadMode::Act,
        None,
        None,
    )?;
    let (tx, mut rx) = broadcast::channel(16);

    let terminal = BackgroundTaskRecord {
        id: "task_terminal_1".to_owned(),
        thread_id: thread.id.clone(),
        run_id: Some("run_1".to_owned()),
        label: "Terminal".to_owned(),
        command: "echo done".to_owned(),
        status: BackgroundTaskStatus::Completed,
        is_daemon: false,
        exit_code: Some(0),
        output_tail: "done".to_owned(),
        output_overflow_path: None,
        started_at_ms: 1_000,
        finished_at_ms: Some(2_000),
    };
    assert!(storage.upsert_background_task(terminal.clone())?);

    let mut stale_running = terminal;
    stale_running.status = BackgroundTaskStatus::Running;
    stale_running.finished_at_ms = None;
    supervisor::persist_and_emit_async(&storage, &tx, "bg_task_promote", stale_running).await;

    assert!(rx.try_recv().is_err());
    let stored = storage
        .get_background_task("task_terminal_1")?
        .ok_or("missing terminal row")?;
    assert_eq!(stored.status, BackgroundTaskStatus::Completed);
    storage.shutdown()?;
    Ok(())
}
