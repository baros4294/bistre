use super::*;
use bistre_protocol::storage_dto::CreateAgentRunParams;
use bistre_protocol::{
    BackgroundTaskRecord, BackgroundTaskStatus, CronJobRecord, CronJobStatus, RunStatus,
    SystemPowerEvent, ThreadMode, UnattendedPolicy,
};

#[test]
fn scheduler_clamps_cron_poll_bounds() {
    let t0 = tokio::time::Instant::now();
    let mut scheduler = HousekeepingScheduler::new(t0);
    assert_eq!(scheduler.next_deadline(), t0);
    assert_eq!(
        scheduler.due_actions(t0),
        DueActions {
            poll_cron: true,
            reclaim_memory: true,
            check_idle_shutdown: false,
        }
    );

    // Past-due cron job is clamped to MIN_SCHEDULE_SLEEP (1s) so the loop never spins.
    scheduler.record_cron_poll(t0, 10_000, Some(9_000));
    assert_eq!(scheduler.cron_poll_at, t0 + MIN_SCHEDULE_SLEEP);

    // Far-future cron job is clamped to MAX_SCHEDULE_SLEEP (5m).
    scheduler.record_cron_poll(t0, 10_000, Some(10_000 + 3_600_000));
    assert_eq!(scheduler.cron_poll_at, t0 + MAX_SCHEDULE_SLEEP);

    // Missing next_due_ms defaults to MAX_SCHEDULE_SLEEP (5m).
    scheduler.record_cron_poll(t0, 10_000, None);
    assert_eq!(scheduler.cron_poll_at, t0 + MAX_SCHEDULE_SLEEP);
    scheduler.record_reclaim(0);
    assert_eq!(scheduler.next_deadline(), t0 + MAX_SCHEDULE_SLEEP);
}

#[test]
fn scheduler_reclaim_settles_without_zero_second_reclaim() {
    let t0 = tokio::time::Instant::now();
    let mut scheduler = HousekeepingScheduler::new(t0);
    scheduler.record_cron_poll(t0, 1_000, None);
    scheduler.record_reclaim(100);
    assert_eq!(scheduler.reclaim_at, None);

    // Lifecycle wake arms reclaim_at for 3s and does not trigger reclaim at 0s.
    let t1 = t0 + Duration::from_secs(1);
    scheduler.on_lifecycle(t1);
    assert_eq!(scheduler.reclaim_at, Some(t1 + POST_ACTIVITY_RECLAIM_DELAY));
    assert!(!scheduler.is_reclaim_due(t1));
    assert!(!scheduler.is_reclaim_due(t1 + Duration::from_secs(2)));

    // Trailing lifecycle event coalesces by pushing reclaim_at forward.
    let t2 = t1 + Duration::from_secs(1);
    scheduler.on_lifecycle(t2);
    assert_eq!(scheduler.reclaim_at, Some(t2 + POST_ACTIVITY_RECLAIM_DELAY));
    assert!(!scheduler.is_reclaim_due(t1 + POST_ACTIVITY_RECLAIM_DELAY));

    // Reclaim becomes due once the 3s settling window elapses and clears cleanly.
    let settle_at = t2 + POST_ACTIVITY_RECLAIM_DELAY;
    assert!(scheduler.is_reclaim_due(settle_at));
    scheduler.record_reclaim(200);
    assert_eq!(scheduler.reclaim_at, None);
    assert!(!scheduler.is_reclaim_due(settle_at));

    // New app activity arms reclaim_at for 3s without triggering at 0s.
    let t3 = settle_at + Duration::from_secs(1);
    scheduler.observe_activity(t3, 300);
    assert_eq!(scheduler.reclaim_at, Some(t3 + POST_ACTIVITY_RECLAIM_DELAY));
    assert!(!scheduler.is_reclaim_due(t3));
    assert!(scheduler.is_reclaim_due(t3 + POST_ACTIVITY_RECLAIM_DELAY));
}

