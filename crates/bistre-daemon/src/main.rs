//! Resident Desktop Background Daemon for Bistre (ADR-0003, ADR-0013).
//!
//! Features:
//! - Survives Flutter window close while active agent runs or enabled cron jobs remain in flight,
//!   exiting cleanly once idle when launched in active-scoped mode (`--active-scoped`).
//! - Acquires run-scoped OS sleep inhibition (`Win32 PowerCreateRequest` on Windows; `systemd-logind`
//!   on Linux) and delivers OS suspend/resume notifications straight to `bistre-core`.
//! - Serves deterministic per-`data_dir` local IPC over Windows Named Pipe or Linux Unix Domain Socket
//!   with lossless `resume_after_cursor` event replay.

mod cli;
#[cfg(target_os = "linux")]
mod dbus_conn;
#[cfg(target_os = "linux")]
mod dbus_wire;
mod housekeeping;
mod ipc_server;
mod log_init;
#[cfg(any(target_os = "linux", test))]
mod power_linux;
#[cfg(any(windows, test))]
mod power_win32;
#[cfg(any(windows, test))]
mod shutdown_win32;
mod tray_config;
#[cfg(target_os = "linux")]
mod tray_linux;
#[cfg(target_os = "linux")]
mod tray_sni_dbus;

use std::path::Path;
use std::process::ExitCode;
use std::sync::Arc;
use std::time::{Duration, Instant};

use bistre_core::ipc_client::daemon_ipc_endpoint;
use bistre_core::power::PowerGuardBackend;
use bistre_core::task_spawn::{ErasedJoinHandle, spawn_blocking_erased, spawn_erased};
use bistre_core::{InProcessEngine, daemon_launch::WriterLock, daemon_serve::AttachedApps};
use bistre_crypto::containment::DaemonReadyNotifier;
use bistre_protocol::{BistreResult, SystemPowerEvent};
use cli::{DaemonCli, cli_fail, cli_out, parse_cli, seed_synthetic_chats};
use housekeeping::spawn_housekeeping_task;
use ipc_server::{IPC_DRAIN_GRACE, spawn_ipc_server_task, stop_running_daemon};
use tokio::sync::watch;
use tokio::task::JoinHandle;
use tokio::time::timeout;

/// Shared deadline-aware shutdown budget distinguishing urgent Windows session logoff
/// (`WM_ENDSESSION`, 4s) from normal `--stop` and OS signals.
#[derive(Debug, Clone, Copy)]
pub(crate) struct ShutdownBudget {
    deadline: Instant,
    wal_reserve: Duration,
}

#[cfg(any(windows, test))]
pub(crate) const WIN32_ENDSESSION_BUDGET: Duration = Duration::from_secs(4);
pub(crate) const NORMAL_WAL_RESERVE: Duration = Duration::from_secs(2);

impl ShutdownBudget {
    pub(crate) fn normal() -> Self {
        Self::with_total(IPC_DRAIN_GRACE + NORMAL_WAL_RESERVE, NORMAL_WAL_RESERVE)
    }
    #[cfg(any(windows, test))]
    pub(crate) fn urgent_windows_session() -> Self {
        Self::with_total(WIN32_ENDSESSION_BUDGET, NORMAL_WAL_RESERVE)
    }
    pub(crate) fn with_total(total: Duration, wal_reserve: Duration) -> Self {
        Self {
            deadline: Instant::now() + total,
            wal_reserve,
        }
    }
    pub(crate) fn remaining(self) -> Duration {
        self.deadline.saturating_duration_since(Instant::now())
    }
    pub(crate) fn ipc_drain_timeout(self) -> Duration {
        let left = self.remaining().saturating_sub(self.wal_reserve);
        left.min(IPC_DRAIN_GRACE)
    }
    pub(crate) fn ipc_task_timeout(self) -> Duration {
        let cap = self.remaining().saturating_sub(self.wal_reserve / 2);
        let pad = Duration::from_millis(250);
        self.ipc_drain_timeout().saturating_add(pad).min(cap)
    }
}

