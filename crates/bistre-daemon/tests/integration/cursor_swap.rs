//! Multi-process E2E tests against the real `bistre-daemon` binary for epoch-aware event
//! cursors, reconnect replay, due cron wakeup after restore, and data-wipe cursor reset.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use super::launch_support::open_desktop_engine;
use bistre_ipc_client::client::DaemonStream;
use bistre_ipc_client::client::{daemon_ipc_endpoint, probe_daemon_alive, read_ipc_frame};
use bistre_ipc_client::relaunch::{
    FollowConfig, RelaunchCoordinator, SupervisorTimings, follow_events, subscribe_events,
};
use bistre_platform::process_util::{
    ChildContainment, ContainedChild, desktop_host_command, spawn_contained,
};
use bistre_protocol::{
    CronJobRecord, DaemonEventFrame, EngineEvent, EventStreamCursor, SteeringLane, ThreadMode,
    UnattendedPolicy,
};
use tokio::sync::{broadcast, watch};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn daemon_exe() -> PathBuf {
    PathBuf::from(env!("CARGO_BIN_EXE_bistre-daemon"))
}

fn unix_now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
}

async fn wait_daemon(alive: bool, endpoint: &str) -> bool {
    for _ in 0..80 {
        if probe_daemon_alive(endpoint).await == alive {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    false
}

async fn spawn_daemon(
    data_dir: &Path,
    endpoint: &str,
) -> Result<(ContainedChild, ChildContainment), Box<dyn std::error::Error>> {
    let mut cmd = desktop_host_command(daemon_exe());
    cmd.arg("--data-dir").arg(data_dir);
    let (child, guard) = spawn_contained(&mut cmd)?;
    assert!(wait_daemon(true, endpoint).await, "daemon did not start");
    Ok((child, guard))
}

async fn stop_daemon(data_dir: &Path, mut child: ContainedChild) -> TestResult {
    let mut stop_cmd = desktop_host_command(daemon_exe());
    stop_cmd.arg("--stop").arg("--data-dir").arg(data_dir);
    let (mut stop_child, _stop_guard) = spawn_contained(&mut stop_cmd)?;
    assert!(stop_child.wait().await?.success());
    assert!(child.wait().await?.success());
    Ok(())
}

async fn read_frame(
    sub: &mut DaemonStream,
) -> Result<DaemonEventFrame, Box<dyn std::error::Error>> {
    Ok(tokio::time::timeout(Duration::from_secs(3), read_ipc_frame(sub)).await??)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn restore_resets_stream_replay() -> TestResult {
    let dir = tempfile::tempdir()?;
    let endpoint = daemon_ipc_endpoint(dir.path());
    let (child, _guard) = spawn_daemon(dir.path(), &endpoint).await?;
    let (app, _) = open_desktop_engine(dir.path(), None).await?.into_parts();

    let thread = app
        .create_thread(None, "Cursor swap".to_owned(), ThreadMode::Act, None, None)
        .await?;
    let backup = dir.path().join("cursor0.sqlite");
    app.backup_database(backup.display().to_string()).await?;

    let mut live = subscribe_events(&endpoint, None).await?;
    let ready = read_frame(&mut live).await?;
    let old_epoch = ready.daemon_epoch;
    assert_eq!(ready.cursor, 0);

    for i in 1..=10_u32 {
        app.enqueue_steering(
            thread.id.clone(),
            format!("pre-{i}"),
            SteeringLane::Steer,
            Vec::new(),
            Vec::new(),
        )
        .await?;
        let frame = read_frame(&mut live).await?;
        assert_eq!(frame.cursor, u64::from(i));
    }

    app.restore_database(backup.display().to_string()).await?;
    let restored = read_frame(&mut live).await?;
    assert_eq!(restored.event, Some(EngineEvent::EventStreamRestored));
    assert!(restored.daemon_epoch > old_epoch);
    assert_eq!(restored.cursor, 0);

    let mut live_cursors = Vec::new();
    for i in 1..=3_u32 {
        app.enqueue_steering(
            thread.id.clone(),
            format!("post-{i}"),
            SteeringLane::Steer,
            Vec::new(),
            Vec::new(),
        )
        .await?;
        let frame = read_frame(&mut live).await?;
        assert_eq!(frame.daemon_epoch, restored.daemon_epoch);
        live_cursors.push(frame.cursor);
    }
    assert_eq!(live_cursors, vec![1, 2, 3]);

    let mut replay_sub =
        subscribe_events(&endpoint, Some(EventStreamCursor::new(old_epoch, 10))).await?;
    let mut replayed = Vec::new();
    loop {
        let frame = read_frame(&mut replay_sub).await?;
        if frame.event.is_none() {
            assert_eq!(frame.cursor, 3);
            break;
        }
        assert_eq!(frame.daemon_epoch, restored.daemon_epoch);
        replayed.push(frame.cursor);
    }
    assert_eq!(replayed, vec![1, 2, 3]);

    drop((live, replay_sub));
    app.shutdown().await?;
    drop(app);
    stop_daemon(dir.path(), child).await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn restore_wakes_due_cron_job_promptly() -> TestResult {
    let dir = tempfile::tempdir()?;
    let backup_dir = tempfile::tempdir()?;
    let backup_path = backup_dir.path().join("due_cron.sqlite");
    let seed_engine = bistre_core::InProcessEngine::open(backup_dir.path(), None)?;
    seed_engine.storage().upsert_cron_job(CronJobRecord {
        id: "due-after-restore".to_owned(),
        name: "Due Restore Job".to_owned(),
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
        last_status: bistre_protocol::CronJobStatus::Idle,
    })?;
    seed_engine.storage().backup_database(&backup_path)?;
    seed_engine.shutdown().await?;

    let endpoint = daemon_ipc_endpoint(dir.path());
    let (child, _guard) = spawn_daemon(dir.path(), &endpoint).await?;
    // Wait past housekeeping's 500ms initial_delay so it enters MAX_SCHEDULE_SLEEP.
    tokio::time::sleep(Duration::from_millis(750)).await;

    let (app, _) = open_desktop_engine(dir.path(), None).await?.into_parts();
    let restored_at = Instant::now();
    app.restore_database(backup_path.display().to_string())
        .await?;

    let mut fired = false;
    while restored_at.elapsed() < Duration::from_secs(3) {
        let jobs = app.list_cron_jobs().await?;
        if jobs.iter().any(|j| {
            j.id == "due-after-restore" && j.last_status != bistre_protocol::CronJobStatus::Idle
        }) {
            fired = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(fired, "restored due cron job did not fire within 3s");

    app.shutdown().await?;
    drop(app);
    stop_daemon(dir.path(), child).await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn data_wipe_restart_resets_client_cursor() -> TestResult {
    let dir = tempfile::tempdir()?;
    let endpoint = daemon_ipc_endpoint(dir.path());
    let (child1, _guard1) = spawn_daemon(dir.path(), &endpoint).await?;

    let first = subscribe_events(&endpoint, None).await?;
    let (tx, _rx) = broadcast::channel(32);
    let (seq_tx, mut seq_rx) = broadcast::channel(32);
    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let follower = bistre_core::task_spawn::spawn_erased(follow_events(
        first,
        FollowConfig {
            endpoint: endpoint.clone(),
            data_dir: None,
            tx,
            sequenced_tx: Some(seq_tx),
            relaunch: None,
            coordinator: Arc::new(RelaunchCoordinator::default()),
            on_failover: None,
            shutdown_rx,
            reconnect_wake: None,
            timings: SupervisorTimings {
                fast_delays: vec![Duration::from_millis(50); 10],
                slow_initial: Duration::from_millis(50),
                slow_max: Duration::from_millis(100),
            },
        },
    ));

    let (app1, _) = open_desktop_engine(dir.path(), None).await?.into_parts();
    let t1 = app1
        .create_thread(None, "Before wipe".to_owned(), ThreadMode::Act, None, None)
        .await?;
    let mut old_epoch = None;
    for i in 1..=5_u32 {
        app1.enqueue_steering(
            t1.id.clone(),
            format!("w-{i}"),
            SteeringLane::Steer,
            Vec::new(),
            Vec::new(),
        )
        .await?;
        let ev = tokio::time::timeout(Duration::from_secs(3), seq_rx.recv()).await??;
        old_epoch = ev.daemon_epoch;
        assert_eq!(ev.event_seq, Some(u64::from(i)));
    }
    let old_epoch = old_epoch.ok_or("missing pre-wipe daemon_epoch")?;

    app1.request_data_wipe().await?;
    app1.shutdown().await?;
    drop(app1);
    stop_daemon(dir.path(), child1).await?;

    let (child2, _guard2) = spawn_daemon(dir.path(), &endpoint).await?;
    // Wait until follower reconnects and emits EventStreamRestored.
    let mut reconnected = false;
    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline {
        if let Ok(Ok(ev)) = tokio::time::timeout(Duration::from_millis(200), seq_rx.recv()).await
            && matches!(ev.event, EngineEvent::EventStreamRestored)
        {
            reconnected = true;
            break;
        }
    }
    assert!(reconnected, "follower did not reconnect after wipe");

    let (app2, _) = open_desktop_engine(dir.path(), None).await?.into_parts();
    let t2 = app2
        .create_thread(None, "After wipe".to_owned(), ThreadMode::Act, None, None)
        .await?;
    let mut post_seqs = Vec::new();
    for i in 1..=2_u32 {
        app2.enqueue_steering(
            t2.id.clone(),
            format!("after-{i}"),
            SteeringLane::Steer,
            Vec::new(),
            Vec::new(),
        )
        .await?;
        let ev = tokio::time::timeout(Duration::from_secs(3), seq_rx.recv()).await??;
        assert_ne!(ev.daemon_epoch, Some(old_epoch));
        post_seqs.push(ev.event_seq);
    }
    assert_eq!(post_seqs, vec![Some(1), Some(2)]);

    shutdown_tx.send(true)?;
    tokio::time::timeout(Duration::from_secs(2), follower).await??;
    app2.shutdown().await?;
    drop(app2);
    stop_daemon(dir.path(), child2).await
}

#[tokio::test]
async fn restore_wakes_tray_watchers() -> TestResult {
    let dir_a = tempfile::tempdir()?;
    let dir_b = tempfile::tempdir()?;
    let engine_a = bistre_core::InProcessEngine::open(dir_a.path(), None)?;
    let engine_b = bistre_core::InProcessEngine::open(dir_b.path(), None)?;
    let backup = dir_a.path().join("tray_backup.sqlite");
    engine_a.storage().backup_database(&backup)?;

    let tray_notify = engine_b.tray_config_changed();
    let mut events_rx = engine_b.subscribe_events();
    let tray_wait = tray_notify.notified();
    tokio::pin!(tray_wait);
    tray_wait.as_mut().enable();
    engine_b
        .restore_database(backup.display().to_string())
        .await?;
    tokio::time::timeout(Duration::from_secs(1), tray_wait).await?;
    assert_eq!(engine_b.latest_event_cursor().await?.epoch, 1);
    assert_eq!(
        tokio::time::timeout(Duration::from_secs(1), events_rx.recv()).await??,
        EngineEvent::EventStreamRestored
    );
    engine_a.shutdown().await?;
    engine_b.shutdown().await?;
    Ok(())
}
