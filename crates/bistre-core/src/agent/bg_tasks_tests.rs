use super::*;

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[tokio::test]
async fn short_shell_command_completes_synchronously_without_backgrounding() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bg.sqlite"))?;
    let thread = storage.create_thread(None, "bg", bistre_protocol::ThreadMode::Act, None, None)?;
    let (tx, _rx) = broadcast::channel(32);
    let mgr = BackgroundTaskManager::new(dir.path().to_path_buf(), Arc::clone(&storage), tx);
    let cancel = Arc::new(AtomicBool::new(false));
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
    let cancel = Arc::new(AtomicBool::new(false));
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