fn spawn_power_event_task(engine: Arc<InProcessEngine>) -> JoinHandle<()> {
    use tokio::sync::broadcast::error::RecvError;
    let mut power_rx = engine.power_coordinator().subscribe();
    spawn_erased(async move {
        loop {
            match power_rx.recv().await {
                Ok(evt) => {
                    let eng = Arc::clone(&engine);
                    let res = spawn_blocking_erased(move || eng.reconcile_power_event(evt)).await;
                    if !matches!(res, Ok(Ok(_))) {
                        tracing::warn!(?res, "power event failed");
                    }
                }
                Err(RecvError::Lagged(skipped)) => tracing::warn!(skipped, "power listener lagged"),
                Err(RecvError::Closed) => break,
            }
        }
    })
}

async fn bootstrap_daemon(data_dir: &Path) -> Result<(WriterLock, Arc<InProcessEngine>), ExitCode> {
    let dir_for_lock = data_dir.to_path_buf();
    let lock = spawn_blocking_erased(move || {
        let lock = match WriterLock::try_acquire(&dir_for_lock) {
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
        if let Err(err) = bistre_core::data_wipe::run_pending(&dir_for_lock) {
            tracing::error!(diagnostic = %err, "pending data wipe failed");
            return Err(ExitCode::FAILURE);
        }
        Ok(lock)
    })
    .await
    .map_err(|err| {
        tracing::error!(error = %err, "daemon bootstrap lock task failed");
        ExitCode::FAILURE
    })??;
    let vault_key = bistre_core::vault_key::resolve_vault_key(data_dir).await;
    let dir_for_open = data_dir.to_path_buf();
    let engine = spawn_blocking_erased(move || {
        InProcessEngine::open_with_power_guard(&dir_for_open, platform_power_backend(), vault_key)
    })
    .await
    .map_err(|err| {
        tracing::error!(error = %err, "engine bootstrap task failed");
        ExitCode::FAILURE
    })?
    .map_err(|err| {
        tracing::error!(diagnostic = %err, "engine bootstrap failed");
        ExitCode::FAILURE
    })?;
    engine.power_coordinator().set_daemon_connected(true);
    Ok((lock, engine))
}

async fn wait_for_os_shutdown_signal() {
    #[cfg(windows)]
    shutdown_win32::wait_for_windows_console_signal().await;
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};
        let wait_sig = |kind, name: &'static str| async move {
            match signal(kind) {
                Ok(mut s) => {
                    let ended = s.recv().await.is_none();
                    tracing::info!(ended, "{name} received");
                }
                Err(err) => {
                    tracing::warn!(error = %err, "failed to install {name} handler");
                    std::future::pending::<()>().await;
                }
            }
        };
        tokio::select! {
            () = wait_sig(SignalKind::terminate(), "SIGTERM") => {}
            () = wait_sig(SignalKind::interrupt(), "SIGINT") => {}
        }
    }
}

// `(worker_threads, max_blocking_threads, blocking_keep_alive)`: 2 workers, capped blocking pool,
// and 2 s idle reclaim so startup bursts exit before 10 s idle.
const DAEMON_RUNTIME_LIMITS: (usize, usize, Duration) = (2, 8, Duration::from_secs(2));
// Match Android's proven 1 MiB stack cap for InProcessEngine + SQLite instead of Linux's 2 MiB default.
const DAEMON_THREAD_STACK_BYTES: usize = 1024 * 1024;

fn build_daemon_runtime() -> std::io::Result<tokio::runtime::Runtime> {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(DAEMON_RUNTIME_LIMITS.0)
        .max_blocking_threads(DAEMON_RUNTIME_LIMITS.1)
        .thread_keep_alive(DAEMON_RUNTIME_LIMITS.2)
        .thread_stack_size(DAEMON_THREAD_STACK_BYTES)
        .thread_name("bistre-daemon-rt")
        .enable_all()
        .build()
}

fn main() -> ExitCode {
    match build_daemon_runtime() {
        Ok(rt) => match rt.block_on(run_main()) {
            Ok(code) | Err(code) => code,
        },
        Err(err) => cli_fail(&format!("error: runtime init failed ({err})"), 1),
    }
}

