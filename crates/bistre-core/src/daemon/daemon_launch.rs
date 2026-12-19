//! Desktop start-up (ADR-0003): use this data folder's `bistre-daemon`, starting it when it is
//! not running, or run the engine in this process when no daemon is installed beside the app.
//! Either way exactly one process writes the database: the daemon and the in-process engine
//! both hold the folder's single-writer lock, and the app never opens a second writer.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, IPC_PROTOCOL_VERSION, ensure_private_dir,
    restrict_file_permissions,
};

use crate::engine_rpc::{DaemonRelauncher, LocalIpcEngine};
use crate::ipc_client::{
    canonical_data_dir, daemon_ipc_endpoint, probe_daemon_alive, request_daemon_shutdown,
};
use crate::{CORE_VERSION, EngineClient, InProcessEngine};

/// Cross-process startup lock (`daemon.start.lock`) serializing cold-start daemon launches so
/// concurrent windows never race `WriterLock` (`A-083`).
#[derive(Debug)]
pub(crate) struct StartupLock {
    _file: std::fs::File,
}

impl StartupLock {
    pub(crate) fn acquire(data_dir: &Path) -> BistreResult<Self> {
        let dir = canonical_data_dir(data_dir);
        ensure_private_dir(&dir).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InternalError, "data_dir_create")
        })?;
        let lock_path = dir.join("daemon.start.lock");
        let file = std::fs::OpenOptions::new()
            .create(true)
            .read(true)
            .write(true)
            .truncate(false)
            .open(&lock_path)
            .map_err(|_| {
                BistreError::with_detail(DiagnosticKey::InternalError, "startup_lock_open")
            })?;
        if let Err(err) = restrict_file_permissions(&lock_path) {
            tracing::debug!(error = %err, "startup lock permission hardening skipped");
        }
        file.lock()
            .map_err(|_| BistreError::with_detail(DiagnosticKey::StorageBusy, "startup_lock"))?;
        Ok(Self { _file: file })
    }
}

/// The data folder's single-writer lock (`daemon.lock`), held for as long as this value lives.
#[derive(Debug)]
pub struct WriterLock {
    _file: std::fs::File,
}

impl WriterLock {
    /// Takes the lock; `Ok(None)` when another process (a daemon, another window) holds it.
    pub fn try_acquire(data_dir: &Path) -> BistreResult<Option<Self>> {
        let dir = canonical_data_dir(data_dir);
        ensure_private_dir(&dir).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InternalError, "data_dir_create")
        })?;
        let lock_path = dir.join("daemon.lock");
        let file = std::fs::OpenOptions::new()
            .create(true)
            .read(true)
            .write(true)
            .truncate(false)
            .open(&lock_path)
            .map_err(|_| {
                BistreError::with_detail(DiagnosticKey::InternalError, "writer_lock_open")
            })?;
        if let Err(err) = restrict_file_permissions(&lock_path) {
            tracing::debug!(error = %err, "writer lock permission hardening skipped");
        }
        match file.try_lock() {
            Ok(()) => Ok(Some(Self { _file: file })),
            Err(std::fs::TryLockError::WouldBlock) => Ok(None),
            Err(std::fs::TryLockError::Error(_)) => Err(BistreError::with_detail(
                DiagnosticKey::InternalError,
                "writer_lock",
            )),
        }
    }
}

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

/// The daemon binary installed beside the running app, if there is one.
pub fn bundled_daemon_exe() -> Option<PathBuf> {
    let name = if cfg!(windows) {
        "bistre-daemon.exe"
    } else {
        "bistre-daemon"
    };
    let Ok(current) = std::env::current_exe() else {
        return None;
    };
    let exe = current.with_file_name(name);
    let is_file = match std::fs::symlink_metadata(&exe) {
        Ok(meta) => meta.is_file(),
        Err(_) => false,
    };
    is_file.then_some(exe)
}

/// How long a just-started daemon (or an outdated one finishing up) gets to answer.
pub(crate) const DAEMON_START_WAIT: Duration = Duration::from_secs(10);

