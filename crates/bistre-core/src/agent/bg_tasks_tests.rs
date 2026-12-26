use super::*;

type TestResult = Result<(), Box<dyn std::error::Error>>;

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
            10_000,
            false,
            false,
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
            0,
            true,
            false,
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
    let cmd = if cfg!(windows) {
        "ping -n 30 127.0.0.1"
    } else {
        "sleep 30"
    };
    let out = mgr
        .run_or_background_shell(
            dir.path(),
            &thread.id,
            "run-drain",
            cmd,
            Some("Long sleep"),
            0,
            true,
            false,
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
        rx.try_recv(),
        Ok(EngineEvent::BackgroundTaskUpdated { ref task })
            if task.id == "task_old" && task.status == BackgroundTaskStatus::Running
    ));

    mgr.kill_thread_tasks(&thread.id);
    assert!(old_sup.kill_rx.try_recv().is_ok());

    // A new task in the next epoch still delivers its wakeup even if the old supervisor finishes later.
    let new_sup = mgr.register_test_supervisor("task_new", &thread.id, "run-2", false);
    assert!(matches!(
        rx.try_recv(),
        Ok(EngineEvent::BackgroundTaskUpdated { ref task })
            if task.id == "task_new" && task.status == BackgroundTaskStatus::Running
    ));

    old_sup.finalize_with(BackgroundTaskStatus::Killed, None, "stale output");
    assert!(mgr.drain_wakeups(&thread.id).is_empty());
    assert!(matches!(
        rx.try_recv(),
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