async fn run_main() -> Result<ExitCode, ExitCode> {
    bistre_core::install_redacted_panic_hook();
    let mut cli = parse_cli()?;
    let ready_notifier = cli.take_ready_notifier();
    log_init::init_stderr_tracing(bistre_protocol::rust_log_level_from_env());
    if cli.stop {
        drop(ready_notifier);
        return Ok(stop_running_daemon(&cli.data_dir).await);
    }
    let (lock, engine) = bootstrap_daemon(&cli.data_dir).await?;
    if cli.seed_synthetic > 0 {
        drop(ready_notifier);
        let (eng, count) = (Arc::clone(&engine), cli.seed_synthetic);
        let seeded = spawn_blocking_erased(move || seed_synthetic_chats(&eng, count)).await;
        shutdown_unlock(&engine, lock).await;
        if matches!(seeded, Ok(Ok(()))) {
            return Ok(ExitCode::SUCCESS);
        }
        tracing::error!("synthetic seed failed");
        return Ok(ExitCode::FAILURE);
    }
    if cli.health_check {
        drop(ready_notifier);
        let outcome = match engine.health().await {
            Ok(snap) => serde_json::to_string(&snap).map_or(ExitCode::SUCCESS, |j| cli_out(&j)),
            Err(err) => {
                tracing::error!(diagnostic = %err, "health check failed");
                ExitCode::FAILURE
            }
        };
        shutdown_unlock(&engine, lock).await;
        return Ok(outcome);
    }
    Ok(run_resident(cli, lock, engine, ready_notifier).await)
}

async fn spawn_resident_tasks(
    cli: &DaemonCli,
    engine: &Arc<InProcessEngine>,
    endpoint: &str,
    shutdown_tx: &Arc<watch::Sender<bool>>,
    mut ready_notifier: DaemonReadyNotifier,
) -> Result<ResidentTasks, ExitCode> {
    let apps = Arc::new(AttachedApps::default());
    // Bind local IPC FIRST so cold-starting apps connect immediately before background tasks run.
    let (ipc_stop_tx, ipc_ready_rx, ipc_task) = spawn_ipc_server_task(
        Arc::clone(engine),
        endpoint.to_owned(),
        Arc::clone(&apps),
        Arc::clone(shutdown_tx),
    );
    if ipc_ready_rx.await.is_err() {
        tracing::error!(outcome = ?ipc_task.await, "IPC listener failed before readiness");
        return Err(ExitCode::FAILURE);
    }
    ready_notifier.notify();
    let (eng_resume, pid_path) = (Arc::clone(engine), cli.data_dir.join("daemon.pid"));
    drop(spawn_blocking_erased(move || {
        if let Err(err) = eng_resume.reconcile_power_event(SystemPowerEvent::DidResume) {
            tracing::warn!(key = err.key.as_key(), "startup resume failed");
        }
        let pid = std::process::id().to_string();
        if let Err(err) = bistre_protocol::atomic_write_bytes_private(&pid_path, pid.as_bytes()) {
            tracing::debug!(error = %err, "writing daemon.pid skipped");
        }
    }));
    let power_task = spawn_power_event_task(Arc::clone(engine));
    let (tray_active_tx, tray_active_rx) = watch::channel(false);
    #[cfg(target_os = "linux")]
    let tray_task = tray_linux::spawn_linux_tray_task(
        bistre_core::ipc_client::data_dir_instance_key(&cli.data_dir),
        Arc::clone(engine),
        Arc::clone(&apps),
        Arc::clone(shutdown_tx),
        shutdown_tx.subscribe(),
        Arc::new(tray_active_tx),
    );
    #[cfg(not(target_os = "linux"))]
    drop(tray_active_tx);
    let idle_task = spawn_housekeeping_task(
        Arc::clone(engine),
        cli.data_dir.clone(),
        Arc::clone(shutdown_tx),
        apps,
        cli.active_scoped,
        tray_active_rx,
    );
    #[cfg(target_os = "linux")]
    let sleep_task =
        power_linux::spawn_linux_sleep_watcher(engine.power_coordinator(), shutdown_tx.subscribe());
    Ok(ResidentTasks {
        ipc_stop_tx,
        ipc_task,
        idle_task,
        power_task,
        #[cfg(unix)]
        endpoint: endpoint.to_owned(),
        #[cfg(target_os = "linux")]
        linux_tasks: [
            ("Linux tray", tray_task),
            ("Linux sleep watcher", sleep_task),
        ],
    })
}

