//! Cross-process `StartupLock` (`daemon.start.lock`), `WriterLock` (`daemon.lock`),
//! version-mismatch settling (`A-082`), and `bundled_daemon_exe` discovery.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, IPC_PROTOCOL_VERSION, ensure_private_dir,
    restrict_file_permissions,
};

use crate::client::{canonical_data_dir, probe_daemon_alive, request_daemon_shutdown};
use crate::relaunch::probe_handshake;

/// Workspace semver shared between the desktop IPC client and `bistre-daemon`.
pub const CORE_VERSION: &str = env!("CARGO_PKG_VERSION");

/// Method name opening the cursor-replaying event stream instead of answering once.
pub const SUBSCRIBE_EVENTS: &str = "subscribe_events";

/// Callback launching a detached `bistre-daemon` when the local IPC endpoint drops.
pub type DaemonRelauncher = Arc<dyn Fn() -> BistreResult<()> + Send + Sync>;

/// Non-blocking broadcast event emission helper (zero-subscriber drops are silent).
pub(crate) fn emit_event(
    tx: &tokio::sync::broadcast::Sender<bistre_protocol::EngineEvent>,
    event: bistre_protocol::EngineEvent,
) {
    if tx.receiver_count() > 0 && tx.send(event).is_err() {
        tracing::debug!("IPC event subscriber closed before delivery");
    }
}

/// How long a just-started daemon (or an outdated one finishing up) gets to answer.
pub const DAEMON_START_WAIT: Duration = Duration::from_secs(10);

/// Cross-process startup lock (`daemon.start.lock`) serializing cold-start daemon launches so
/// concurrent windows never race `WriterLock` (`A-083`).
#[derive(Debug)]
pub struct StartupLock {
    _file: std::fs::File,
}

impl StartupLock {
    /// Synchronously acquires `daemon.start.lock` inside `data_dir`.
    pub fn acquire(data_dir: &Path) -> BistreResult<Self> {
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

    /// Acquires `StartupLock` off Tokio's async worker threads (`rust-async-blocking`).
    pub async fn acquire_async(data_dir: PathBuf) -> BistreResult<Self> {
        tokio::task::spawn_blocking(move || Self::acquire(&data_dir))
            .await
            .map_err(|_| {
                BistreError::with_detail(DiagnosticKey::InternalError, "startup_lock_join")
            })?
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

fn is_regular_file(path: &Path) -> bool {
    std::fs::symlink_metadata(path).is_ok_and(|meta| meta.is_file())
}

/// Resolves the `bistre-daemon` binary to launch:
/// 1. Installed sibling beside `current_exe()` (production installs).
/// 2. Explicit `BISTRE_DAEMON_EXE` environment override (when pointing to a regular file).
/// 3. Local workspace checkout `target/{release,debug}/bistre-daemon[.exe]` (dev, `flutter test`,
///    and local `just perf` runs where Flutter builds into `apps/bistre_app/build/`).
pub fn bundled_daemon_exe() -> Option<PathBuf> {
    let name = if cfg!(windows) {
        "bistre-daemon.exe"
    } else {
        "bistre-daemon"
    };
    if let Ok(current) = std::env::current_exe() {
        let sibling = current.with_file_name(name);
        if is_regular_file(&sibling) {
            return Some(sibling);
        }
    }
    if let Some(override_path) = std::env::var_os("BISTRE_DAEMON_EXE") {
        let p = PathBuf::from(override_path);
        if is_regular_file(&p) {
            return Some(p);
        }
    }
    let profiles: [&str; 2] = if cfg!(debug_assertions) {
        ["debug", "release"]
    } else {
        ["release", "debug"]
    };
    let mut seeds = Vec::new();
    if let Ok(exe) = std::env::current_exe() {
        seeds.push(exe);
    }
    if let Ok(cwd) = std::env::current_dir() {
        seeds.push(cwd);
    }
    for seed in seeds {
        for ancestor in seed.ancestors().take(10) {
            if !is_regular_file(&ancestor.join("Cargo.toml")) {
                continue;
            }
            for profile in profiles {
                let candidate = ancestor.join("target").join(profile).join(name);
                if is_regular_file(&candidate) {
                    return Some(candidate);
                }
            }
        }
    }
    None
}

/// Builds a [`DaemonRelauncher`] using the audited OS detached daemon spawner.
pub fn detached_daemon_relauncher(exe: PathBuf, data_dir: PathBuf) -> DaemonRelauncher {
    Arc::new(move || {
        bistre_crypto::containment::spawn_detached_daemon(&exe, &data_dir)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "spawn"))
    })
}

/// Ensures any already-running daemon on `endpoint` speaks the current protocol and core version,
/// sending an authenticated `daemon_shutdown` RPC to outdated daemons so a fresh one can start (`A-082`).
pub async fn settle_daemon_version(endpoint: &str) -> BistreResult<bool> {
    let handshake = match probe_handshake(endpoint).await {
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
pub async fn wait_until<F, Fut>(limit: Duration, mut check: F, want: bool) -> bool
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
