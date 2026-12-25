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

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::Arc;
use std::time::{Duration, Instant};

use bistre_core::ipc_client::{canonical_data_dir, daemon_ipc_endpoint};
use bistre_core::power::PowerGuardBackend;
use bistre_core::{InProcessEngine, daemon_launch::WriterLock, daemon_serve::AttachedApps};
use bistre_protocol::{BistreResult, NodeRole, SystemPowerEvent, ThreadMode, ensure_private_dir};
use housekeeping::{default_data_dir, spawn_housekeeping_task};
use ipc_server::{IPC_DRAIN_GRACE, spawn_ipc_server_task, stop_running_daemon};
use tokio::sync::watch;
use tokio::task::{JoinHandle, spawn_blocking};
use tokio::time::timeout;

#[derive(Debug, Default, PartialEq, Eq)]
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

#[derive(Debug, PartialEq, Eq)]
enum CliOutcome {
    Run(DaemonCli),
    ExitOk(String),
}

fn bad_arg(flag: &str, raw: &OsString) -> String {
    format!("invalid value '{}' for '{flag}'", raw.to_string_lossy())
}

fn parse_data_dir(val: Option<OsString>) -> Result<PathBuf, String> {
    let raw = val.ok_or("option '--data-dir' requires a path value")?;
    let b = raw.as_encoded_bytes();
    let blank =
        raw.to_str().is_some_and(|s| s.trim().is_empty()) || b.iter().all(u8::is_ascii_whitespace);
    if blank || b.first() == Some(&b'-') {
        return Err(bad_arg("--data-dir", &raw));
    }
    Ok(PathBuf::from(raw))
}

fn parse_seed_count(val: Option<OsString>) -> Result<u32, String> {
    let raw = val.ok_or("option '--seed-synthetic' requires a count")?;
    match raw.to_str().filter(|s| !s.starts_with('-')).map(str::parse) {
        Some(Ok(n)) if n > 0 => Ok(u32::min(n, 1000)),
        _ => Err(bad_arg("--seed-synthetic", &raw)),
    }
}

fn parse_cli_args(args: impl IntoIterator<Item = OsString>) -> Result<CliOutcome, String> {
    use CliOutcome::{ExitOk, Run};
    let ver = env!("CARGO_PKG_VERSION");
    let (mut cli, mut args) = (DaemonCli::default(), args.into_iter());
    while let Some(arg) = args.next() {
        match arg.to_str() {
            Some("-h" | "--help") => return Ok(ExitOk(format!("bistre-daemon {ver}{CLI_HELP}"))),
            Some("-V" | "--version") => return Ok(ExitOk(format!("bistre-daemon {ver}"))),
            Some("--health-check") => cli.health_check = true,
            Some("--active-scoped") => cli.active_scoped = true,
            Some("--stop") => cli.stop = true,
            Some("--seed-synthetic") => cli.seed_synthetic = parse_seed_count(args.next())?,
            Some("--data-dir") => cli.data_dir = parse_data_dir(args.next())?,
            _ => return Err(format!("unknown option '{}'", arg.to_string_lossy())),
        }
    }
    Ok(Run(cli))
}

fn parse_cli() -> Result<DaemonCli, ExitCode> {
    let mut cli = match parse_cli_args(std::env::args_os().skip(1)) {
        Ok(CliOutcome::Run(cli)) => cli,
        Ok(CliOutcome::ExitOk(text)) => return Err(cli_out(&text)),
        Err(msg) => {
            let text = format!("error: {msg}\nRun 'bistre-daemon --help' for usage.");
            return Err(cli_fail(&text, 2));
        }
    };
    if cli.data_dir.as_os_str().is_empty() {
        cli.data_dir = default_data_dir()
            .map_err(|err| cli_fail(&format!("error: data directory unresolved ({err})"), 1))?;
    }
    cli.data_dir = canonical_data_dir(&cli.data_dir);
    Ok(cli)
}

