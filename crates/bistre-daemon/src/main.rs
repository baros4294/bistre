//! Resident Desktop Background Daemon for Bistre (ADR-0003, ADR-0013).
//!
//! Features:
//! - Survives Flutter window close while active agent runs or enabled cron jobs remain in flight,
//!   exiting cleanly once idle when launched in active-scoped mode (`--active-scoped`).
//! - Acquires run-scoped OS sleep inhibition (`Win32 PowerCreateRequest` on Windows; `systemd-logind`
//!   on Linux) and delivers OS suspend/resume notifications straight to `bistre-core`.
//! - Serves deterministic per-`data_dir` local IPC over Windows Named Pipe or Linux Unix Domain Socket
//!   with lossless `resume_after_cursor` event replay.

mod ipc_server;
#[cfg(target_os = "linux")]
mod power_linux;
#[cfg(windows)]
mod power_win32;
#[cfg(windows)]
mod shutdown_win32;
mod tray_config;
#[cfg(target_os = "linux")]
mod tray_linux;

use std::path::PathBuf;
use std::process::ExitCode;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use bistre_core::InProcessEngine;
use bistre_core::daemon_launch::WriterLock;
use bistre_core::daemon_serve::AttachedApps;
use bistre_core::ipc_client::{canonical_data_dir, daemon_ipc_endpoint};
use bistre_core::power::PowerGuardBackend;
use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, EngineEvent, NodeRole, SystemPowerEvent, ThreadMode,
    ensure_private_dir,
};
use ipc_server::{IPC_DRAIN_GRACE, spawn_ipc_server_task, stop_running_daemon};
use tokio::sync::{Notify, watch};

struct DaemonCli {
    data_dir: PathBuf,
    health_check: bool,
    active_scoped: bool,
    /// `--stop`: send an authenticated local IPC `daemon_shutdown` RPC and wait for clean exit (`D5-5`).
    stop: bool,
    /// `--seed-synthetic N`: seed N synthetic chats for `just perf` (temp data dirs only).
    seed_synthetic: u32,
}

/// Hard cap on synthetic chats a perf seed may create.
const MAX_SYNTHETIC_CHATS: u32 = 1000;

fn parse_cli() -> BistreResult<DaemonCli> {
    let (mut data_dir, mut health_check, mut active_scoped, mut stop, mut seed_synthetic) =
        (None, false, false, false, 0_u32);
    let mut args = std::env::args_os().skip(1);
    while let Some(arg) = args.next() {
        match arg.to_str() {
            Some("--health-check") => health_check = true,
            Some("--active-scoped") => active_scoped = true,
            Some("--stop") => stop = true,
            Some("--seed-synthetic") => {
                if let Some(val) = args.next()
                    && let Ok(s) = val.into_string()
                    && let Ok(n) = s.parse::<u32>()
                {
                    seed_synthetic = n.min(MAX_SYNTHETIC_CHATS);
                }
            }
            Some("--data-dir") => data_dir = args.next().map(PathBuf::from),
            _ => {}
        }
    }
    let resolved_dir = match data_dir {
        Some(dir) => canonical_data_dir(&dir),
        None => canonical_data_dir(&default_data_dir()?),
    };
    Ok(DaemonCli {
        data_dir: resolved_dir,
        health_check,
        active_scoped,
        stop,
        seed_synthetic,
    })
}

/// Seeds `count` synthetic chats (6 alternating turns each) for the repeatable perf harness.
fn seed_synthetic_chats(engine: &InProcessEngine, count: u32) -> BistreResult<()> {
    let storage = engine.storage();
    for i in 0..count {
        let thread = storage.create_thread(
            None,
            &format!("Synthetic chat {i:03}"),
            ThreadMode::Act,
            None,
            None,
        )?;
        let mut parent: Option<String> = None;
        for turn in 0..6_u32 {
            let (role, body) = if turn % 2 == 0 {
                (
                    NodeRole::User,
                    format!("Question {turn} for chat {i}: how should we keep the WAL small?"),
                )
            } else {
                (
                    NodeRole::Assistant,
                    format!(
                        "Answer {turn} for chat {i}.\n\n```rust\nfn checkpoint() -> u32 {{ {turn} }}\n```\n"
                    ),
                )
            };
            let node = storage.append_node(thread.id.clone(), parent.clone(), role, body, None)?;
            parent = Some(node.id);
        }
    }
    Ok(())
}