#[test]
fn scheduler_preserves_idle_grace_across_reclaim_and_cancels_on_reconnect() {
    let t0 = tokio::time::Instant::now();
    let mut scheduler = HousekeepingScheduler::new(t0);
    scheduler.record_cron_poll(t0, 1_000, None);
    scheduler.record_reclaim(0);

    // App detaches at t1: lifecycle arms 3s reclaim, idle arms 10s shutdown.
    let t1 = t0 + Duration::from_secs(1);
    scheduler.on_lifecycle(t1);
    scheduler.sync_idle(t1, true);
    assert_eq!(scheduler.reclaim_at, Some(t1 + POST_ACTIVITY_RECLAIM_DELAY));
    assert_eq!(scheduler.idle_shutdown_at, Some(t1 + IDLE_EXIT_GRACE));
    assert_eq!(scheduler.next_deadline(), t1 + POST_ACTIVITY_RECLAIM_DELAY);

    // At 3s, only reclaim is due; idle shutdown is NOT due and stays anchored at t1 + 10s.
    let at_reclaim = t1 + POST_ACTIVITY_RECLAIM_DELAY;
    assert_eq!(
        scheduler.due_actions(at_reclaim),
        DueActions {
            poll_cron: false,
            reclaim_memory: true,
            check_idle_shutdown: false,
        }
    );
    scheduler.record_reclaim(0);
    scheduler.sync_idle(at_reclaim, true);
    assert_eq!(scheduler.reclaim_at, None);
    assert_eq!(scheduler.idle_shutdown_at, Some(t1 + IDLE_EXIT_GRACE));
    assert_eq!(scheduler.next_deadline(), t1 + IDLE_EXIT_GRACE);

    // Reconnecting at 6s cancels idle shutdown immediately.
    let at_reconnect = t1 + Duration::from_secs(6);
    scheduler.on_lifecycle(at_reconnect);
    scheduler.sync_idle(at_reconnect, false);
    assert_eq!(scheduler.idle_shutdown_at, None);
    assert!(!scheduler.is_idle_shutdown_due(t1 + IDLE_EXIT_GRACE));

    // Detaching again starts a fresh 10s grace window.
    let t2 = t1 + Duration::from_secs(8);
    scheduler.sync_idle(t2, true);
    assert_eq!(scheduler.idle_shutdown_at, Some(t2 + IDLE_EXIT_GRACE));
    assert!(!scheduler.is_idle_shutdown_due(t2 + Duration::from_secs(9)));
    assert!(scheduler.is_idle_shutdown_due(t2 + IDLE_EXIT_GRACE));
}

#[test]
fn scheduler_dispatches_due_cron_before_idle_shutdown() {
    let t0 = tokio::time::Instant::now();
    let mut scheduler = HousekeepingScheduler::new(t0);
    // Schedule next cron job 4s from t0 (inside the 10s idle grace window).
    scheduler.record_cron_poll(t0, 1_000, Some(5_000));
    scheduler.record_reclaim(0);
    scheduler.sync_idle(t0, true);
    assert_eq!(scheduler.cron_poll_at, t0 + Duration::from_secs(4));
    assert_eq!(scheduler.idle_shutdown_at, Some(t0 + IDLE_EXIT_GRACE));
    assert_eq!(scheduler.next_deadline(), t0 + Duration::from_secs(4));

    // At 4s, cron poll is due while idle shutdown is still 6s away.
    let at_cron = t0 + Duration::from_secs(4);
    assert_eq!(
        scheduler.due_actions(at_cron),
        DueActions {
            poll_cron: true,
            reclaim_memory: false,
            check_idle_shutdown: false,
        }
    );
    // If cron starts no work, idle_shutdown_at stays at t0 + 10s.
    scheduler.record_cron_poll(at_cron, 5_000, Some(11_000));
    scheduler.record_reclaim(0);
    scheduler.sync_idle(at_cron, true);
    assert_eq!(scheduler.cron_poll_at, t0 + IDLE_EXIT_GRACE);
    assert_eq!(scheduler.idle_shutdown_at, Some(t0 + IDLE_EXIT_GRACE));

    // At 10s, both cron and idle shutdown are due; polling cron first and starting work
    // clears idle_shutdown_at before shutdown can fire.
    let at_grace = t0 + IDLE_EXIT_GRACE;
    assert_eq!(
        scheduler.due_actions(at_grace),
        DueActions {
            poll_cron: true,
            reclaim_memory: false,
            check_idle_shutdown: true,
        }
    );
    scheduler.record_cron_poll(at_grace, 11_000, None);
    scheduler.defer_reclaim_while_active();
    scheduler.sync_idle(at_grace, false);
    assert_eq!(scheduler.idle_shutdown_at, None);
    assert!(!scheduler.is_idle_shutdown_due(at_grace));
}

