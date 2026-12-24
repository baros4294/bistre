use super::*;
use bistre_protocol::{CronJobRecord, SystemPowerEvent, ThreadMode, UnattendedPolicy};

#[test]
fn housekeeping_waits_within_its_bounds() {
    let hr = Duration::from_hours(1);
    assert_eq!(housekeeping_wait(Duration::ZERO, false), MIN_SCHEDULE_SLEEP);
    assert_eq!(housekeeping_wait(hr, false), MAX_SCHEDULE_SLEEP);
    assert_eq!(
        housekeeping_wait(hr, true),
        MAX_SCHEDULE_SLEEP.min(IDLE_EXIT_GRACE)
    );
}

#[test]
fn keep_alive_off_lets_a_closed_window_end_live_work() -> Result<(), Box<dyn std::error::Error>> {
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
        last_status: "idle".to_owned(),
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
fn only_run_state_events_wake_the_housekeeping() {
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
}

#[tokio::test]
async fn power_reconcile_does_not_loop_back_into_coordinator()
-> Result<(), Box<dyn std::error::Error>> {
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

fn seed_due_job_and_excess_worktrees(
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
        last_status: "idle".to_owned(),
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
async fn lifecycle_wakes_skip_cron_polling_and_worktree_pruning()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), Some(bistre_core::VaultKey::generate()?))?;
    let apps = Arc::new(AttachedApps::default());
    let (shutdown_tx, _shutdown_rx) = watch::channel(false);
    let shutdown = Arc::new(shutdown_tx);
    let (_tray_tx, tray_rx) = watch::channel(false);
    let cron_wake = Arc::new(Notify::new());
    let (tx, rx) = tokio::sync::broadcast::channel::<EngineEvent>(16);

    let handle = tokio::spawn(run_housekeeping_loop(HousekeepingLoop {
        engine: Arc::clone(&engine),
        data_dir: dir.path().to_path_buf(),
        shutdown: Arc::clone(&shutdown),
        apps: Arc::clone(&apps),
        active_scoped: true,
        tray_active: tray_rx,
        events: rx,
        cron_wake: Arc::clone(&cron_wake),
        cron_epoch: || 0,
        initial_delay: Duration::ZERO,
    }));
    flush_housekeeping_event_bus(&tx).await?;

    // Seed a due cron job and excess completed worktrees directly in storage without
    // notifying the cron scheduler, so only a cron poll would claim or prune them.
    let storage = engine.storage();
    let (job_id, oldest_wt) = seed_due_job_and_excess_worktrees(&engine, dir.path())?;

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
    assert_eq!(after_lifecycle.last_status, "idle");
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
        if current.last_status != "idle" && std::fs::symlink_metadata(&oldest_wt).is_err() {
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
async fn tray_active_change_wakes_housekeeping_for_idle_reevaluation()
-> Result<(), Box<dyn std::error::Error>> {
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
        events: rx,
        cron_wake: Arc::new(Notify::new()),
        cron_epoch: || 0,
        initial_delay: Duration::ZERO,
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
