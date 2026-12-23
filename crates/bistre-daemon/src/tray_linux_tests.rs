use super::*;
use ksni::Tray as _;

#[tokio::test]
async fn watcher_callbacks_update_tray_active_and_keep_retrying()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), Some(bistre_core::VaultKey::generate()?))?;
    let (shutdown_tx, _shutdown_rx) = watch::channel(false);
    let (tray_tx, mut tray_rx) = watch::channel(false);
    let runtime = Arc::new(TrayRuntime {
        tray_id: "bistre-test".to_owned(),
        engine,
        apps: Arc::new(AttachedApps::default()),
        shutdown: Arc::new(shutdown_tx),
        tray_active: Arc::new(tray_tx),
    });
    let watcher_state = Arc::new(AtomicU8::new(WATCHER_UNREGISTERED));
    let tray = BistreTray {
        runtime: Arc::clone(&runtime),
        labels: TrayLabels::default(),
        watcher_state: Arc::clone(&watcher_state),
    };

    // If ksni reports watcher offline during spawn, initial registration must stay false.
    assert!(tray.watcher_offline(ksni::OfflineReason::No));
    mark_initial_online_if_not_offline(&watcher_state, &runtime.tray_active);
    assert!(!*tray_rx.borrow());

    // When a panel later appears, watcher_online flips tray_active to true and notifies.
    tray.watcher_online();
    tray_rx.changed().await?;
    assert!(*tray_rx.borrow());

    // When the panel goes away, watcher_offline flips tray_active to false and returns true.
    assert!(tray.watcher_offline(ksni::OfflineReason::No));
    tray_rx.changed().await?;
    assert!(!*tray_rx.borrow());
    Ok(())
}

#[tokio::test]
async fn pre_cancelled_watch_exits_tray_task_immediately() -> Result<(), Box<dyn std::error::Error>>
{
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), Some(bistre_core::VaultKey::generate()?))?;
    let (shutdown_tx, _shutdown_rx) = watch::channel(false);
    let (stop_tx, stop_rx) = watch::channel(true);
    let (tray_tx, tray_rx) = watch::channel(false);
    let task = spawn_linux_tray_task(
        "bistre-test".to_owned(),
        engine,
        Arc::new(AttachedApps::default()),
        Arc::new(shutdown_tx),
        stop_rx,
        Arc::new(tray_tx),
    );
    tokio::time::timeout(Duration::from_millis(200), task).await??;
    assert!(!*tray_rx.borrow());
    drop(stop_tx);
    Ok(())
}