#[test]
fn keep_alive_off_ends_work_closed() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), Some(bistre_core::VaultKey::generate()?))?;
    let storage = engine.storage();
    storage.upsert_cron_job(CronJobRecord {
        id: String::new(),
        name: "Nightly".to_owned(),
        workspace_id: "default".to_owned(),
        assistant_id: "default_assistant".to_owned(),
        schedule_expr: "0 3 * * *".to_owned(),
        prompt: "x".to_owned(),
        mode: ThreadMode::Act,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        use_worktree: false,
        enabled: true,
        next_run_ms: unix_now_ms() + 3_600_000,
        last_run_id: None,
        last_status: CronJobStatus::Idle,
    })?;
    let apps = AttachedApps::default();
    assert!(!is_idle(&engine, &apps, true, false));
    let mut settings = storage.load_settings()?;
    settings.daemon_keep_alive_when_active = false;
    storage.save_settings(settings)?;
    assert!(is_idle(&engine, &apps, true, false));
    assert!(!is_idle(&engine, &apps, true, true));
    assert!(!is_idle(&engine, &apps, false, false));
    Ok(())
}

#[test]
fn only_run_state_events_wake_housekeeping() {
    assert!(!wakes_housekeeping(&EngineEvent::DeltaBatch {
        thread_id: "t".to_owned(),
        chunks: Vec::new(),
    }));
    assert!(wakes_housekeeping(&EngineEvent::RunFinished {
        thread_id: "t".to_owned(),
        node_id: "n".to_owned(),
        cancelled: false,
        failed: false,
    }));
    assert!(wakes_housekeeping(&EngineEvent::BackgroundTaskUpdated {
        task: BackgroundTaskRecord {
            id: "bg-1".to_owned(),
            thread_id: "t".to_owned(),
            run_id: Some("r".to_owned()),
            label: "build".to_owned(),
            command: "sleep 1".to_owned(),
            status: BackgroundTaskStatus::Running,
            is_daemon: false,
            exit_code: None,
            output_tail: String::new(),
            output_overflow_path: None,
            started_at_ms: 0,
            finished_at_ms: None,
        },
    }));
}

#[tokio::test]
async fn power_reconcile_avoids_coordinator_loop() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), Some(bistre_core::VaultKey::generate()?))?;
    let mut rx = engine.power_coordinator().subscribe();
    engine
        .power_coordinator()
        .notify_system_event(SystemPowerEvent::DidResume);
    let first = rx.try_recv()?;
    assert_eq!(first, SystemPowerEvent::DidResume);
    engine.reconcile_power_event(first)?;
    assert!(rx.try_recv().is_err());
    Ok(())
}