/// Longest the daemon sleeps before re-reading cron schedules (the app process may edit them).
const MAX_SCHEDULE_SLEEP: Duration = Duration::from_secs(300);
/// How long an active-scoped daemon waits, with the window closed and no work, before exiting.
const IDLE_EXIT_GRACE: Duration = Duration::from_secs(10);

fn unix_now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
}

/// Shortest housekeeping sleep: a due job that could not be advanced never makes the loop spin.
const MIN_SCHEDULE_SLEEP: Duration = Duration::from_secs(1);

/// Why the housekeeping loop woke up.
enum Wake {
    Deadline,
    Event,
    Closed,
}

/// How long the housekeeping sleeps: until the next cron deadline, within
/// [`MIN_SCHEDULE_SLEEP`]..=[`MAX_SCHEDULE_SLEEP`] (and [`IDLE_EXIT_GRACE`] when idle).
fn housekeeping_wait(until_cron: Duration, idle: bool) -> Duration {
    let cap = if idle {
        MAX_SCHEDULE_SLEEP.min(IDLE_EXIT_GRACE)
    } else {
        MAX_SCHEDULE_SLEEP
    };
    until_cron.clamp(MIN_SCHEDULE_SLEEP, cap)
}

/// Events that change whether work is running (and so the idle exit); deltas do not.
const fn wakes_housekeeping(event: &EngineEvent) -> bool {
    matches!(
        event,
        EngineEvent::RunStarted { .. }
            | EngineEvent::RunFinished { .. }
            | EngineEvent::RunStateChanged { .. }
    )
}

/// Earliest `next_run_ms` among enabled cron jobs.
fn next_cron_due_ms(engine: &InProcessEngine) -> Option<i64> {
    match engine.storage().list_cron_jobs() {
        Ok(jobs) => jobs
            .iter()
            .filter(|j| j.enabled)
            .map(|j| j.next_run_ms)
            .min(),
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), "reading cron schedules failed");
            None
        }
    }
}

/// Whether an active-scoped daemon has nothing to stay for: no app is attached, no Linux tray icon
/// is active, and either no work is live or the user turned off "keep running while a run is
/// active". Unreadable settings keep it running (the default), so a broken file never ends a run.
fn is_idle(
    engine: &InProcessEngine,
    apps: &AttachedApps,
    active_scoped: bool,
    tray_active: bool,
) -> bool {
    if !active_scoped || apps.any() || tray_active {
        return false;
    }
    if engine.active_work_count() == 0 {
        return true;
    }
    match engine.storage().load_settings() {
        Ok(settings) => !settings.daemon_keep_alive_when_active,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "settings unreadable; keeping work alive"
            );
            false
        }
    }
}

async fn run_due_cron_jobs(engine: &InProcessEngine, now_ms: i64) {
    match bistre_core::cron::poll_due_cron_jobs(&engine.storage(), now_ms) {
        Ok(due) if !due.is_empty() => {
            tracing::info!(count = due.len(), "daemon triggered scheduled cron jobs");
            for job in due {
                let (last_run_id, last_status) = match engine.start_scheduled_run(job.clone()).await
                {
                    Ok(thread_id) => (Some(thread_id), "started".to_owned()),
                    Err(err) => {
                        tracing::warn!(key = err.key.as_key(), "scheduled run did not start");
                        (job.last_run_id.clone(), err.key.as_key().to_owned())
                    }
                };
                if let Err(err) =
                    engine
                        .storage()
                        .update_cron_job_run_state(job.id, last_run_id, last_status)
                {
                    tracing::warn!(key = err.key.as_key(), "saving the job's last run failed");
                }
            }
        }
        Ok(_) => {}
        Err(err) => tracing::warn!(key = err.key.as_key(), "cron poll failed"),
    }
}