async fn run_resident(
    cli: DaemonCli,
    lock: WriterLock,
    engine: Arc<InProcessEngine>,
    ready_notifier: DaemonReadyNotifier,
) -> ExitCode {
    let (shutdown_tx, mut shutdown_rx) = watch::channel(false);
    let shutdown_tx = Arc::new(shutdown_tx);
    let endpoint = daemon_ipc_endpoint(&cli.data_dir);
    let Ok(tasks) =
        spawn_resident_tasks(&cli, &engine, &endpoint, &shutdown_tx, ready_notifier).await
    else {
        shutdown_unlock(&engine, lock).await;
        return ExitCode::FAILURE;
    };
    #[cfg(windows)]
    let _win32_watcher = power_win32::Win32SuspendWatcher::register(engine.power_coordinator());
    #[cfg(windows)]
    let (drain_done_tx, drain_done_rx) = std::sync::mpsc::sync_channel::<()>(1);
    #[cfg(windows)]
    let (urgent_budget_tx, urgent_budget_rx) = watch::channel::<Option<ShutdownBudget>>(None);
    #[cfg(windows)]
    let _win32_session = power_win32::Win32SessionShutdownWatcher::spawn(
        Arc::clone(&shutdown_tx),
        urgent_budget_tx,
        drain_done_rx,
    );

    tracing::info!(data_dir = %cli.data_dir.display(), %endpoint, active_scoped = cli.active_scoped, "bistre-daemon ready");

    tokio::select! {
        () = wait_for_os_shutdown_signal() => tracing::info!("shutdown signal received"),
        res = shutdown_rx.wait_for(|&stopped| stopped) =>
            tracing::info!(closed = res.is_err(), "graceful daemon shutdown requested"),
    }

    shutdown_tx.send_replace(true);
    #[cfg(windows)]
    let budget = urgent_budget_rx
        .borrow()
        .unwrap_or_else(ShutdownBudget::normal);
    #[cfg(not(windows))]
    let budget = ShutdownBudget::normal();

    let exit_code = drain_daemon(tasks, &engine, lock, budget).await;
    #[cfg(windows)]
    if drain_done_tx.try_send(()).is_err() {
        tracing::debug!("win32 session watcher already exited before drain ack");
    }
    exit_code
}

