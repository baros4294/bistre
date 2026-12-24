//! Resident Desktop Background Daemon for Bistre (ADR-0003, ADR-0013).
//!
//! Features:
//! - Survives Flutter window close while active agent runs or enabled cron jobs remain in flight,
//!   exiting cleanly once idle when launched in active-scoped mode (`--active-scoped`).
//! - Acquires run-scoped OS sleep inhibition (`Win32 PowerCreateRequest` on Windows; `systemd-logind`
//!   on Linux) and delivers OS suspend/resume notifications straight to `bistre-core`.
//! - Serves deterministic per-`data_dir` local IPC over Windows Named Pipe or Linux Unix Domain Socket
//!   with lossless `resume_after_cursor` event replay.

#[cfg(target_os = "linux")]
mod hotkey_linux;
#[cfg(any(target_os = "linux", test))]
mod hotkey_spec;
#[cfg(any(target_os = "linux", test))]
mod hotkey_x11;
mod housekeeping;
mod ipc_server;
#[cfg(any(target_os = "linux", test))]
mod power_linux;
#[cfg(any(windows, test))]
mod power_win32;
#[cfg(any(windows, test))]
mod shutdown_win32;
mod tray_config;
#[cfg(target_os = "linux")]
mod tray_linux;

use std::path::PathBuf;
use std::process::ExitCode;
use std::sync::Arc;
use std::time::Duration;

use bistre_core::InProcessEngine;
use bistre_core::daemon_launch::WriterLock;
use bistre_core::daemon_serve::AttachedApps;
use bistre_core::ipc_client::{canonical_data_dir, daemon_ipc_endpoint};
use bistre_core::power::PowerGuardBackend;
use bistre_protocol::{BistreResult, NodeRole, SystemPowerEvent, ThreadMode, ensure_private_dir};
use housekeeping::{default_data_dir, spawn_housekeeping_task};
use ipc_server::{IPC_DRAIN_GRACE, spawn_ipc_server_task, stop_running_daemon};
use tokio::sync::watch;

#[derive(Default)]
struct DaemonCli {
    data_dir: PathBuf,
    health_check: bool,
    active_scoped: bool,
    /// `--stop`: send an authenticated local IPC `daemon_shutdown` RPC and wait for clean exit (`D5-5`).
    stop: bool,
    /// `--seed-synthetic N`: seed N synthetic chats for `just perf` (temp data dirs only).
    seed_synthetic: u32,
}

/// Shared deadline-aware shutdown budget distinguishing urgent Windows session logoff
/// (`WM_ENDSESSION`, 4s) from normal `--stop` and OS signals.
#[derive(Debug, Clone, Copy)]
pub(crate) struct ShutdownBudget {
    deadline: std::time::Instant,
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
            deadline: std::time::Instant::now() + total,
            wal_reserve,
        }
    }
    pub(crate) fn remaining(self) -> Duration {
        self.deadline
            .saturating_duration_since(std::time::Instant::now())
    }
    pub(crate) fn ipc_drain_timeout(self) -> Duration {
        self.remaining()
            .saturating_sub(self.wal_reserve)
            .min(IPC_DRAIN_GRACE)
    }
    pub(crate) fn ipc_task_timeout(self) -> Duration {
        let cap = self.remaining().saturating_sub(self.wal_reserve / 2);
        self.ipc_drain_timeout()
            .saturating_add(Duration::from_millis(250))
            .min(cap)
    }
}

const CLI_HELP: &str = " - resident background engine for Bistre\n\nUsage: bistre-daemon [OPTIONS]\n\nOptions:\n  --data-dir <PATH>       Override daemon data directory\n  --active-scoped         Exit once idle with no active runs or cron jobs\n  --health-check          Print JSON health snapshot and exit\n  --stop                  Request graceful shutdown of a running daemon\n  --seed-synthetic <N>    Seed up to 1000 synthetic chats (perf harness)\n  -V, --version           Print version and exit\n  -h, --help              Print this help and exit\n\nEnv: RUST_LOG (log filter), BISTRE_DATA_DIR / LOCALAPPDATA / XDG_DATA_HOME (default data dir)\nExample: bistre-daemon --health-check --data-dir /tmp/bistre-data";

