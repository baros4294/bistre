//! Desktop start-up (ADR-0003): use this data folder's `bistre-daemon`, starting it when it is
//! not running, or run the engine in this process when no daemon is installed beside the app.
//! Either way exactly one process writes the database: the daemon and the in-process engine
//! both hold the folder's single-writer lock, and the app never opens a second writer.

use std::path::{Path, PathBuf};
use std::sync::Arc;

pub use bistre_ipc_client::locks::{
    DAEMON_START_WAIT, StartupLock, WriterLock, bundled_daemon_exe,
};
use bistre_ipc_client::locks::{detached_daemon_relauncher, settle_daemon_version, wait_until};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, ensure_private_dir};

use crate::engine_rpc::LocalIpcEngine;
use crate::ipc_client::{canonical_data_dir, daemon_ipc_endpoint, probe_daemon_alive};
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

    let mut alive = probe_daemon_alive(&endpoint).await;
    if alive {
        alive = settle_daemon_version(&endpoint).await?;
    }
    if let Some(exe) = daemon_exe {
        if !alive {
            match bistre_crypto::containment::spawn_detached_daemon(&exe, &dir) {
                Ok(()) => {
                    alive =
                        wait_until(DAEMON_START_WAIT, || probe_daemon_alive(&endpoint), true).await;
                }
                Err(err) => {
                    tracing::warn!(error = %err, "daemon could not be started");
                }
            }
        }
        if alive {
            drop(startup_lock);
            let relaunch = detached_daemon_relauncher(exe, dir.clone());
            return Ok(DesktopEngine::Daemon(
                LocalIpcEngine::connect_with_failover(endpoint, dir, Some(relaunch)).await?,
            ));
        }
        tracing::warn!("daemon did not answer; running the engine in this process");
    } else if alive {
        drop(startup_lock);
        return Ok(DesktopEngine::Daemon(
            LocalIpcEngine::connect_with_failover(endpoint, dir, None).await?,
        ));
    }
    let key = crate::vault_key::resolve_vault_key(&dir).await;
    let opened = open_in_process(&dir, key);
    drop(startup_lock);
    opened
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
