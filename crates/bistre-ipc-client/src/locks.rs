//! Cross-process `StartupLock` (`daemon.start.lock`), `WriterLock` (`daemon.lock`),
//! version-mismatch settling, and `bundled_daemon_exe` discovery.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use bistre_protocol::{
    AppHealthSnapshot, BistreError, BistreResult, DiagnosticKey, IPC_PROTOCOL_VERSION,
    ensure_private_dir, restrict_file_permissions,
};

use crate::client::{canonical_data_dir, probe_daemon_alive, request_daemon_shutdown};
use crate::handshake::{DaemonVersionRelation, compare_daemon_version, probe_handshake};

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

/// How long a just-started daemon (or an outdated one finishing up) gets to answer.
pub const DAEMON_START_WAIT: Duration = Duration::from_secs(10);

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
            tracing::debug!(error = %err, "Unix IPC endpoint pre-check stat failed");
            false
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
            (false, false)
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

    fn acquire_in_canonical_dir(dir: &Path) -> BistreResult<(Self, bool)> {
        ensure_private_dir(dir).map_err(|_| {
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
            let writer_lock_free =
                matches!(WriterLock::try_acquire_in_canonical_dir(&dir), Ok(Some(_)));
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
    #[cfg(debug_assertions)]
    {
        let profiles: [&str; 2] = ["debug", "release"];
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

/// Single-connection startup probe combining liveness, ordered protocol/semver settling,
/// and initial health fetch: returns `Ok(Some(health))` when a compatible daemon is already running,
/// `Ok(None)` when absent or after an older daemon releases `daemon.lock`, or an error when a newer
/// or unparseable daemon blocks replacement.
pub async fn probe_daemon_health(
    endpoint: &str,
    data_dir: &Path,
) -> BistreResult<Option<AppHealthSnapshot>> {
    probe_daemon_health_opt(endpoint, Some(data_dir)).await
}

pub(crate) async fn probe_daemon_health_opt(
    endpoint: &str,
    data_dir: Option<&Path>,
) -> BistreResult<Option<AppHealthSnapshot>> {
    probe_daemon_health_with_target(endpoint, data_dir, IPC_PROTOCOL_VERSION, CORE_VERSION).await
}

pub(crate) async fn probe_daemon_health_with_target(
    endpoint: &str,
    data_dir: Option<&Path>,
    client_protocol: u32,
    client_core: &str,
) -> BistreResult<Option<AppHealthSnapshot>> {
    let handshake = match probe_handshake(endpoint).await {
        Ok(handshake) => handshake,
        Err(err) if err.key == DiagnosticKey::DaemonUnavailable => return Ok(None),
        Err(err) => return Err(err),
    };
    match compare_daemon_version(
        handshake.protocol_version,
        &handshake.core_version,
        client_protocol,
        client_core,
    ) {
        DaemonVersionRelation::Compatible => handshake
            .health
            .map(Some)
            .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InternalError, "rpc_decode")),
        DaemonVersionRelation::DaemonOlder => {
            tracing::info!(
                daemon = %handshake.core_version,
                protocol = handshake.protocol_version,
                app = client_core,
                expected_protocol = client_protocol,
                "requesting outdated daemon shutdown before restart"
            );
            stop_outdated_daemon(endpoint, data_dir).await?;
            Ok(None)
        }
        DaemonVersionRelation::DaemonNewer => {
            tracing::warn!(
                daemon = %handshake.core_version,
                protocol = handshake.protocol_version,
                app = client_core,
                expected_protocol = client_protocol,
                "refusing to downgrade newer running daemon"
            );
            Err(BistreError::with_detail(
                DiagnosticKey::DaemonUnavailable,
                DAEMON_DOWNGRADE_BLOCKED,
            ))
        }
        DaemonVersionRelation::Unparseable => {
            tracing::warn!(
                daemon = %handshake.core_version,
                protocol = handshake.protocol_version,
                app = client_core,
                "refusing to replace daemon with unparseable version"
            );
            Err(BistreError::with_detail(
                DiagnosticKey::DaemonUnavailable,
                DAEMON_VERSION_UNPARSEABLE,
            ))
        }
    }
}

/// Checks whether `daemon.lock` in `data_dir` is currently unlocked via `spawn_blocking`.
pub(crate) async fn writer_lock_is_free(data_dir: &Path) -> bool {
    let dir = data_dir.to_path_buf();
    matches!(
        crate::task_spawn::spawn_blocking_erased(move || WriterLock::try_acquire(&dir)).await,
        Ok(Ok(Some(_)))
    )
}

/// Polls `WriterLock::try_acquire` off worker threads until `daemon.lock` is free or `limit` elapses.
pub(crate) async fn wait_until_writer_lock_free(data_dir: &Path, limit: Duration) -> bool {
    wait_until(limit, || writer_lock_is_free(data_dir), true).await
}

pub(crate) async fn stop_outdated_daemon(
    endpoint: &str,
    data_dir: Option<&Path>,
) -> BistreResult<()> {
    if let Err(err) = request_daemon_shutdown(endpoint).await {
        tracing::debug!(
            key = err.key.as_key(),
            "outdated daemon shutdown RPC failed"
        );
    }
    let stopped = wait_until(
        DAEMON_START_WAIT,
        || async {
            if probe_daemon_alive(endpoint).await {
                return false;
            }
            match data_dir {
                Some(dir) => writer_lock_is_free(dir).await,
                None => true,
            }
        },
        true,
    )
    .await;
    if stopped {
        return Ok(());
    }
    Err(BistreError::with_detail(
        DiagnosticKey::DaemonUnavailable,
        "daemon_version_mismatch",
    ))
}

/// Polls (5 ms -> 10 ms -> 20 ms -> 40 ms -> 50 ms cap) until a newly spawned daemon answers a
/// compatible versioned handshake, returning its initial [`AppHealthSnapshot`].
pub async fn wait_until_daemon_ready(endpoint: &str, limit: Duration) -> Option<AppHealthSnapshot> {
    let deadline = tokio::time::Instant::now() + limit;
    let mut pause = Duration::from_millis(5);
    loop {
        if let Ok(handshake) = probe_handshake(endpoint).await
            && compare_daemon_version(
                handshake.protocol_version,
                &handshake.core_version,
                IPC_PROTOCOL_VERSION,
                CORE_VERSION,
            ) == DaemonVersionRelation::Compatible
            && let Some(health) = handshake.health
        {
            return Some(health);
        }
        if tokio::time::Instant::now() + pause > deadline {
            return None;
        }
        tokio::time::sleep(pause).await;
        pause = (pause * 2).min(Duration::from_millis(50));
    }
}

/// Waits (backoff 5 ms doubling to 50 ms) until `check` returns `want`, at most `limit`.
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
        pause = (pause * 2).min(Duration::from_millis(50));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::client::{daemon_ipc_endpoint, data_dir_instance_key};

    #[test]
    fn single_instance_lock_isolates_dirs() -> Result<(), Box<dyn std::error::Error>> {
        let dir_a = tempfile::tempdir()?;
        let dir_b = tempfile::tempdir()?;
        assert_ne!(
            data_dir_instance_key(dir_a.path()),
            data_dir_instance_key(dir_b.path())
        );
        assert_ne!(
            daemon_ipc_endpoint(dir_a.path()),
            daemon_ipc_endpoint(dir_b.path())
        );

        let lock_a = WriterLock::try_acquire(dir_a.path())?;
        assert!(lock_a.is_some(), "first acquisition on dir_a succeeds");
        let lock_b = WriterLock::try_acquire(dir_b.path())?;
        assert!(
            lock_b.is_some(),
            "distinct dir_b coexists without colliding"
        );

        let sub = dir_a.path().join("sub");
        std::fs::create_dir_all(&sub)?;
        let alias_a = sub.join("..");
        assert_eq!(
            data_dir_instance_key(&alias_a),
            data_dir_instance_key(dir_a.path())
        );
        assert!(
            WriterLock::try_acquire(&alias_a)?.is_none(),
            "duplicate lock via non-canonical alias of dir_a must be blocked"
        );
        drop(lock_a);
        drop(lock_b);
        assert!(
            WriterLock::try_acquire(dir_a.path())?.is_some(),
            "releasing lock_a allows re-acquisition"
        );
        Ok(())
    }
}