/// Event-driven housekeeping: fires due cron jobs and exits an idle active-scoped daemon.
/// Sleeps until the next cron deadline (at most [`MAX_SCHEDULE_SLEEP`]) and wakes early on
/// engine events or an app attaching or leaving; it never polls on a short timer.
fn spawn_idle_and_cron_task(
    engine: Arc<InProcessEngine>,
    shutdown: Arc<Notify>,
    apps: Arc<AttachedApps>,
    active_scoped: bool,
    tray_active: Arc<AtomicBool>,
) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        let mut events = engine.subscribe_events();
        let tray_changed = engine.tray_config_changed();
        loop {
            let now_ms = unix_now_ms();
            run_due_cron_jobs(&engine, now_ms).await;
            let until_cron = next_cron_due_ms(&engine).map_or(MAX_SCHEDULE_SLEEP, |due| {
                Duration::from_millis(u64::try_from(due.saturating_sub(now_ms)).unwrap_or(0))
            });
            let idle = is_idle(
                &engine,
                &apps,
                active_scoped,
                tray_active.load(Ordering::Relaxed),
            );
            let deadline = tokio::time::Instant::now() + housekeeping_wait(until_cron, idle);
            let woke = wait_housekeeping_wake(deadline, &mut events, &apps, &tray_changed).await;
            match woke {
                Wake::Closed => break,
                Wake::Deadline => {
                    if idle
                        && is_idle(
                            &engine,
                            &apps,
                            active_scoped,
                            tray_active.load(Ordering::Relaxed),
                        )
                    {
                        tracing::info!(
                            "active-scoped daemon idle after window close; shutting down cleanly"
                        );
                        shutdown.notify_waiters();
                        break;
                    }
                }
                Wake::Event if engine.update_handed_over() && !apps.any() => {
                    tracing::info!("update handed over and the app left; shutting down");
                    shutdown.notify_waiters();
                    break;
                }
                Wake::Event => {}
            }
        }
    })
}

async fn wait_housekeeping_wake(
    deadline: tokio::time::Instant,
    events: &mut tokio::sync::broadcast::Receiver<EngineEvent>,
    apps: &AttachedApps,
    tray_changed: &Notify,
) -> Wake {
    loop {
        tokio::select! {
            () = tokio::time::sleep_until(deadline) => return Wake::Deadline,
            recv = events.recv() => match recv {
                Err(tokio::sync::broadcast::error::RecvError::Closed) => return Wake::Closed,
                Ok(ev) if !wakes_housekeeping(&ev) => {}
                _ => return Wake::Event,
            },
            () = apps.changed().notified() => return Wake::Event,
            () = tray_changed.notified() => return Wake::Event,
        }
    }
}

async fn run_health_check_and_exit(engine: &InProcessEngine) -> ExitCode {
    match engine.health().await {
        Ok(snap) => {
            if let Ok(json) = serde_json::to_string(&snap) {
                #[expect(
                    clippy::print_stdout,
                    reason = "CLI --health-check outputs machine-readable JSON snapshot to stdout."
                )]
                {
                    println!("{json}");
                }
            }
            ExitCode::SUCCESS
        }
        Err(err) => {
            tracing::error!(diagnostic = %err, "health check failed");
            ExitCode::FAILURE
        }
    }
}

fn spawn_power_event_task(engine: Arc<InProcessEngine>) -> tokio::task::JoinHandle<()> {
    let mut power_rx = engine.power_coordinator().subscribe();
    tokio::spawn(async move {
        loop {
            match power_rx.recv().await {
                Ok(evt) => {
                    if let Err(err) = engine.reconcile_power_event(evt) {
                        tracing::warn!(key = err.key.as_key(), "power event handling failed");
                    }
                }
                Err(tokio::sync::broadcast::error::RecvError::Lagged(skipped)) => {
                    tracing::warn!(skipped, "power event listener lagged");
                }
                Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
            }
        }
    })
}