async fn flush_housekeeping_event_bus(
    tx: &tokio::sync::broadcast::Sender<EngineEvent>,
) -> Result<(), Box<dyn std::error::Error>> {
    tx.send(EngineEvent::DeltaBatch {
        thread_id: "flush".to_owned(),
        chunks: Vec::new(),
    })?;
    for _ in 0..400 {
        if tx.is_empty() {
            return Ok(());
        }
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    Err("housekeeping loop did not drain event bus".into())
}

fn seed_due_job_excess_worktrees(
    engine: &InProcessEngine,
    data_dir: &Path,
) -> Result<(String, PathBuf), Box<dyn std::error::Error>> {
    let storage = engine.storage();
    let job = storage.upsert_cron_job(CronJobRecord {
        id: String::new(),
        name: "Lifecycle Skip".to_owned(),
        workspace_id: "default".to_owned(),
        assistant_id: "default_assistant".to_owned(),
        schedule_expr: "every 5m".to_owned(),
        prompt: "ping".to_owned(),
        mode: ThreadMode::Act,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        use_worktree: false,
        enabled: true,
        next_run_ms: unix_now_ms() - 60_000,
        last_run_id: None,
        last_status: CronJobStatus::Idle,
    })?;
    let cron_root = bistre_core::cron::cron_worktrees_root(data_dir);
    std::fs::create_dir_all(&cron_root)?;
    let excess_count = bistre_core::cron::MAX_SCHEDULED_WORKTREES + 1;
    let mut entries = Vec::with_capacity(excess_count);
    for idx in 0..excess_count {
        let wt = cron_root.join(format!("bistre-cron-test-{idx}"));
        std::fs::create_dir_all(&wt)?;
        entries.push(bistre_core::cron::RegisteredCronWorktree {
            path: wt.display().to_string(),
            source_root: data_dir.display().to_string(),
            job_id: job.id.clone(),
            thread_id: format!("t-done-{idx}"),
            used_git_worktree: false,
            created_at_ms: 1_000 + i64::try_from(idx).unwrap_or(0),
        });
    }
    bistre_core::cron::save_registered_cron_worktrees(&storage, &entries)?;
    let oldest_wt = PathBuf::from(&entries.first().ok_or("missing seeded worktree")?.path);
    Ok((job.id, oldest_wt))
}

#[tokio::test]
async fn lifecycle_wakes_skip_cron_worktree_prune() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), Some(bistre_core::VaultKey::generate()?))?;
    let apps = Arc::new(AttachedApps::default());
    let (shutdown_tx, _shutdown_rx) = watch::channel(false);
    let shutdown = Arc::new(shutdown_tx);
    let (_tray_tx, tray_rx) = watch::channel(false);
    let cron_wake = Arc::new(Notify::new());
    let (tx, rx) = tokio::sync::broadcast::channel::<EngineEvent>(16);

    let handle = bistre_core::task_spawn::spawn_erased(run_housekeeping_loop(HousekeepingLoop {
        engine: Arc::clone(&engine),
        data_dir: dir.path().to_path_buf(),
        shutdown: Arc::clone(&shutdown),
        apps: Arc::clone(&apps),
        active_scoped: true,
        tray_active: tray_rx,
        events: bistre_core::EngineEventReceiver::from_plain(rx),
        cron_wake: Arc::clone(&cron_wake),
        cron_epoch: || 0,
        initial_delay: Duration::ZERO,
        idle_wait_override: None,
        post_activity_reclaim_override: None,
        reclaim_count: None,
    }));
    flush_housekeeping_event_bus(&tx).await?;

    // Seed a due cron job and excess completed worktrees directly in storage without
    // notifying the cron scheduler, so only a cron poll would claim or prune them.
    let storage = engine.storage();
    let (job_id, oldest_wt) = seed_due_job_excess_worktrees(&engine, dir.path())?;

    // Trigger Wake::Lifecycle via both apps.changed() and EngineEvent::RunFinished.
    apps.touch_activity();
    tx.send(EngineEvent::RunFinished {
        thread_id: "t-live".to_owned(),
        node_id: "n-live".to_owned(),
        cancelled: false,
        failed: false,
    })?;
    flush_housekeeping_event_bus(&tx).await?;

    let after_lifecycle = storage
        .list_cron_jobs()?
        .into_iter()
        .find(|j| j.id == job_id)
        .ok_or("seeded cron job missing")?;
    assert_eq!(after_lifecycle.last_status, CronJobStatus::Idle);
    assert!(
        std::fs::symlink_metadata(&oldest_wt).is_ok(),
        "Wake::Lifecycle must not prune cron worktrees"
    );

    // Now send Wake::CronSchedule and confirm both polling and pruning run.
    cron_wake.notify_one();
    let mut cron_ran = false;
    for _ in 0..400 {
        let current = storage
            .list_cron_jobs()?
            .into_iter()
            .find(|j| j.id == job_id)
            .ok_or("seeded cron job missing after cron wake")?;
        if current.last_status != CronJobStatus::Idle
            && std::fs::symlink_metadata(&oldest_wt).is_err()
        {
            cron_ran = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    assert!(
        cron_ran,
        "Wake::CronSchedule must poll due cron jobs and prune excess completed worktrees"
    );

    drop(tx);
    handle.await?;
    Ok(())
}

#[tokio::test]
async fn tray_active_change_wakes_housekeeping() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), Some(bistre_core::VaultKey::generate()?))?;
    let (shutdown_tx, _shutdown_rx) = watch::channel(false);
    let (tray_tx, tray_rx) = watch::channel(true);
    let (_tx, rx) = tokio::sync::broadcast::channel::<EngineEvent>(4);
    let mut ctx = HousekeepingLoop {
        engine,
        data_dir: dir.path().to_path_buf(),
        shutdown: Arc::new(shutdown_tx),
        apps: Arc::new(AttachedApps::default()),
        active_scoped: true,
        tray_active: tray_rx,
        events: bistre_core::EngineEventReceiver::from_plain(rx),
        cron_wake: Arc::new(Notify::new()),
        cron_epoch: || 0,
        initial_delay: Duration::ZERO,
        idle_wait_override: None,
        post_activity_reclaim_override: None,
        reclaim_count: None,
    };
    assert!(!ctx.is_idle_async().await);
    tray_tx.send_replace(false);
    let tray_changed = Notify::new();
    let wake = tokio::time::timeout(
        Duration::from_millis(200),
        wait_housekeeping_wake(
            tokio::time::Instant::now() + Duration::from_secs(60),
            &mut ctx,
            &tray_changed,
            0,
        ),
    )
    .await?;
    assert!(matches!(wake, Wake::Lifecycle));
    assert!(ctx.is_idle_async().await);
    Ok(())
}

fn env_from<'a>(
    pairs: &'a [(&'a str, &'a str)],
) -> impl Fn(&str) -> Option<std::ffi::OsString> + 'a {
    move |key| {
        pairs
            .iter()
            .find(|(candidate, _)| *candidate == key)
            .map(|(_, value)| std::ffi::OsString::from(*value))
    }
}