struct ResidentTasks {
    ipc_stop_tx: watch::Sender<Option<ShutdownBudget>>,
    ipc_task: ErasedJoinHandle<BistreResult<()>>,
    idle_task: JoinHandle<()>,
    power_task: JoinHandle<()>,
    #[cfg(unix)]
    endpoint: String,
    #[cfg(target_os = "linux")]
    linux_tasks: [(&'static str, JoinHandle<()>); 2],
}

async fn drain_daemon(
    tasks: ResidentTasks,
    engine: &InProcessEngine,
    lock: WriterLock,
    budget: ShutdownBudget,
) -> ExitCode {
    // Signal listener to stop and drain in-flight RPCs within the active shutdown budget (`D5-5`).
    tasks.ipc_stop_tx.send_replace(Some(budget));
    let mut exit_code = ExitCode::SUCCESS;
    match timeout(budget.ipc_task_timeout(), tasks.ipc_task).await {
        Ok(Ok(Ok(()))) => {}
        Ok(failed) => {
            tracing::error!(?failed, "IPC server terminated with error");
            exit_code = ExitCode::FAILURE;
        }
        Err(_) => tracing::warn!("IPC server drain exceeded shutdown budget"),
    }

    #[cfg(target_os = "linux")]
    for (label, task) in tasks.linux_tasks {
        if timeout(Duration::from_secs(1), task).await.is_err() {
            tracing::warn!("{label} timed out");
        }
    }
    tasks.idle_task.abort();
    tasks.power_task.abort();
    #[cfg(unix)]
    {
        let ep = tasks.endpoint;
        if let Err(err) =
            spawn_blocking_erased(move || ipc_server::remove_stale_socket(Path::new(&ep))).await
        {
            tracing::warn!(error = %err, "stale socket cleanup task failed");
        }
    }
    shutdown_unlock(engine, lock).await;
    exit_code
}

async fn shutdown_unlock(engine: &InProcessEngine, _lock: WriterLock) {
    if let Err(err) = engine.shutdown().await {
        tracing::warn!(key = err.key.as_key(), "engine shutdown checkpoint failed");
    }
}

fn platform_power_backend() -> Arc<dyn PowerGuardBackend> {
    #[cfg(windows)]
    return power_win32::Win32PowerGuard::new();
    #[cfg(target_os = "linux")]
    power_linux::LinuxPowerGuard::new()
}

#[cfg(target_os = "linux")]
pub(crate) use ipc_server::race_stop;

#[cfg(test)]
mod tests {
    use std::path::PathBuf;

    use super::*;

    fn count_prod_sloc(source: &str) -> usize {
        let mut sloc = 0usize;
        for line in source.lines() {
            let trimmed = line.trim();
            if trimmed.starts_with("#[cfg(test)]") {
                break;
            }
            if trimmed.is_empty() || trimmed.starts_with("//") {
                continue;
            }
            sloc += 1;
        }
        sloc
    }

    fn collect_rs_files(dir: &Path, out: &mut Vec<PathBuf>) -> std::io::Result<()> {
        for entry in std::fs::read_dir(dir)? {
            let entry = entry?;
            let path = entry.path();
            if entry.file_type()?.is_dir() {
                collect_rs_files(&path, out)?;
            } else if path
                .extension()
                .is_some_and(|ext| ext.eq_ignore_ascii_case("rs"))
            {
                out.push(path);
            }
        }
        Ok(())
    }

    #[test]
    fn daemon_runtime_bounds_workers_blocking_pool() -> std::io::Result<()> {
        assert_eq!(DAEMON_RUNTIME_LIMITS, (2, 8, Duration::from_secs(2)));
        let rt = build_daemon_runtime()?;
        let val = rt.block_on(async { spawn_blocking_erased(|| 42_u32).await });
        assert!(matches!(val, Ok(42)));
        Ok(())
    }

    #[test]
    fn bistre_daemon_prod_files_stay_within_sloc_budget() -> Result<(), Box<dyn std::error::Error>>
    {
        const MIN_PROD_SLOC: usize = 30;
        const MAX_PROD_SLOC: usize = 450;

        let src_root = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
        let mut files = Vec::new();
        collect_rs_files(&src_root, &mut files)?;
        files.sort();

        let mut checked = 0usize;
        let mut violations = Vec::new();
        for path in files {
            let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            if name == "tests.rs" || name.ends_with("_tests.rs") {
                continue;
            }
            let rel = path
                .strip_prefix(&src_root)?
                .to_string_lossy()
                .replace('\\', "/");
            let source = std::fs::read_to_string(&path)?;
            let sloc = count_prod_sloc(&source);
            checked += 1;
            if sloc > MAX_PROD_SLOC {
                violations.push(format!("{rel}: {sloc} prod SLOC (max {MAX_PROD_SLOC})"));
            } else if name != "mod.rs" && sloc < MIN_PROD_SLOC {
                violations.push(format!("{rel}: {sloc} prod SLOC (min {MIN_PROD_SLOC})"));
            }
        }

        assert!(
            checked >= 15,
            "expected at least 15 production files under {}, found {checked}",
            src_root.display()
        );
        assert!(
            violations.is_empty(),
            "bistre-daemon SLOC budget violations: {}",
            violations.join("; ")
        );
        Ok(())
    }
}
