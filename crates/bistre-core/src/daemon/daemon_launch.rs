//! Desktop start-up (ADR-0003): use this data folder's `bistre-daemon`, starting it when it is
//! not running, or run the engine in this process when no daemon is installed beside the app.
//! Either way exactly one process writes the database: the daemon and the in-process engine
//! both hold the folder's single-writer lock, and the app never opens a second writer.

use std::path::{Path, PathBuf};
use std::sync::Arc;

pub use bistre_ipc_client::locks::{
    DAEMON_START_WAIT, StartupLock, WriterLock, bundled_daemon_exe,
};
use bistre_ipc_client::locks::{
    detached_daemon_relauncher, probe_and_settle_daemon, wait_until_daemon_ready,
};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, ensure_private_dir};

use crate::engine_rpc::LocalIpcEngine;
use crate::ipc_client::{canonical_data_dir, daemon_ipc_endpoint};
use crate::{EngineClient, InProcessEngine};

/// The engine the desktop app runs on.
pub enum DesktopEngine {
    /// The daemon owns the data folder; the app talks to it.
    Daemon(Arc<LocalIpcEngine>),
    /// No daemon is installed: the engine runs here, holding the writer lock.
    InProcess(Arc<InProcessEngine>, WriterLock),
}

impl std::fmt::Debug for DesktopEngine {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Daemon(_) => "DesktopEngine::Daemon",
            Self::InProcess(..) => "DesktopEngine::InProcess",
        })
    }
}

impl DesktopEngine {
    /// Splits into the engine and, in-process, the lock that must live as long as it.
    pub fn into_parts(self) -> (Arc<dyn EngineClient>, Option<WriterLock>) {
        match self {
            Self::Daemon(engine) => (engine, None),
            Self::InProcess(engine, lock) => (engine, Some(lock)),
        }
    }
}

/// Opens the desktop engine for `data_dir`: the running daemon, a daemon started from
/// `daemon_exe`, or (with no daemon binary) the in-process engine under the writer lock. A
/// daemon that holds the lock but does not answer is an error, never a second writer.
pub async fn open_desktop_engine(
    data_dir: &Path,
    daemon_exe: Option<PathBuf>,
) -> BistreResult<DesktopEngine> {
    let dir = canonical_data_dir(data_dir);
    let create_dir = dir.clone();
    crate::off_worker::blocking(move || {
        ensure_private_dir(&create_dir)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "data_dir_create"))
    })
    .await?;
    let endpoint = daemon_ipc_endpoint(&dir);
    // Serialize cold-start daemon launches across processes to prevent WriterLock races (`A-083`).
    let startup_lock = StartupLock::acquire_async(dir.clone()).await?;

    let mut initial_health = probe_and_settle_daemon(&endpoint, &dir).await?;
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

/// Runs any pending data wipe under `WriterLock` and immediately drops the lock so subsequent
/// async Secret Service calls never hold `daemon.lock`.
pub async fn run_pending_wipe_under_lock(data_dir: &Path) -> BistreResult<bool> {
    let dir = data_dir.to_path_buf();
    crate::off_worker::blocking(move || {
        let Some(lock) = WriterLock::try_acquire(&dir)? else {
            return Err(BistreError::with_detail(
                DiagnosticKey::RuntimeAlreadyRunning,
                "data_folder_busy",
            ));
        };
        let wiped = crate::data_wipe::run_pending(&dir)?;
        drop(lock);
        Ok(wiped)
    })
    .await
}

/// Sequences pending data wipe under `WriterLock`, resolves the vault key (without holding
/// `WriterLock`), and opens the in-process engine under `WriterLock`.
pub(crate) async fn open_in_process_after_wipe(data_dir: &Path) -> BistreResult<DesktopEngine> {
    let _wiped = run_pending_wipe_under_lock(data_dir).await?;
    let key = crate::vault_key::resolve_vault_key(data_dir).await;
    open_in_process(data_dir, key)
}

/// Opens the engine in this process under the writer lock; refused while another process
/// (a daemon, another window) writes the folder.
pub(crate) fn open_in_process(
    data_dir: &Path,
    key: Option<crate::VaultKey>,
) -> BistreResult<DesktopEngine> {
    let Some(lock) = WriterLock::try_acquire(data_dir)? else {
        return Err(BistreError::with_detail(
            DiagnosticKey::RuntimeAlreadyRunning,
            "data_folder_busy",
        ));
    };
    Ok(DesktopEngine::InProcess(
        InProcessEngine::open(data_dir, key)?,
        lock,
    ))
}