#[test]
fn resolve_default_data_dir_platform_paths() -> Result<(), Box<dyn std::error::Error>> {
    let win_override = resolve_default_data_dir_with(
        true,
        env_from(&[
            ("BISTRE_DATA_DIR", "  /custom/bistre-win  "),
            ("LOCALAPPDATA", r"C:\Users\alice\AppData\Local"),
            ("USERPROFILE", r"C:\Users\alice"),
        ]),
    )?;
    assert_eq!(win_override, PathBuf::from("/custom/bistre-win"));

    let linux_override = resolve_default_data_dir_with(
        false,
        env_from(&[
            ("BISTRE_DATA_DIR", "\t/custom/bistre-linux\n"),
            ("XDG_DATA_HOME", "/home/alice/.local/share"),
            ("HOME", "/home/alice"),
        ]),
    )?;
    assert_eq!(linux_override, PathBuf::from("/custom/bistre-linux"));

    let win_local = resolve_default_data_dir_with(
        true,
        env_from(&[
            ("LOCALAPPDATA", r"C:\Users\alice\AppData\Local"),
            ("USERPROFILE", r"C:\Users\alice"),
        ]),
    )?;
    assert_eq!(
        win_local,
        PathBuf::from(r"C:\Users\alice\AppData\Local").join("Bistre")
    );

    let win_profile =
        resolve_default_data_dir_with(true, env_from(&[("USERPROFILE", r"C:\Users\alice")]))?;
    assert_eq!(
        win_profile,
        PathBuf::from(r"C:\Users\alice")
            .join(r"AppData\Local")
            .join("Bistre")
    );

    let linux_xdg = resolve_default_data_dir_with(
        false,
        env_from(&[("XDG_DATA_HOME", "/srv/xdg-data"), ("HOME", "/home/alice")]),
    )?;
    assert_eq!(
        linux_xdg,
        PathBuf::from("/srv/xdg-data").join("dev.bistre.bistre_app/bistre_data")
    );

    let linux_home = resolve_default_data_dir_with(false, env_from(&[("HOME", "/home/alice")]))?;
    assert_eq!(
        linux_home,
        PathBuf::from("/home/alice").join(".local/share/dev.bistre.bistre_app/bistre_data")
    );
    Ok(())
}

#[test]
fn default_data_dir_blank_fallback_error() -> Result<(), Box<dyn std::error::Error>> {
    let win_fallback = resolve_default_data_dir_with(
        true,
        env_from(&[
            ("BISTRE_DATA_DIR", "   \t "),
            ("LOCALAPPDATA", ""),
            ("USERPROFILE", "  C:\\Users\\bob  "),
        ]),
    )?;
    assert_eq!(
        win_fallback,
        PathBuf::from(r"C:\Users\bob")
            .join(r"AppData\Local")
            .join("Bistre")
    );

    let linux_fallback = resolve_default_data_dir_with(
        false,
        env_from(&[
            ("BISTRE_DATA_DIR", ""),
            ("XDG_DATA_HOME", "   "),
            ("HOME", " /home/bob "),
        ]),
    )?;
    assert_eq!(
        linux_fallback,
        PathBuf::from("/home/bob").join(".local/share/dev.bistre.bistre_app/bistre_data")
    );

    let expected_err =
        BistreError::with_detail(DiagnosticKey::InvalidInput, "daemon_data_dir_unresolved");
    let win_err = resolve_default_data_dir_with(
        true,
        env_from(&[
            ("BISTRE_DATA_DIR", "  "),
            ("LOCALAPPDATA", "\t"),
            ("USERPROFILE", ""),
        ]),
    );
    assert_eq!(win_err, Err(expected_err.clone()));

    let linux_err = resolve_default_data_dir_with(
        false,
        env_from(&[
            ("BISTRE_DATA_DIR", ""),
            ("XDG_DATA_HOME", " "),
            ("HOME", ""),
        ]),
    );
    assert_eq!(linux_err, Err(expected_err));
    Ok(())
}