async fn bootstrap_daemon(
    cli: DaemonCli,
) -> Result<(DaemonCli, WriterLock, Arc<InProcessEngine>), ExitCode> {
    ensure_private_dir(&cli.data_dir).map_err(|err| {
        tracing::error!(error = %err, "failed to create daemon data directory");
        ExitCode::FAILURE
    })?;
    let lock = match WriterLock::try_acquire(&cli.data_dir) {
        Ok(Some(lock)) => lock,
        Ok(None) => {
            tracing::error!("diag.runtime.already_running");
            return Err(ExitCode::from(2));
        }
        Err(err) => {
            tracing::error!(diagnostic = %err, "single-instance lock unavailable");
            return Err(ExitCode::FAILURE);
        }
    };
    let engine = InProcessEngine::open_with_power_guard(
        &cli.data_dir,
        platform_power_backend(),
        bistre_core::vault_key::resolve_vault_key(&cli.data_dir).await,
    )
    .map_err(|err| {
        tracing::error!(diagnostic = %err, "engine bootstrap failed");
        ExitCode::FAILURE
    })?;
    engine.power_coordinator().set_daemon_connected(true);
    Ok((cli, lock, engine))
}

async fn wait_for_os_shutdown_signal() {
    #[cfg(windows)]
    {
        shutdown_win32::wait_for_windows_console_signal().await;
    }
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};
        let mut sigterm = match signal(SignalKind::terminate()) {
            Ok(s) => Some(s),
            Err(err) => {
                tracing::warn!(error = %err, "failed to install SIGTERM handler");
                None
            }
        };
        let mut sigint = match signal(SignalKind::interrupt()) {
            Ok(s) => Some(s),
            Err(err) => {
                tracing::warn!(error = %err, "failed to install SIGINT handler");
                None
            }
        };
        tokio::select! {
            () = async {
                match sigterm.as_mut() {
                    Some(s) => {
                        if s.recv().await.is_none() {
                            tracing::debug!("SIGTERM stream ended");
                        }
                    }
                    None => std::future::pending::<()>().await,
                }
            } => tracing::info!("SIGTERM received"),
            () = async {
                match sigint.as_mut() {
                    Some(s) => {
                        if s.recv().await.is_none() {
                            tracing::debug!("SIGINT stream ended");
                        }
                    }
                    None => std::future::pending::<()>().await,
                }
            } => tracing::info!("SIGINT received"),
        }
    }
    #[cfg(not(any(windows, unix)))]
    {
        if tokio::signal::ctrl_c().await.is_err() {
            tracing::warn!("ctrl_c handler unavailable");
        }
    }
}

// Two workers: enough for IPC plus one run, and far less idle RSS than one per core.
#[tokio::main(flavor = "multi_thread", worker_threads = 2)]
async fn main() -> ExitCode {
    tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::from_default_env())
        .with_target(false)
        .init();

    let cli = match parse_cli() {
        Ok(cli) => cli,
        Err(err) => {
            tracing::error!(diagnostic = %err, "failed to resolve daemon data directory");
            return ExitCode::FAILURE;
        }
    };
    if cli.stop {
        return stop_running_daemon(&cli.data_dir).await;
    }
    let (cli, lock, engine) = match bootstrap_daemon(cli).await {
        Ok(ctx) => ctx,
        Err(code) => return code,
    };

    if cli.seed_synthetic > 0 {
        let seeded = seed_synthetic_chats(&engine, cli.seed_synthetic);
        shutdown_and_unlock(&engine, lock).await;
        return match seeded {
            Ok(()) => ExitCode::SUCCESS,
            Err(err) => {
                tracing::error!(diagnostic = %err, "synthetic seed failed");
                ExitCode::FAILURE
            }
        };
    }
    if cli.health_check {
        let outcome = run_health_check_and_exit(&engine).await;
        shutdown_and_unlock(&engine, lock).await;
        return outcome;
    }
    run_resident_daemon(cli, lock, engine).await
}