fn seed_synthetic_chats(engine: &InProcessEngine, count: u32) -> BistreResult<()> {
    let db = engine.storage();
    for i in 0..count {
        let title = format!("Synthetic chat {i:03}");
        let tid = db
            .create_thread(None, &title, ThreadMode::Act, None, None)?
            .id;
        let mut parent = None;
        for turn in 0..6_u32 {
            let (role, body) = if turn.is_multiple_of(2) {
                let q = format!("Question {turn} for chat {i}: keep WAL small?");
                (NodeRole::User, q)
            } else {
                let a = format!(
                    "Answer {turn} for chat {i}.\n\n```rust\nfn checkpoint() -> u32 {{ {turn} }}\n```\n"
                );
                (NodeRole::Assistant, a)
            };
            parent = Some(db.append_node(tid.clone(), parent, role, body, None)?.id);
        }
    }
    Ok(())
}

fn spawn_power_event_task(engine: Arc<InProcessEngine>) -> JoinHandle<()> {
    use tokio::sync::broadcast::error::RecvError;
    let mut power_rx = engine.power_coordinator().subscribe();
    tokio::spawn(async move {
        loop {
            match power_rx.recv().await {
                Ok(evt) => {
                    let eng = Arc::clone(&engine);
                    let res = spawn_blocking(move || eng.reconcile_power_event(evt)).await;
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
    ensure_private_dir(data_dir).map_err(|err| {
        tracing::error!(error = %err, "failed to create daemon data directory");
        ExitCode::FAILURE
    })?;
    // Step 1: Run any pending data wipe under WriterLock BEFORE resolving or creating any vault
    // key, then release WriterLock so a slow or stalled Secret Service never holds `daemon.lock`.
    if let Err(err) = bistre_core::daemon_launch::run_pending_wipe_under_lock(data_dir).await {
        tracing::error!(diagnostic = %err, "pending data wipe failed");
        let busy = err.key == bistre_protocol::DiagnosticKey::RuntimeAlreadyRunning;
        return Err(ExitCode::from(u8::from(busy) + 1));
    }

    // Step 2: Fast non-interactive vault key check without holding WriterLock.
    let vault_key = bistre_core::vault_key::resolve_vault_key(data_dir).await;

    // Step 3: Re-acquire WriterLock and open the engine.
    let lock = match WriterLock::try_acquire(data_dir) {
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
        InProcessEngine::open_with_power_guard(data_dir, platform_power_backend(), vault_key)
            .map_err(|err| {
                tracing::error!(diagnostic = %err, "engine bootstrap failed");
                ExitCode::FAILURE
            })?;
    engine.power_coordinator().set_daemon_connected(true);
    let pid = std::process::id().to_string();
    let pid_path = data_dir.join("daemon.pid");
    if let Err(err) = bistre_protocol::atomic_write_bytes_private(&pid_path, pid.as_bytes()) {
        tracing::debug!(error = %err, "writing daemon.pid skipped");
    }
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

fn build_daemon_runtime() -> std::io::Result<tokio::runtime::Runtime> {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(DAEMON_RUNTIME_LIMITS.0)
        .max_blocking_threads(DAEMON_RUNTIME_LIMITS.1)
        .thread_keep_alive(DAEMON_RUNTIME_LIMITS.2)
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
    let cli = parse_cli()?;
    tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::from_default_env())
        .with_target(false)
        .init();
    if cli.stop {
        return Ok(stop_running_daemon(&cli.data_dir).await);
    }
    let (lock, engine) = bootstrap_daemon(&cli.data_dir).await?;
    if cli.seed_synthetic > 0 {
        let (eng, count) = (Arc::clone(&engine), cli.seed_synthetic);
        let seeded = spawn_blocking(move || seed_synthetic_chats(&eng, count)).await;
        shutdown_and_unlock(&engine, lock).await;
        if matches!(seeded, Ok(Ok(()))) {
            return Ok(ExitCode::SUCCESS);
        }
        tracing::error!("synthetic seed failed");
        return Ok(ExitCode::FAILURE);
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
        return Ok(outcome);
    }
    Ok(run_resident(cli, lock, engine).await)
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
        tracing::error!(outcome = ?ipc_task.await, "IPC listener failed before readiness");
        return Err(ExitCode::FAILURE);
    }
    let eng_resume = Arc::clone(engine);
    drop(spawn_blocking(move || {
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
        #[cfg(unix)]
        endpoint: endpoint.to_owned(),
        #[cfg(target_os = "linux")]
        linux_tasks: [
            ("Linux tray", tray_task),
            ("Linux global hotkey", hotkey_task),
            ("Linux sleep watcher", sleep_task),
        ],
    })
}

async fn run_resident(cli: DaemonCli, lock: WriterLock, engine: Arc<InProcessEngine>) -> ExitCode {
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
    ipc_task: JoinHandle<BistreResult<()>>,
    idle_task: JoinHandle<()>,
    power_task: JoinHandle<()>,
    #[cfg(unix)]
    endpoint: String,
    #[cfg(target_os = "linux")]
    linux_tasks: [(&'static str, JoinHandle<()>); 3],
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
    ipc_server::remove_stale_socket(Path::new(&tasks.endpoint));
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
    power_linux::LinuxPowerGuard::new()
}

#[cfg(target_os = "linux")]
pub(crate) use ipc_server::race_stop;

#[cfg(test)]
mod cli_tests {
    use super::*;

    fn os_args(items: &[&str]) -> Vec<OsString> {
        items.iter().map(OsString::from).collect()
    }

    #[test]
    fn parse_cli_accepts_valid_flags() {
        let out = parse_cli_args(os_args(&[
            "--data-dir",
            "./-name",
            "--active-scoped",
            "--health-check",
            "--seed-synthetic",
            "1500",
        ]));
        assert_eq!(
            out,
            Ok(CliOutcome::Run(DaemonCli {
                data_dir: PathBuf::from("./-name"),
                health_check: true,
                active_scoped: true,
                stop: false,
                seed_synthetic: 1000,
            }))
        );
    }

    #[test]
    fn parse_cli_rejects_bad_data_dir() {
        for bad in [
            &["--data-dir"][..],
            &["--data-dir", ""][..],
            &["--data-dir", "   "][..],
            &["--data-dir", "--health-check"][..],
            &["--data-dir", "/tmp/valid", "--data-dir"][..],
        ] {
            assert!(
                parse_cli_args(os_args(bad)).is_err(),
                "expected error for {bad:?}"
            );
        }
    }

    #[test]
    fn parse_cli_rejects_bad_seed_count() {
        for bad in [
            &["--seed-synthetic"][..],
            &["--seed-synthetic", "0"][..],
            &["--seed-synthetic", "-5"][..],
            &["--seed-synthetic", "abc"][..],
            &["--seed-synthetic", "--health-check"][..],
        ] {
            assert!(
                parse_cli_args(os_args(bad)).is_err(),
                "expected error for {bad:?}"
            );
        }
    }

    #[cfg(unix)]
    #[test]
    fn parse_cli_handles_non_utf8_paths() {
        use std::os::unix::ffi::OsStringExt;

        let valid = OsString::from_vec(vec![b'/', b't', b'm', b'p', b'/', 0xff]);
        let res = parse_cli_args([OsString::from("--data-dir"), valid.clone()]);
        assert_eq!(
            res,
            Ok(CliOutcome::Run(DaemonCli {
                data_dir: PathBuf::from(valid),
                ..DaemonCli::default()
            }))
        );

        let dash_prefixed = OsString::from_vec(vec![b'-', 0xff]);
        assert!(parse_cli_args([OsString::from("--data-dir"), dash_prefixed]).is_err());

        let non_utf8_seed = OsString::from_vec(vec![0xff]);
        assert!(parse_cli_args([OsString::from("--seed-synthetic"), non_utf8_seed]).is_err());
    }

    #[test]
    fn daemon_runtime_bounds_workers_blocking_pool() -> std::io::Result<()> {
        assert_eq!(DAEMON_RUNTIME_LIMITS, (2, 8, Duration::from_secs(2)));
        let rt = build_daemon_runtime()?;
        let val = rt.block_on(async { spawn_blocking(|| 42_u32).await });
        assert!(matches!(val, Ok(42)));
        Ok(())
    }
}