#[expect(clippy::print_stdout, reason = "CLI help, version, and health.")]
fn cli_out(text: &str) -> ExitCode {
    println!("{text}");
    ExitCode::SUCCESS
}

#[expect(clippy::print_stderr, reason = "CLI argument and startup errors.")]
fn cli_fail(text: &str, code: u8) -> ExitCode {
    eprintln!("{text}");
    ExitCode::from(code)
}

fn parse_cli() -> Result<DaemonCli, ExitCode> {
    let ver = env!("CARGO_PKG_VERSION");
    let (mut cli, mut data_dir) = (DaemonCli::default(), None);
    let mut args = std::env::args_os().skip(1);
    while let Some(arg) = args.next() {
        match arg.to_str() {
            Some("-h" | "--help") => {
                return Err(cli_out(&format!("bistre-daemon {ver}{CLI_HELP}")));
            }
            Some("-V" | "--version") => return Err(cli_out(&format!("bistre-daemon {ver}"))),
            Some("--health-check") => cli.health_check = true,
            Some("--active-scoped") => cli.active_scoped = true,
            Some("--stop") => cli.stop = true,
            Some("--seed-synthetic") => {
                if let Some(Ok(s)) = args.next().map(std::ffi::OsString::into_string)
                    && let Ok(n) = s.parse::<u32>()
                {
                    cli.seed_synthetic = n.min(1000);
                }
            }
            Some("--data-dir") => data_dir = args.next().map(PathBuf::from),
            _ => {
                let msg = format!(
                    "error: unknown option '{}'\nRun 'bistre-daemon --help' for usage.",
                    arg.to_string_lossy()
                );
                return Err(cli_fail(&msg, 2));
            }
        }
    }
    let dir = match data_dir {
        Some(dir) => dir,
        None => default_data_dir()
            .map_err(|err| cli_fail(&format!("error: data directory unresolved ({err})"), 1))?,
    };
    cli.data_dir = canonical_data_dir(&dir);
    Ok(cli)
}

fn seed_synthetic_chats(engine: &InProcessEngine, count: u32) -> BistreResult<()> {
    let storage = engine.storage();
    for i in 0..count {
        let title = format!("Synthetic chat {i:03}");
        let tid = storage
            .create_thread(None, &title, ThreadMode::Act, None, None)?
            .id;
        let mut parent = None;
        for turn in 0..6_u32 {
            let (role, body) = if turn % 2 == 0 {
                let q = format!("Question {turn} for chat {i}: how should we keep the WAL small?");
                (NodeRole::User, q)
            } else {
                let a = format!(
                    "Answer {turn} for chat {i}.\n\n```rust\nfn checkpoint() -> u32 {{ {turn} }}\n```\n"
                );
                (NodeRole::Assistant, a)
            };
            let node = storage.append_node(tid.clone(), parent, role, body, None)?;
            parent = Some(node.id);
        }
    }
    Ok(())
}