#[tokio::test]
async fn active_daemon_stays_alive_for_bg_task_exits_after_finish()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), Some(bistre_core::VaultKey::generate()?))?;
    let thread = engine
        .create_thread(None, "BgKeepAlive".to_owned(), ThreadMode::Act, None, None)
        .await?;
    let cancel = Arc::new(bistre_core::AtomicStopSignal::new());
    let cmd = if cfg!(windows) {
        "ping -n 30 127.0.0.1"
    } else {
        "sleep 30"
    };
    let out = engine
        .bg_tasks()
        .run_or_background_shell(
            dir.path(),
            &thread.id,
            "run-bg-keepalive",
            cmd,
            Some("Keepalive bg task"),
            bistre_core::ShellLaunchMode::ImmediateBackground { is_daemon: true },
            &cancel,
        )
        .await?;
    assert!(out.ok);
    assert_eq!(engine.active_work_summary().active_runs, 0);
    assert_eq!(engine.active_work_summary().live_background_tasks, 1);

    let apps = Arc::new(AttachedApps::default());
    let (shutdown_tx, mut shutdown_rx) = watch::channel(false);
    let (_tray_tx, tray_rx) = watch::channel(false);
    let handle = bistre_core::task_spawn::spawn_erased(run_housekeeping_loop(HousekeepingLoop {
        engine: Arc::clone(&engine),
        data_dir: dir.path().to_path_buf(),
        shutdown: Arc::new(shutdown_tx),
        apps,
        active_scoped: true,
        tray_active: tray_rx,
        events: engine.subscribe_events(),
        cron_wake: Arc::new(Notify::new()),
        cron_epoch: || 0,
        initial_delay: Duration::ZERO,
        idle_wait_override: Some(Duration::from_millis(40)),
        post_activity_reclaim_override: None,
        reclaim_count: None,
    }));
    // Wait well past idle_wait_override while background task is running with active_runs == 0.
    tokio::time::sleep(Duration::from_millis(120)).await;
    assert!(!*shutdown_rx.borrow());

    // Stop the background task; supervisor emits BackgroundTaskUpdated which wakes housekeeping
    // immediately out of MAX_SCHEDULE_SLEEP, and the daemon exits after idle_wait_override.
    engine.bg_tasks().kill_all();
    tokio::time::timeout(Duration::from_secs(3), shutdown_rx.wait_for(|v| *v)).await??;
    assert_eq!(engine.active_work_count(), 0);
    handle.await?;
    engine.shutdown().await?;
    Ok(())
}

async fn configure_held_loopback_provider(
    engine: &InProcessEngine,
) -> Result<
    (
        tokio::sync::oneshot::Sender<()>,
        tokio::task::JoinHandle<()>,
    ),
    Box<dyn std::error::Error>,
> {
    use tokio::io::AsyncReadExt as _;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let (release_tx, mut release_rx) = tokio::sync::oneshot::channel::<()>();
    let server = bistre_core::task_spawn::spawn_erased(async move {
        let mut held = Vec::new();
        loop {
            tokio::select! {
                _ = &mut release_rx => break,
                accepted = listener.accept() => {
                    let Ok((mut socket, _)) = accepted else { break; };
                    let mut buf = [0_u8; 4096];
                    if socket.read(&mut buf).await.is_ok() {
                        held.push(socket);
                    }
                }
            }
        }
        drop(held);
    });
    let custom = engine
        .create_provider(
            "Held Loopback".to_owned(),
            bistre_protocol::ProviderDialect::CustomOpenAi,
            format!("http://{addr}/v1"),
            "test-chat-model".to_owned(),
            String::new(),
            String::new(),
            None,
        )
        .await?;
    let mut settings = engine.load_settings().await?;
    settings.active_provider_id = custom.id;
    settings.active_model_id = "test-chat-model".to_owned();
    engine.storage().save_settings(settings)?;
    Ok((release_tx, server))
}

