//! Cross-process `StartupLock` (`daemon.start.lock`), `WriterLock` (`daemon.lock`),
//! version-mismatch settling, and `bundled_daemon_exe` discovery.

mod discovery;
mod polling;

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, ensure_private_dir, restrict_file_permissions,
};

use crate::client::canonical_data_dir;

pub use discovery::{bundled_daemon_exe, detached_daemon_relauncher};
pub use polling::{
    PollBackoff, poll_until_some, probe_daemon_health, wait_for_daemon_stop, wait_until,
    wait_until_daemon_ready,
};
pub(crate) use polling::{
    probe_daemon_health_opt, stop_outdated_daemon, wait_until_writer_lock_free,
};

/// Detail code returned when a running daemon is newer than the connecting client.
pub const DAEMON_DOWNGRADE_BLOCKED: &str = "daemon_downgrade_blocked";
/// Detail code returned when a running daemon reports an unparseable version string.
pub const DAEMON_VERSION_UNPARSEABLE: &str = "daemon_version_unparseable";

/// Workspace semver shared between the desktop IPC client and `bistre-daemon`.
pub const CORE_VERSION: &str = env!("CARGO_PKG_VERSION");

/// Method name opening the cursor-replaying event stream instead of answering once.
pub const SUBSCRIBE_EVENTS: &str = "subscribe_events";

/// Callback launching a detached `bistre-daemon` when the local IPC endpoint drops.
pub type DaemonRelauncher = Arc<dyn Fn() -> BistreResult<()> + Send + Sync>;

/// How long a just-started daemon (or an outdated one finishing up) gets to answer.
pub const DAEMON_START_WAIT: Duration = Duration::from_secs(10);

/// Non-blocking broadcast event emission helper (zero-subscriber drops are silent).
pub(crate) fn emit_event(
    tx: &tokio::sync::broadcast::Sender<bistre_protocol::EngineEvent>,
    event: bistre_protocol::EngineEvent,
) {
    if tx.receiver_count() > 0 && tx.send(event).is_err() {
        tracing::debug!("IPC event subscriber closed before delivery");
    }
}

/// Non-blocking broadcast emission for sequenced event envelopes (zero-subscriber drops are silent).
pub(crate) fn emit_sequenced_event(
    tx: Option<&tokio::sync::broadcast::Sender<bistre_protocol::SequencedEngineEvent>>,
    event: bistre_protocol::SequencedEngineEvent,
) {
    if let Some(tx) = tx
        && tx.receiver_count() > 0
        && tx.send(event).is_err()
    {
        tracing::debug!("IPC sequenced event subscriber closed before delivery");
    }
}

/// Opens a lockfile inside a canonical data directory after rejecting symlinks and non-regular
/// entries fail-closed.
fn open_lock_file(lock_path: &Path, open_detail: &'static str) -> BistreResult<std::fs::File> {
    match std::fs::symlink_metadata(lock_path) {
        Ok(meta) if meta.file_type().is_symlink() || !meta.is_file() => {
            return Err(BistreError::with_detail(
                DiagnosticKey::InternalError,
                "lock_path_unsafe",
            ));
        }
        Ok(_) => {}
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
        Err(_) => {
            return Err(BistreError::with_detail(
                DiagnosticKey::InternalError,
                open_detail,
            ));
        }
    }
    let file = std::fs::OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .truncate(false)
        .open(lock_path)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, open_detail))?;
    if let Err(err) = restrict_file_permissions(lock_path) {
        tracing::debug!(error = %err, detail = open_detail, "lockfile permission hardening skipped");
    }
    Ok(file)
}

/// Cross-process startup lock (`daemon.start.lock`) serializing cold-start daemon launches so
/// concurrent windows never race `WriterLock`.
#[derive(Debug)]
pub struct StartupLock {
    _file: std::fs::File,
}

/// Combined `StartupLock` acquisition plus pre-spawn lock/endpoint state captured in a single
/// `spawn_blocking` hop to avoid redundant thread roundtrips during cold start.
#[derive(Debug)]
pub(crate) struct StartupPreflight {
    pub(crate) lock: StartupLock,
    pub(crate) contended: bool,
    pub(crate) writer_lock_free: bool,
    #[cfg(unix)]
    pub(crate) endpoint_blocked: bool,
}

#[cfg(unix)]
pub(crate) fn is_unix_endpoint_blocked_sync(endpoint: &Path) -> bool {
    use std::os::unix::fs::FileTypeExt as _;
    match std::fs::symlink_metadata(endpoint) {
        Ok(meta) => !meta.file_type().is_socket(),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => false,
        Err(err) => {
            tracing::warn!(error = %err, "Unix IPC endpoint pre-check stat failed; failing closed");
            true
        }
    }
}

