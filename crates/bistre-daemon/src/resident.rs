//! Resident daemon task supervision, shutdown budget, and graceful drain lifecycle.

#[cfg(unix)]
use std::path::Path;
use std::process::ExitCode;
use std::sync::Arc;
use std::time::{Duration, Instant};

use bistre_core::ipc_client::daemon_ipc_endpoint;
use bistre_core::task_spawn::{ErasedJoinHandle, spawn_blocking_erased, spawn_erased};
use bistre_core::{InProcessEngine, daemon_launch::WriterLock, daemon_serve::AttachedApps};
use bistre_crypto::containment::DaemonReadyNotifier;
use bistre_protocol::{BistreResult, SystemPowerEvent};
use tokio::sync::watch;
use tokio::task::JoinHandle;
use tokio::time::timeout;

use crate::cli::DaemonCli;
use crate::housekeeping::spawn_housekeeping_task;
#[cfg(unix)]
use crate::ipc_server;
use crate::ipc_server::{IPC_DRAIN_GRACE, spawn_ipc_server_task};
#[cfg(windows)]
use crate::power_win32;
use crate::wait_for_os_shutdown_signal;
#[cfg(target_os = "linux")]
use crate::{power_linux, tray_linux};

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
                    match spawn_blocking_erased(move || eng.reconcile_power_event(evt)).await {
                        Ok(Ok(_)) => {}
                        Ok(Err(err)) => {
                            tracing::warn!(key = err.key.as_key(), "power event failed");
                        }
                        Err(err) => tracing::warn!(error = %err, "power event task failed"),
                    }
                }
                Err(RecvError::Lagged(skipped)) => tracing::warn!(skipped, "power listener lagged"),
                Err(RecvError::Closed) => break,
            }
        }
    })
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
        match ipc_task.await {
            Ok(Err(err)) => {
                tracing::error!(
                    key = err.key.as_key(),
                    "IPC listener failed before readiness"
                );
            }
            Err(err) => {
                tracing::error!(error = %err, "IPC listener task panicked before readiness");
            }
            Ok(Ok(())) => tracing::error!("IPC listener exited before readiness"),
        }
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

pub(crate) async fn run_resident(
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
    drop(cli);
    drop(endpoint);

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
        Ok(Ok(Err(err))) => {
            tracing::error!(key = err.key.as_key(), "IPC server terminated with error");
            exit_code = ExitCode::FAILURE;
        }
        Ok(Err(err)) => {
            tracing::error!(error = %err, "IPC server task failed");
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

pub(crate) async fn shutdown_unlock(engine: &InProcessEngine, _lock: WriterLock) {
    if let Err(err) = engine.shutdown().await {
        tracing::warn!(key = err.key.as_key(), "engine shutdown checkpoint failed");
    }
}