#[tokio::test]
async fn active_daemon_stays_alive_across_suspend_resume_exits_completion()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), Some(bistre_core::VaultKey::generate()?))?;
    let (release_tx, server) = configure_held_loopback_provider(&engine).await?;
    let thread = engine
        .create_thread(
            None,
            "SuspendKeepAlive".to_owned(),
            ThreadMode::Act,
            None,
            None,
        )
        .await?;
    let user_node = engine
        .append_node(
            thread.id.clone(),
            None,
            bistre_protocol::NodeRole::User,
            "resume overnight work".to_owned(),
            None,
        )
        .await?;
    let run = engine.storage().create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: Some(user_node.id),
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;

    let apps = Arc::new(AttachedApps::default());
    let (shutdown_tx, mut shutdown_rx) = watch::channel(false);
    let (_tray_tx, tray_rx) = watch::channel(false);
    let handle = bistre_core::task_spawn::spawn_erased(run_housekeeping_loop(HousekeepingLoop {
        engine: Arc::clone(&engine),
        data_dir: dir.path().to_path_buf(),
        shutdown: Arc::new(shutdown_tx),
        apps,
        active_scoped: true,
        tray_active: tray_rx,
        events: engine.subscribe_events(),
        cron_wake: Arc::new(Notify::new()),
        cron_epoch: || 0,
        initial_delay: Duration::ZERO,
        idle_wait_override: Some(Duration::from_millis(40)),
        post_activity_reclaim_override: None,
        reclaim_count: None,
    }));

    // Host suspends: durable run parks as SleepPaused while active_runs == 0.
    let suspended = engine
        .notify_power_event(SystemPowerEvent::WillSuspend)
        .await?;
    assert_eq!(suspended, 0);
    assert_eq!(
        engine.storage().get_agent_run(&run.id)?.map(|r| r.status),
        Some(RunStatus::SleepPaused)
    );
    assert_eq!(engine.active_work_summary().active_runs, 0);
    assert_eq!(engine.active_work_summary().durable_runs, 1);

    tokio::time::sleep(Duration::from_millis(120)).await;
    assert!(!*shutdown_rx.borrow());

    // Host resumes: SleepPaused respawns a live worker and daemon stays alive.
    let resumed = engine
        .notify_power_event(SystemPowerEvent::DidResume)
        .await?;
    assert_eq!(resumed, 1);
    assert!(engine.active_work_count() >= 1);
    tokio::time::sleep(Duration::from_millis(120)).await;
    assert!(!*shutdown_rx.borrow());

    // Stop the resumed run so it reaches a terminal status and emits RunFinished.
    engine.cancel_active_run(thread.id).await?;
    tokio::time::timeout(Duration::from_secs(3), shutdown_rx.wait_for(|v| *v)).await??;
    assert_eq!(engine.active_work_count(), 0);
    handle.await?;
    drop(release_tx);
    server.await?;
    engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn lifecycle_wake_reclaims_idle_memory_without_app_activity()