fn spawn_power_event_task(engine: Arc<InProcessEngine>) -> tokio::task::JoinHandle<()> {
    use tokio::sync::broadcast::error::RecvError;
    let mut power_rx = engine.power_coordinator().subscribe();
    tokio::spawn(async move {
        loop {
            match power_rx.recv().await {
                Ok(evt) => {
                    let eng = Arc::clone(&engine);
                    let res =
                        tokio::task::spawn_blocking(move || eng.reconcile_power_event(evt)).await;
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

async fn bootstrap_daemon(
    cli: DaemonCli,
) -> Result<(DaemonCli, WriterLock, Arc<InProcessEngine>), ExitCode> {
    ensure_private_dir(&cli.data_dir).map_err(|err| {
        tracing::error!(error = %err, "failed to create daemon data directory");
        ExitCode::FAILURE
    })?;
    // Step 1: Run any pending data wipe under WriterLock BEFORE resolving or creating any vault
    // key, then release WriterLock so a slow or stalled Secret Service never holds `daemon.lock`.
    if let Err(err) = bistre_core::daemon_launch::run_pending_wipe_under_lock(&cli.data_dir).await {
        tracing::error!(diagnostic = %err, "pending data wipe failed");
        return Err(ExitCode::from(
            u8::from(err.key == bistre_protocol::DiagnosticKey::RuntimeAlreadyRunning) + 1,
        ));
    }

    // Step 2: Fast non-interactive vault key check without holding WriterLock.
    let vault_key = bistre_core::vault_key::resolve_vault_key(&cli.data_dir).await;

    // Step 3: Re-acquire WriterLock and open the engine.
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
    let engine =
        InProcessEngine::open_with_power_guard(&cli.data_dir, platform_power_backend(), vault_key)
            .map_err(|err| {
                tracing::error!(diagnostic = %err, "engine bootstrap failed");
                ExitCode::FAILURE
            })?;
    engine.power_coordinator().set_daemon_connected(true);
    if let Err(err) = bistre_protocol::atomic_write_bytes_private(
        &cli.data_dir.join("daemon.pid"),
        std::process::id().to_string().as_bytes(),
    ) {
        tracing::debug!(error = %err, "writing daemon.pid skipped");
    }
    Ok((cli, lock, engine))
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
    #[cfg(not(any(windows, unix)))]
    if tokio::signal::ctrl_c().await.is_err() {
        tracing::warn!("ctrl_c handler unavailable");
    }
}

// Two workers: enough for IPC plus one run, and far less idle RSS than one per core.
#[tokio::main(flavor = "multi_thread", worker_threads = 2)]
async fn main() -> ExitCode {
    bistre_core::install_redacted_panic_hook();
    let cli = match parse_cli() {
        Ok(cli) => cli,
        Err(code) => return code,
    };
    tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::from_default_env())
        .with_target(false)
        .init();
    if cli.stop {
        return stop_running_daemon(&cli.data_dir).await;
    }
    let (cli, lock, engine) = match bootstrap_daemon(cli).await {
        Ok(ctx) => ctx,
        Err(code) => return code,
    };

    if cli.seed_synthetic > 0 {
        let (eng, count) = (Arc::clone(&engine), cli.seed_synthetic);
        let seeded = tokio::task::spawn_blocking(move || seed_synthetic_chats(&eng, count)).await;
        shutdown_and_unlock(&engine, lock).await;
        if matches!(seeded, Ok(Ok(()))) {
            return ExitCode::SUCCESS;
        }
        tracing::error!("synthetic seed failed");
        return ExitCode::FAILURE;
    }
    if cli.health_check {
        let outcome = match engine.health().await {
            Ok(snap) => serde_json::to_string(&snap).map_or(ExitCode::SUCCESS, |j| cli_out(&j)),
            Err(err) => {
                tracing::error!(diagnostic = %err, "health check failed");
                ExitCode::FAILURE
            }
        };
        shutdown_and_unlock(&engine, lock).await;
        return outcome;
    }
    run_resident_daemon(cli, lock, engine).await
}

async fn spawn_resident_tasks(
    cli: &DaemonCli,
    engine: &Arc<InProcessEngine>,
    endpoint: &str,
    shutdown_tx: &Arc<watch::Sender<bool>>,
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
        let outcome = ipc_task.await;
        tracing::error!(?outcome, "IPC listener failed before signaling readiness");
        return Err(ExitCode::FAILURE);
    }
    let eng_resume = Arc::clone(engine);
    drop(tokio::task::spawn_blocking(move || {
        if let Err(err) = eng_resume.reconcile_power_event(SystemPowerEvent::DidResume) {
            tracing::warn!(key = err.key.as_key(), "startup resume failed");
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
    #[cfg(target_os = "linux")]
    let hotkey_task = hotkey_linux::spawn_linux_hotkey_task(
        Arc::clone(engine),
        Arc::clone(&apps),
        shutdown_tx.subscribe(),
    );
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
        #[cfg(target_os = "linux")]
        linux_tasks: [
            ("Linux tray", tray_task),
            ("Linux global hotkey", hotkey_task),
            ("Linux sleep watcher", sleep_task),
        ],
    })
}

async fn run_resident_daemon(
    cli: DaemonCli,
    lock: WriterLock,
    engine: Arc<InProcessEngine>,
) -> ExitCode {
    let (shutdown_tx, mut shutdown_rx) = watch::channel(false);
    let shutdown_tx = Arc::new(shutdown_tx);
    let endpoint = daemon_ipc_endpoint(&cli.data_dir);
    let Ok(tasks) = spawn_resident_tasks(&cli, &engine, &endpoint, &shutdown_tx).await else {
        shutdown_and_unlock(&engine, lock).await;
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
        () = wait_for_os_shutdown_signal() => {
            tracing::info!("shutdown signal received; draining IPC, engine, and WAL");
        }
        res = shutdown_rx.wait_for(|&stopped| stopped) => {
            tracing::info!(closed = res.is_err(), "graceful daemon shutdown requested");
        }
    }

    shutdown_tx.send_replace(true);
    #[cfg(windows)]
    let budget = urgent_budget_rx
        .borrow()
        .unwrap_or_else(ShutdownBudget::normal);
    #[cfg(not(windows))]
    let budget = ShutdownBudget::normal();

    let exit_code = drain_and_shutdown_daemon(
        #[cfg(unix)]
        &endpoint,
        &engine,
        lock,
        tasks,
        budget,
    )
    .await;
    #[cfg(windows)]
    if drain_done_tx.try_send(()).is_err() {
        tracing::debug!("win32 session watcher already exited before drain ack");
    }
    exit_code
}

struct ResidentTasks {
    ipc_stop_tx: watch::Sender<Option<ShutdownBudget>>,
    ipc_task: tokio::task::JoinHandle<BistreResult<()>>,
    idle_task: tokio::task::JoinHandle<()>,
    power_task: tokio::task::JoinHandle<()>,
    #[cfg(target_os = "linux")]
    linux_tasks: [(&'static str, tokio::task::JoinHandle<()>); 3],
}

async fn drain_and_shutdown_daemon(
    #[cfg(unix)] endpoint: &str,
    engine: &InProcessEngine,
    lock: WriterLock,
    tasks: ResidentTasks,
    budget: ShutdownBudget,
) -> ExitCode {
    // Signal listener to stop and drain in-flight RPCs within the active shutdown budget (`D5-5`).
    tasks.ipc_stop_tx.send_replace(Some(budget));
    let mut exit_code = ExitCode::SUCCESS;
    match tokio::time::timeout(budget.ipc_task_timeout(), tasks.ipc_task).await {
        Ok(Ok(Ok(()))) => {}
        Ok(failed) => {
            tracing::error!(?failed, "IPC server terminated with error");
            exit_code = ExitCode::FAILURE;
        }
        Err(_) => tracing::warn!("IPC server drain exceeded shutdown budget"),
    }

    #[cfg(target_os = "linux")]
    for (label, task) in tasks.linux_tasks {
        if tokio::time::timeout(Duration::from_secs(1), task)
            .await
            .is_err()
        {
            tracing::warn!("{label} shutdown timed out");
        }
    }
    tasks.idle_task.abort();
    tasks.power_task.abort();
    #[cfg(unix)]
    ipc_server::remove_stale_socket(std::path::Path::new(endpoint));
    shutdown_and_unlock(engine, lock).await;
    exit_code
}

async fn shutdown_and_unlock(engine: &InProcessEngine, _lock: WriterLock) {
    if let Err(err) = engine.shutdown().await {
        tracing::warn!(key = err.key.as_key(), "engine shutdown checkpoint failed");
    }
}

fn platform_power_backend() -> Arc<dyn PowerGuardBackend> {
    #[cfg(windows)]
    return power_win32::Win32PowerGuard::new();
    #[cfg(target_os = "linux")]
    return power_linux::LinuxPowerGuard::new();
    #[cfg(not(any(windows, target_os = "linux")))]
    Arc::new(bistre_core::power::NoopPowerGuardBackend)
}

#[cfg(target_os = "linux")]
pub(crate) use ipc_server::race_stop;