async fn run_resident_daemon(
    cli: DaemonCli,
    lock: WriterLock,
    engine: Arc<InProcessEngine>,
) -> ExitCode {
    if let Err(err) = engine.reconcile_power_event(SystemPowerEvent::DidResume) {
        tracing::warn!(
            key = err.key.as_key(),
            "startup resume reconciliation failed"
        );
    }
    let shutdown_notify = Arc::new(Notify::new());
    #[cfg(windows)]
    let _win32_watcher = power_win32::Win32SuspendWatcher::register(engine.power_coordinator());
    #[cfg(windows)]
    let _win32_session =
        power_win32::Win32SessionShutdownWatcher::spawn(Arc::clone(&shutdown_notify));

    let power_task = spawn_power_event_task(Arc::clone(&engine));
    let endpoint = daemon_ipc_endpoint(&cli.data_dir);
    let apps = Arc::new(AttachedApps::default());
    let tray_active = Arc::new(AtomicBool::new(false));
    #[cfg(target_os = "linux")]
    let tray_stop = Arc::new(Notify::new());
    #[cfg(target_os = "linux")]
    let tray_task = tray_linux::spawn_linux_tray_task(
        Arc::clone(&engine),
        Arc::clone(&apps),
        Arc::clone(&shutdown_notify),
        Arc::clone(&tray_stop),
        Arc::clone(&tray_active),
    );
    let idle_task = spawn_idle_and_cron_task(
        Arc::clone(&engine),
        Arc::clone(&shutdown_notify),
        Arc::clone(&apps),
        cli.active_scoped,
        Arc::clone(&tray_active),
    );

    let (ipc_stop_tx, ipc_task) = spawn_ipc_server_task(
        Arc::clone(&engine),
        endpoint.clone(),
        apps,
        Arc::clone(&shutdown_notify),
    );

    tracing::info!(
        data_dir = %cli.data_dir.display(),
        endpoint = %endpoint,
        active_scoped = cli.active_scoped,
        "bistre-daemon ready"
    );

    tokio::select! {
        () = wait_for_os_shutdown_signal() => {
            tracing::info!("shutdown signal received; draining IPC, engine, and WAL");
        }
        () = shutdown_notify.notified() => {
            tracing::info!("graceful daemon shutdown requested");
        }
    }

    drain_and_shutdown_daemon(
        #[cfg(unix)]
        &endpoint,
        &engine,
        lock,
        ResidentTasks {
            ipc_stop_tx,
            ipc_task,
            idle_task,
            power_task,
            #[cfg(target_os = "linux")]
            tray_stop,
            #[cfg(target_os = "linux")]
            tray_task,
        },
    )
    .await;
    ExitCode::SUCCESS
}

struct ResidentTasks {
    ipc_stop_tx: watch::Sender<bool>,
    ipc_task: tokio::task::JoinHandle<()>,
    idle_task: tokio::task::JoinHandle<()>,
    power_task: tokio::task::JoinHandle<()>,
    #[cfg(target_os = "linux")]
    tray_stop: Arc<Notify>,
    #[cfg(target_os = "linux")]
    tray_task: tokio::task::JoinHandle<()>,
}