/// Opens the desktop engine for `data_dir`: the running daemon, a daemon started from
/// `daemon_exe`, or (with no daemon binary) the in-process engine under the writer lock. A
/// daemon that holds the lock but does not answer is an error, never a second writer.
pub async fn open_desktop_engine(
    data_dir: &Path,
    daemon_exe: Option<PathBuf>,
) -> BistreResult<DesktopEngine> {
    let dir = canonical_data_dir(data_dir);
    ensure_private_dir(&dir)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "data_dir_create"))?;
    let endpoint = daemon_ipc_endpoint(&dir);
    // Serialize cold-start daemon launches across processes to prevent WriterLock races (`A-083`).
    let startup_dir = dir.clone();
    let startup_lock =
        crate::off_worker::blocking(move || StartupLock::acquire(&startup_dir)).await?;

    let mut alive = probe_daemon_alive(&endpoint).await;
    if alive {
        alive = settle_daemon_version(&endpoint).await?;
    }
    if let Some(exe) = daemon_exe {
        if !alive {
            match crate::process_util::spawn_detached_daemon(&exe, &dir) {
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
            let relaunch = relauncher(exe, dir.clone());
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

/// A daemon speaking a different wire protocol or core version must exit before a fresh one
/// starts (`A-082`). Sends an authenticated `daemon_shutdown` RPC so mismatched daemons exit
/// fast instead of stalling for `DAEMON_START_WAIT`.
async fn settle_daemon_version(endpoint: &str) -> BistreResult<bool> {
    let handshake = match LocalIpcEngine::probe_handshake(endpoint).await {
        Ok(handshake) => handshake,
        Err(err)
            if err
                .detail_code
                .as_deref()
                .is_some_and(|d| d.starts_with("ipc_protocol_mismatch")) =>
        {
            tracing::info!("daemon protocol version mismatch; requesting immediate restart");
            if let Err(stop_err) = request_daemon_shutdown(endpoint).await {
                tracing::debug!(
                    key = stop_err.key.as_key(),
                    "shutdown request to outdated daemon returned error"
                );
            }
            if wait_until(DAEMON_START_WAIT, || probe_daemon_alive(endpoint), false).await {
                return Ok(false);
            }
            return Err(BistreError::with_detail(
                DiagnosticKey::DaemonUnavailable,
                "daemon_version_mismatch",
            ));
        }
        Err(err) if err.key == DiagnosticKey::DaemonUnavailable => {
            tracing::info!("daemon exited before version probe; starting a fresh instance");
            return Ok(false);
        }
        Err(err) => return Err(err),
    };
    if handshake.protocol_version == IPC_PROTOCOL_VERSION && handshake.core_version == CORE_VERSION
    {
        return Ok(true);
    }
    tracing::info!(
        daemon = %handshake.core_version,
        protocol = handshake.protocol_version,
        app = CORE_VERSION,
        expected_protocol = IPC_PROTOCOL_VERSION,
        "requesting outdated daemon shutdown before restart"
    );
    if let Err(err) = request_daemon_shutdown(endpoint).await {
        tracing::debug!(
            key = err.key.as_key(),
            "outdated daemon shutdown RPC failed"
        );
    }
    if wait_until(DAEMON_START_WAIT, || probe_daemon_alive(endpoint), false).await {
        return Ok(false);
    }
    Err(BistreError::with_detail(
        DiagnosticKey::DaemonUnavailable,
        "daemon_version_mismatch",
    ))
}

/// Waits (backoff 5 ms doubling to 250 ms) until `check` returns `want`, at most `limit`.
/// Returns whether it did.
async fn wait_until<F, Fut>(limit: Duration, mut check: F, want: bool) -> bool
where
    F: FnMut() -> Fut,
    Fut: Future<Output = bool>,
{
    let deadline = tokio::time::Instant::now() + limit;
    let mut pause = Duration::from_millis(5);
    loop {
        if check().await == want {
            return true;
        }
        if tokio::time::Instant::now() + pause > deadline {
            return false;
        }
        tokio::time::sleep(pause).await;
        pause = (pause * 2).min(Duration::from_millis(250));
    }
}

fn relauncher(exe: PathBuf, data_dir: PathBuf) -> DaemonRelauncher {
    Arc::new(move || {
        crate::process_util::spawn_detached_daemon(&exe, &data_dir)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "spawn"))
    })
}