#[cfg(all(test, unix))]
pub(crate) async fn inspect_spawn_preflight(data_dir: &Path, endpoint: &str) -> (bool, bool) {
    let dir = data_dir.to_path_buf();
    let ep = PathBuf::from(endpoint);
    match crate::task_spawn::spawn_blocking_erased(move || {
        let blocked = is_unix_endpoint_blocked_sync(&ep);
        let free = matches!(WriterLock::try_acquire(&dir), Ok(Some(_)));
        (blocked, free)
    })
    .await
    {
        Ok(pair) => pair,
        Err(err) => {
            tracing::debug!(error = %err, "spawn preflight inspection task failed");
            (true, false)
        }
    }
}

impl StartupLock {
    /// Synchronously acquires `daemon.start.lock` inside `data_dir`.
    pub fn acquire(data_dir: &Path) -> BistreResult<Self> {
        let dir = canonical_data_dir(data_dir);
        let (lock, _) = Self::acquire_in_canonical_dir(&dir)?;
        Ok(lock)
    }

    /// Non-blocking acquisition of `daemon.start.lock`; returns `Ok(None)` under contention.
    pub fn try_acquire(data_dir: &Path) -> BistreResult<Option<Self>> {
        let dir = canonical_data_dir(data_dir);
        ensure_private_dir(&dir).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InternalError, "data_dir_create")
        })?;
        let file = open_lock_file(&dir.join("daemon.start.lock"), "startup_lock_open")?;
        match file.try_lock() {
            Ok(()) => Ok(Some(Self { _file: file })),
            Err(std::fs::TryLockError::WouldBlock) => Ok(None),
            Err(std::fs::TryLockError::Error(_)) => Err(BistreError::with_detail(
                DiagnosticKey::StorageBusy,
                "startup_lock",
            )),
        }
    }

    /// Acquires `daemon.start.lock` asynchronously with bounded exponential backoff, returning
    /// `startup_lock_timeout` if another process holds the lock past `limit`.
    pub async fn acquire_async_with_timeout(
        data_dir: PathBuf,
        limit: Duration,
    ) -> BistreResult<Self> {
        let outcome = poll_until_some(PollBackoff::FAST, limit, || {
            let dir = data_dir.clone();
            async move {
                match crate::task_spawn::spawn_blocking_erased(move || Self::try_acquire(&dir))
                    .await
                {
                    Ok(Ok(Some(lock))) => Some(Ok(lock)),
                    Ok(Ok(None)) => None,
                    Ok(Err(err)) => Some(Err(err)),
                    Err(_) => Some(Err(BistreError::with_detail(
                        DiagnosticKey::InternalError,
                        "startup_lock_join",
                    ))),
                }
            }
        })
        .await;
        match outcome {
            Some(result) => result,
            None => Err(BistreError::with_detail(
                DiagnosticKey::StorageBusy,
                "startup_lock_timeout",
            )),
        }
    }

    fn acquire_in_canonical_dir(dir: &Path) -> BistreResult<(Self, bool)> {
        ensure_private_dir(dir).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InternalError, "data_dir_create")
        })?;
        let file = open_lock_file(&dir.join("daemon.start.lock"), "startup_lock_open")?;
        let contended = match file.try_lock() {
            Ok(()) => false,
            Err(std::fs::TryLockError::WouldBlock) => {
                file.lock().map_err(|_| {
                    BistreError::with_detail(DiagnosticKey::StorageBusy, "startup_lock")
                })?;
                true
            }
            Err(std::fs::TryLockError::Error(_)) => {
                return Err(BistreError::with_detail(
                    DiagnosticKey::StorageBusy,
                    "startup_lock",
                ));
            }
        };
        Ok((Self { _file: file }, contended))
    }

    /// Acquires `StartupLock` off Tokio's async worker threads (`rust-async-blocking`).
    pub async fn acquire_async(data_dir: PathBuf) -> BistreResult<Self> {
        crate::task_spawn::spawn_blocking_erased(move || Self::acquire(&data_dir))
            .await
            .map_err(|_| {
                BistreError::with_detail(DiagnosticKey::InternalError, "startup_lock_join")
            })?
    }

    /// Acquires `StartupLock` and checks pre-spawn `WriterLock` + Unix endpoint state in one
    /// blocking hop.
    pub(crate) async fn acquire_preflight_async(
        data_dir: PathBuf,
        #[cfg(unix)] endpoint: String,
    ) -> BistreResult<StartupPreflight> {
        crate::task_spawn::spawn_blocking_erased(move || {
            let dir = canonical_data_dir(&data_dir);
            let (lock, contended) = Self::acquire_in_canonical_dir(&dir)?;
            let writer_lock_free = WriterLock::try_acquire_in_canonical_dir(&dir)?.is_some();
            #[cfg(unix)]
            let endpoint_blocked = is_unix_endpoint_blocked_sync(Path::new(&endpoint));
            Ok(StartupPreflight {
                lock,
                contended,
                writer_lock_free,
                #[cfg(unix)]
                endpoint_blocked,
            })
        })
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "startup_lock_join"))?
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
        Self::try_acquire_in_canonical_dir(&dir)
    }

    fn try_acquire_in_canonical_dir(dir: &Path) -> BistreResult<Option<Self>> {
        let file = open_lock_file(&dir.join("daemon.lock"), "writer_lock_open")?;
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

#[cfg(test)]
mod tests;