async fn drain_and_shutdown_daemon(
    #[cfg(unix)] endpoint: &str,
    engine: &InProcessEngine,
    lock: WriterLock,
    tasks: ResidentTasks,
) {
    // Signal listener stop and drain in-flight RPCs up to IPC_DRAIN_GRACE (never abort mid-RPC, `D5-5`).
    tasks.ipc_stop_tx.send_replace(true);
    if tokio::time::timeout(IPC_DRAIN_GRACE + Duration::from_secs(1), tasks.ipc_task)
        .await
        .is_err()
    {
        tracing::warn!("IPC server drain exceeded grace window");
    }

    #[cfg(target_os = "linux")]
    {
        tasks.tray_stop.notify_one();
        if tokio::time::timeout(Duration::from_secs(1), tasks.tray_task)
            .await
            .is_err()
        {
            tracing::warn!("Linux tray shutdown timed out");
        }
    }
    tasks.idle_task.abort();
    tasks.power_task.abort();
    #[cfg(unix)]
    ipc_server::remove_stale_socket(std::path::Path::new(endpoint));
    shutdown_and_unlock(engine, lock).await;
}

/// Checkpoints the engine, then releases the single-instance lock, logging (never hiding) a
/// failed checkpoint.
async fn shutdown_and_unlock(engine: &InProcessEngine, lock: WriterLock) {
    if let Err(err) = engine.shutdown().await {
        tracing::warn!(key = err.key.as_key(), "engine shutdown checkpoint failed");
    }
    drop(lock);
}

fn platform_power_backend() -> Arc<dyn PowerGuardBackend> {
    #[cfg(windows)]
    {
        power_win32::Win32PowerGuard::new()
    }
    #[cfg(target_os = "linux")]
    {
        power_linux::LinuxPowerGuard::new()
    }
    #[cfg(not(any(windows, target_os = "linux")))]
    {
        Arc::new(bistre_core::power::NoopPowerGuardBackend)
    }
}

fn default_data_dir() -> BistreResult<PathBuf> {
    let env_path = |key: &str| {
        std::env::var_os(key)
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
    };
    #[cfg(windows)]
    if let Some(dir) = env_path("LOCALAPPDATA")
        .map(|p| p.join("Bistre").join("data"))
        .or_else(|| env_path("USERPROFILE").map(|p| p.join("AppData\\Local\\Bistre\\data")))
    {
        return Ok(dir);
    }
    #[cfg(not(windows))]
    if let Some(dir) = env_path("XDG_DATA_HOME")
        .map(|p| p.join("bistre"))
        .or_else(|| env_path("HOME").map(|p| p.join(".local/share/bistre")))
    {
        return Ok(dir);
    }
    Err(BistreError::with_detail(
        DiagnosticKey::InvalidInput,
        "daemon_data_dir_unresolved",
    ))
}

#[cfg(test)]
mod housekeeping_tests {
    use super::*;

    /// The housekeeping never spins (a due job that cannot advance still waits a
    /// second) and sleeps at most until the next deadline cap.
    #[test]
    fn housekeeping_waits_within_its_bounds() {
        let hr = Duration::from_secs(3600);
        assert_eq!(housekeeping_wait(Duration::ZERO, false), MIN_SCHEDULE_SLEEP);
        assert_eq!(housekeeping_wait(hr, false), MAX_SCHEDULE_SLEEP);
        assert_eq!(
            housekeeping_wait(hr, true),
            MAX_SCHEDULE_SLEEP.min(IDLE_EXIT_GRACE)
        );
    }

    /// With the window closed, live work keeps the daemon running only while "keep running
    /// while a run is active" is on; a daemon that is not active-scoped never idles out.
    #[test]
    fn keep_alive_off_lets_a_closed_window_end_live_work() -> Result<(), Box<dyn std::error::Error>>
    {
        let dir = tempfile::tempdir()?;
        let engine = InProcessEngine::open(dir.path(), Some(bistre_core::VaultKey::generate()?))?;
        let storage = engine.storage();
        storage.upsert_cron_job(bistre_protocol::CronJobRecord {
            id: String::new(),
            name: "Nightly".to_owned(),
            workspace_id: "default".to_owned(),
            assistant_id: "default_assistant".to_owned(),
            schedule_expr: "0 3 * * *".to_owned(),
            prompt: "x".to_owned(),
            mode: ThreadMode::Act,
            unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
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
}