-> Result<(), Box<dyn std::error::Error>> {
    use std::sync::atomic::{AtomicUsize, Ordering};

    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), Some(bistre_core::VaultKey::generate()?))?;
    let apps = Arc::new(AttachedApps::default());
    let (shutdown_tx, _shutdown_rx) = watch::channel(false);
    let (_tray_tx, tray_rx) = watch::channel(false);
    let (tx, rx) = tokio::sync::broadcast::channel::<EngineEvent>(16);
    let reclaim_count = Arc::new(AtomicUsize::new(0));

    let handle = bistre_core::task_spawn::spawn_erased(run_housekeeping_loop(HousekeepingLoop {
        engine: Arc::clone(&engine),
        data_dir: dir.path().to_path_buf(),
        shutdown: Arc::new(shutdown_tx),
        apps: Arc::clone(&apps),
        active_scoped: false,
        tray_active: tray_rx,
        events: bistre_core::EngineEventReceiver::from_plain(rx),
        cron_wake: Arc::new(Notify::new()),
        cron_epoch: || 0,
        initial_delay: Duration::ZERO,
        idle_wait_override: None,
        post_activity_reclaim_override: Some(Duration::from_millis(40)),
        reclaim_count: Some(Arc::clone(&reclaim_count)),
    }));
    flush_housekeeping_event_bus(&tx).await?;
    assert_eq!(reclaim_count.load(Ordering::SeqCst), 1);

    let activity_before = apps.last_activity_ms();
    engine
        .storage()
        .set_kv_meta("quiescence-probe".to_owned(), "active".to_owned())?;

    tx.send(EngineEvent::RunFinished {
        thread_id: "t-headless".to_owned(),
        node_id: "n-headless".to_owned(),
        cancelled: false,
        failed: false,
    })?;
    flush_housekeeping_event_bus(&tx).await?;
    assert_eq!(
        reclaim_count.load(Ordering::SeqCst),
        1,
        "Wake::Lifecycle must wait for the settle delay instead of reclaiming at 0s"
    );

    let mut reclaimed = false;
    for _ in 0..200 {
        if reclaim_count.load(Ordering::SeqCst) >= 2 {
            reclaimed = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    assert!(
        reclaimed,
        "quiescence housekeeping must reclaim idle memory after RunFinished without app activity"
    );
    assert_eq!(apps.last_activity_ms(), activity_before);
    assert_eq!(
        engine.storage().get_kv_meta("quiescence-probe")?,
        Some("active".to_owned())
    );

    drop(tx);
    handle.await?;
    engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn attached_app_post_run_activity_reclaims_after_settle_delay()
-> Result<(), Box<dyn std::error::Error>> {
    use std::sync::atomic::{AtomicUsize, Ordering};

    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), Some(bistre_core::VaultKey::generate()?))?;
    let apps = Arc::new(AttachedApps::default());
    let (shutdown_tx, _shutdown_rx) = watch::channel(false);
    let (_tray_tx, tray_rx) = watch::channel(false);
    let (tx, rx) = tokio::sync::broadcast::channel::<EngineEvent>(16);
    let reclaim_count = Arc::new(AtomicUsize::new(0));

    let handle = bistre_core::task_spawn::spawn_erased(run_housekeeping_loop(HousekeepingLoop {
        engine: Arc::clone(&engine),
        data_dir: dir.path().to_path_buf(),
        shutdown: Arc::new(shutdown_tx),
        apps: Arc::clone(&apps),
        active_scoped: false,
        tray_active: tray_rx,
        events: bistre_core::EngineEventReceiver::from_plain(rx),
        cron_wake: Arc::new(Notify::new()),
        cron_epoch: || 0,
        initial_delay: Duration::ZERO,
        idle_wait_override: None,
        post_activity_reclaim_override: Some(Duration::from_millis(40)),
        reclaim_count: Some(Arc::clone(&reclaim_count)),
    }));
    flush_housekeeping_event_bus(&tx).await?;
    assert_eq!(reclaim_count.load(Ordering::SeqCst), 1);

    tx.send(EngineEvent::RunFinished {
        thread_id: "t-stream".to_owned(),
        node_id: "n-stream".to_owned(),
        cancelled: false,
        failed: false,
    })?;
    flush_housekeeping_event_bus(&tx).await?;
    assert_eq!(
        reclaim_count.load(Ordering::SeqCst),
        1,
        "RunFinished must arm the settling window rather than reclaiming immediately at 0s"
    );
    // Simulate trailing refreshAfterRun RPC activity right after RunFinished.
    tokio::time::sleep(Duration::from_millis(10)).await;
    apps.touch_activity();

    let mut settled = false;
    for _ in 0..200 {
        if reclaim_count.load(Ordering::SeqCst) >= 2 {
            settled = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    assert!(
        settled,
        "housekeeping must coalesce post-run app RPCs into a single quiescence reclaim after settle delay"
    );
    tokio::time::sleep(Duration::from_millis(60)).await;
    assert_eq!(
        reclaim_count.load(Ordering::SeqCst),
        2,
        "settled reclaim must clear its deadline and not re-fire without new activity"
    );

    drop(tx);
    handle.await?;
    engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn idle_daemon_reclaims_without_premature_exit_and_respects_grace()
-> Result<(), Box<dyn std::error::Error>> {
    use std::sync::atomic::{AtomicUsize, Ordering};

    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), Some(bistre_core::VaultKey::generate()?))?;
    let apps = Arc::new(AttachedApps::default());
    let (shutdown_tx, mut shutdown_rx) = watch::channel(false);
    let (_tray_tx, tray_rx) = watch::channel(false);
    let (tx, rx) = tokio::sync::broadcast::channel::<EngineEvent>(16);
    let reclaim_count = Arc::new(AtomicUsize::new(0));

    let handle = bistre_core::task_spawn::spawn_erased(run_housekeeping_loop(HousekeepingLoop {
        engine: Arc::clone(&engine),
        data_dir: dir.path().to_path_buf(),
        shutdown: Arc::new(shutdown_tx),
        apps: Arc::clone(&apps),
        active_scoped: true,
        tray_active: tray_rx,
        events: bistre_core::EngineEventReceiver::from_plain(rx),
        cron_wake: Arc::new(Notify::new()),
        cron_epoch: || 0,
        initial_delay: Duration::ZERO,
        idle_wait_override: Some(Duration::from_millis(220)),
        post_activity_reclaim_override: Some(Duration::from_millis(40)),
        reclaim_count: Some(Arc::clone(&reclaim_count)),
    }));
    flush_housekeeping_event_bus(&tx).await?;
    assert_eq!(reclaim_count.load(Ordering::SeqCst), 1);

    // Trigger Wake::Lifecycle while idle; reclaim should fire at 40ms without exiting early.
    tx.send(EngineEvent::RunFinished {
        thread_id: "t-idle-grace".to_owned(),
        node_id: "n-idle-grace".to_owned(),
        cancelled: false,
        failed: false,
    })?;
    flush_housekeeping_event_bus(&tx).await?;
    let mut reclaimed = false;
    for _ in 0..80 {
        if reclaim_count.load(Ordering::SeqCst) >= 2 {
            reclaimed = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    assert!(reclaimed, "post-activity reclaim must run at 40ms");
    assert!(
        !*shutdown_rx.borrow(),
        "reclaim deadline at 40ms must not truncate the 220ms idle shutdown grace"
    );

    // Daemon must still shut down once the full idle grace elapses.
    tokio::time::timeout(Duration::from_secs(2), shutdown_rx.wait_for(|v| *v)).await??;
    handle.await?;
    engine.shutdown().await?;
    Ok(())
}
