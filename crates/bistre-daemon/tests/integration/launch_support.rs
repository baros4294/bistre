//! Test-only desktop launch helpers (`DesktopEngine`, `open_desktop_engine`, `open_in_process`)
//! used by `bistre-daemon` integration tests.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use bistre_core::{EngineClient, InProcessEngine, LocalIpcEngine, VaultKey};
use bistre_daemon::daemon_launch::{WriterLock, run_pending_wipe_under_lock};
use bistre_ipc_client::client::{canonical_data_dir, daemon_ipc_endpoint};
use bistre_ipc_client::locks::{
    DAEMON_START_WAIT, StartupLock, detached_daemon_relauncher, probe_daemon_health,
    wait_until_daemon_ready,
};
use bistre_protocol::{BistreResult, ensure_private_dir};
use bistre_runtime::errors::{err_internal, err_running};

/// The engine the desktop app runs on.
#[derive(Debug)]
pub(crate) enum DesktopEngine {
    /// The daemon owns the data folder; the app talks to it.
    Daemon(Arc<LocalIpcEngine>),
    /// No daemon is installed: the engine runs here, holding the writer lock.
    InProcess(Arc<InProcessEngine>, WriterLock),
}

impl DesktopEngine {
    /// Splits into the engine and, in-process, the lock that must live as long as it.
    pub(crate) fn into_parts(self) -> (Arc<dyn EngineClient>, Option<WriterLock>) {
        match self {
            Self::Daemon(engine) => (engine, None),
            Self::InProcess(engine, lock) => (engine, Some(lock)),
        }
    }
}

/// Opens the desktop engine for `data_dir`: the running daemon, a daemon started from
/// `daemon_exe`, or (with no daemon binary) the in-process engine under the writer lock.
pub(crate) async fn open_desktop_engine(
    data_dir: &Path,
    daemon_exe: Option<PathBuf>,
) -> BistreResult<DesktopEngine> {
    let dir = canonical_data_dir(data_dir);
    let create_dir = dir.clone();
    bistre_runtime::blocking::blocking(move || {
        ensure_private_dir(&create_dir).map_err(|_| err_internal("data_dir_create"))
    })
    .await?;
    let endpoint = daemon_ipc_endpoint(&dir);
    let startup_lock = StartupLock::acquire_async(dir.clone()).await?;

    let mut initial_health = probe_daemon_health(&endpoint, &dir).await?;
    if let Some(exe) = daemon_exe {
        if initial_health.is_none() {
            match bistre_crypto::containment::spawn_detached_daemon(&exe, &dir) {
                Ok(()) => {
                    initial_health = wait_until_daemon_ready(&endpoint, DAEMON_START_WAIT).await;
                }
                Err(err) => {
                    tracing::warn!(error = %err, "daemon could not be started");
                }
            }
        }
        if initial_health.is_some() {
            drop(startup_lock);
            let relaunch = detached_daemon_relauncher(exe, dir.clone());
            return Ok(DesktopEngine::Daemon(
                LocalIpcEngine::connect_with_failover(endpoint, dir, Some(relaunch)).await?,
            ));
        }
        tracing::warn!("daemon did not answer; running the engine in this process");
    } else if initial_health.is_some() {
        drop(startup_lock);
        return Ok(DesktopEngine::Daemon(
            LocalIpcEngine::connect_with_failover(endpoint, dir, None).await?,
        ));
    }
    open_in_process_after_wipe(&dir).await.inspect(|_| {
        drop(startup_lock);
    })
}

async fn open_in_process_after_wipe(data_dir: &Path) -> BistreResult<DesktopEngine> {
    let _wiped = run_pending_wipe_under_lock(data_dir).await?;
    let key = bistre_core::vault_key::resolve_vault_key(data_dir).await;
    open_in_process(data_dir, key)
}

/// Opens the engine in this process under the writer lock; refused while another process
/// writes the folder.
pub(crate) fn open_in_process(
    data_dir: &Path,
    key: Option<VaultKey>,
) -> BistreResult<DesktopEngine> {
    let lock = WriterLock::try_acquire(data_dir)?.ok_or_else(|| err_running("data_folder_busy"))?;
    Ok(DesktopEngine::InProcess(
        InProcessEngine::open(data_dir, key)?,
        lock,
    ))
}

/// Gracefully stops the test daemon for `data_dir` via `--stop` and confirms its IPC endpoint
/// has closed, avoiding 10-second `IDLE_EXIT_GRACE` waits in tests not asserting idle exit.
pub(crate) async fn stop_daemon_cleanly(
    exe: &Path,
    data_dir: &Path,
) -> Result<(), Box<dyn std::error::Error>> {
    let mut cmd = bistre_platform::process_util::desktop_host_command(exe);
    cmd.arg("--stop").arg("--data-dir").arg(data_dir);
    let (mut child, _guard) = bistre_platform::process_util::spawn_contained(&mut cmd)?;
    let status = child.wait().await?;
    assert!(status.success(), "--stop must exit 0");
    let endpoint = daemon_ipc_endpoint(data_dir);
    for _ in 0..40 {
        if !bistre_ipc_client::client::probe_daemon_alive(&endpoint).await {
            return Ok(());
        }
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }
    Err(format!("daemon at {endpoint} still alive after --stop").into())
}
