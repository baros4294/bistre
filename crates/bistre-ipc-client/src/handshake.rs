//! Protocol-agnostic daemon version handshake and ordered semver comparison.

use std::cmp::Ordering;
use std::future::Future;
use std::path::{Path, PathBuf};
use std::time::Duration;

use bistre_protocol::semver::parse_semver_strict;
use bistre_protocol::{
    AppHealthSnapshot, BinaryRpcPayload, BistreError, BistreResult, DaemonRpcRequest,
    DaemonRpcResponse, DiagnosticKey, IPC_PROTOCOL_VERSION,
};

use crate::client::{
    DAEMON_VERSION_PROBE, DaemonStream, IPC_FRAME_TIMEOUT, IPC_MUX_BOOT, IPC_REPLY_TIMEOUT,
    is_protocol_mismatch_error, open_daemon_stream_probe, read_ipc_frame_within, write_ipc_frame,
};
#[cfg(all(test, unix))]
use crate::locks::wait_until_daemon_ready;
use crate::locks::{
    DAEMON_DOWNGRADE_BLOCKED, DAEMON_START_WAIT, DAEMON_VERSION_UNPARSEABLE, StartupLock,
    detached_daemon_relauncher, probe_daemon_health, stop_outdated_daemon,
    wait_until_writer_lock_free, writer_lock_is_free,
};
use crate::{CORE_VERSION, DaemonRelauncher};

/// Bounded grace period waiting for `daemon.lock` to clear before performing one spawn retry.
const DAEMON_LOCK_RETRY_WAIT: Duration = Duration::from_secs(2);

/// Result of a versioned IPC handshake against a running daemon.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DaemonHandshake {
    pub protocol_version: u32,
    pub core_version: String,
    pub health: Option<AppHealthSnapshot>,
}

/// Ordered relationship between a running daemon's version and the local client's version.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum DaemonVersionRelation {
    Compatible,
    DaemonOlder,
    DaemonNewer,
    Unparseable,
}

/// Compares `protocol_version` first, then parsed `SemVer` 2.0 `core_version` in order.
/// Fails closed (`Unparseable`) when either version string is malformed.
pub(crate) fn compare_daemon_version(
    daemon_protocol: u32,
    daemon_core: &str,
    client_protocol: u32,
    client_core: &str,
) -> DaemonVersionRelation {
    match daemon_protocol.cmp(&client_protocol) {
        Ordering::Less => return DaemonVersionRelation::DaemonOlder,
        Ordering::Greater => return DaemonVersionRelation::DaemonNewer,
        Ordering::Equal => {}
    }
    let (Some(daemon_ver), Some(client_ver)) = (
        parse_semver_strict(daemon_core),
        parse_semver_strict(client_core),
    ) else {
        return DaemonVersionRelation::Unparseable;
    };
    match daemon_ver.cmp(&client_ver) {
        Ordering::Equal => DaemonVersionRelation::Compatible,
        Ordering::Less => DaemonVersionRelation::DaemonOlder,
        Ordering::Greater => DaemonVersionRelation::DaemonNewer,
    }
}

/// Probes the daemon's wire protocol version and core semver using the protocol-agnostic
/// `daemon_version_probe` RPC.
pub async fn probe_handshake(endpoint: &str) -> BistreResult<DaemonHandshake> {
    let mut stream = open_daemon_stream_probe(endpoint).await?;
    let request = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 0,
        method: DAEMON_VERSION_PROBE.to_owned(),
        params: Box::default(),
        binary_body: None,
    };
    write_ipc_frame(&mut stream, &request).await?;
    let response: DaemonRpcResponse = read_ipc_frame_within(&mut stream, IPC_FRAME_TIMEOUT).await?;
    if let Some(err) = response.error {
        if is_protocol_mismatch_error(&err) {
            return Ok(DaemonHandshake {
                protocol_version: response.protocol_version,
                core_version: String::new(),
                health: None,
            });
        }
        return Err(err);
    }
    parse_version_probe_payload(&response)
}

#[derive(serde::Deserialize)]
struct VersionProbeWire {
    #[serde(default)]
    protocol_version: Option<u32>,
    core_version: String,
    #[serde(default)]
    health: Option<Box<serde_json::value::RawValue>>,
}

fn parse_version_probe_payload(response: &DaemonRpcResponse) -> BistreResult<DaemonHandshake> {
    let wire: VersionProbeWire = serde_json::from_str(response.payload.get())
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "rpc_decode"))?;
    let health = wire
        .health
        .as_deref()
        .filter(|raw| raw.get() != "null")
        .and_then(
            |raw| match serde_json::from_str::<AppHealthSnapshot>(raw.get()) {
                Ok(snap) => Some(snap),
                Err(_) => None,
            },
        );
    Ok(DaemonHandshake {
        protocol_version: wire.protocol_version.unwrap_or(response.protocol_version),
        core_version: wire.core_version,
        health,
    })
}

pub(crate) async fn handshake_matches(endpoint: &str) -> bool {
    probe_handshake(endpoint).await.is_ok_and(|h| {
        compare_daemon_version(
            h.protocol_version,
            &h.core_version,
            IPC_PROTOCOL_VERSION,
            CORE_VERSION,
        ) == DaemonVersionRelation::Compatible
    })
}

/// Outcome of a single-connection `ipc_mux_boot` handshake against a running daemon.
pub(crate) enum MuxBootOutcome {
    /// Compatible daemon returned `BootSnapshotBytes` and promoted the stream to mux mode.
    Ready {
        stream: DaemonStream,
        boot_snapshot_bytes: Vec<u8>,
    },
    /// No daemon is currently listening on `endpoint`.
    Unavailable,
    /// Running daemon reported an incompatible protocol or core version.
    Incompatible {
        protocol_version: u32,
        core_version: String,
    },
    /// Older daemon did not recognize `ipc_mux_boot`; caller should settle via `probe_daemon_health`.
    NeedsVersionProbe,
}

fn parse_mux_boot_mismatch(
    response: &DaemonRpcResponse,
    err: &BistreError,
) -> Option<MuxBootOutcome> {
    if let Some(detail) = err.detail_code.as_deref() {
        if let Some(server_core) = detail.strip_prefix("daemon_core_version_mismatch:") {
            return Some(MuxBootOutcome::Incompatible {
                protocol_version: response.protocol_version,
                core_version: server_core.to_owned(),
            });
        }
        if detail == "unknown_rpc_method" {
            return Some(MuxBootOutcome::NeedsVersionProbe);
        }
        if is_protocol_mismatch_error(err) {
            let server_core = detail
                .split(';')
                .find_map(|part| part.strip_prefix("core="))
                .unwrap_or_default()
                .to_owned();
            return Some(MuxBootOutcome::Incompatible {
                protocol_version: response.protocol_version,
                core_version: server_core,
            });
        }
    }
    None
}

/// Opens one IPC stream, negotiates `ipc_mux_boot` with `(CORE_VERSION, node_window_limit)`,
/// and returns the live multiplexed stream plus inline `BootSnapshotBytes` on version match.
pub(crate) async fn try_mux_boot(
    endpoint: &str,
    node_window_limit: usize,
) -> BistreResult<MuxBootOutcome> {
    let mut stream = match open_daemon_stream_probe(endpoint).await {
        Ok(stream) => stream,
        Err(err) if err.key == DiagnosticKey::DaemonUnavailable && err.detail_code.is_none() => {
            return Ok(MuxBootOutcome::Unavailable);
        }
        Err(err) => return Err(err),
    };
    let params = serde_json::value::to_raw_value(&(CORE_VERSION, node_window_limit))
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ipc_encode"))?;
    let request = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 0,
        method: IPC_MUX_BOOT.to_owned(),
        params,
        binary_body: None,
    };
    write_ipc_frame(&mut stream, &request).await?;
    let response: DaemonRpcResponse = read_ipc_frame_within(&mut stream, IPC_REPLY_TIMEOUT).await?;
    if let Some(err) = response.error.as_ref() {
        if let Some(outcome) = parse_mux_boot_mismatch(&response, err) {
            return Ok(outcome);
        }
        return Err(err.clone());
    }
    if response.protocol_version != IPC_PROTOCOL_VERSION {
        return Ok(MuxBootOutcome::Incompatible {
            protocol_version: response.protocol_version,
            core_version: String::new(),
        });
    }
    match response.binary_payload {
        Some(BinaryRpcPayload::BootSnapshotBytes(boot_snapshot_bytes)) => {
            Ok(MuxBootOutcome::Ready {
                stream,
                boot_snapshot_bytes,
            })
        }
        _ => Err(BistreError::with_detail(
            DiagnosticKey::InternalError,
            "rpc_decode",
        )),
    }
}

async fn settle_incompatible_daemon(
    endpoint: &str,
    dir: &Path,
    protocol_version: u32,
    core_version: &str,
) -> BistreResult<()> {
    match compare_daemon_version(
        protocol_version,
        core_version,
        IPC_PROTOCOL_VERSION,
        CORE_VERSION,
    ) {
        DaemonVersionRelation::Compatible => Ok(()),
        DaemonVersionRelation::DaemonOlder => {
            tracing::info!(
                daemon = %core_version,
                protocol = protocol_version,
                app = CORE_VERSION,
                expected_protocol = IPC_PROTOCOL_VERSION,
                "requesting outdated daemon shutdown before restart"
            );
            stop_outdated_daemon(endpoint, Some(dir)).await
        }
        DaemonVersionRelation::DaemonNewer => Err(BistreError::with_detail(
            DiagnosticKey::DaemonUnavailable,
            DAEMON_DOWNGRADE_BLOCKED,
        )),
        DaemonVersionRelation::Unparseable => Err(BistreError::with_detail(
            DiagnosticKey::DaemonUnavailable,
            DAEMON_VERSION_UNPARSEABLE,
        )),
    }
}

pub(crate) async fn ensure_desktop_daemon_mux_boot(
    endpoint: &str,
    dir: &Path,
    daemon_exe: Option<PathBuf>,
    node_window_limit: usize,
) -> BistreResult<(DaemonStream, Vec<u8>, Option<DaemonRelauncher>)> {
    let relaunch = daemon_exe
        .as_ref()
        .map(|exe| detached_daemon_relauncher(exe.clone(), dir.to_path_buf()));
    // Fast path: single connection directly to an already-running compatible daemon.
    if let MuxBootOutcome::Ready {
        stream,
        boot_snapshot_bytes,
    } = try_mux_boot(endpoint, node_window_limit).await?
    {
        return Ok((stream, boot_snapshot_bytes, relaunch));
    }
    let startup_lock = StartupLock::acquire_async(dir.to_path_buf()).await?;
    match try_mux_boot(endpoint, node_window_limit).await? {
        MuxBootOutcome::Ready {
            stream,
            boot_snapshot_bytes,
        } => {
            drop(startup_lock);
            return Ok((stream, boot_snapshot_bytes, relaunch));
        }
        MuxBootOutcome::Incompatible {
            protocol_version,
            core_version,
        } => {
            settle_incompatible_daemon(endpoint, dir, protocol_version, &core_version).await?;
        }
        MuxBootOutcome::NeedsVersionProbe => {
            if probe_daemon_health(endpoint, dir).await?.is_some()
                && let MuxBootOutcome::Ready {
                    stream,
                    boot_snapshot_bytes,
                } = try_mux_boot(endpoint, node_window_limit).await?
            {
                drop(startup_lock);
                return Ok((stream, boot_snapshot_bytes, relaunch));
            }
        }
        MuxBootOutcome::Unavailable => {}
    }
    let Some(exe) = daemon_exe else {
        drop(startup_lock);
        return Err(BistreError::with_detail(
            DiagnosticKey::DaemonUnavailable,
            "daemon_not_running",
        ));
    };
    let booted = spawn_daemon_until_ready(
        #[cfg(unix)]
        endpoint,
        dir,
        DAEMON_LOCK_RETRY_WAIT,
        || bistre_crypto::containment::spawn_detached_daemon(&exe, dir),
        || wait_until_mux_boot_ready(endpoint, node_window_limit, DAEMON_START_WAIT),
    )
    .await;
    drop(startup_lock);
    let Some((stream, boot_snapshot_bytes)) = booted else {
        return Err(BistreError::with_detail(
            DiagnosticKey::DaemonUnavailable,
            "daemon_not_running",
        ));
    };
    Ok((stream, boot_snapshot_bytes, relaunch))
}

async fn wait_until_mux_boot_ready(
    endpoint: &str,
    node_window_limit: usize,
    limit: Duration,
) -> Option<(DaemonStream, Vec<u8>)> {
    let deadline = tokio::time::Instant::now() + limit;
    let mut pause = Duration::from_millis(5);
    loop {
        if let Ok(MuxBootOutcome::Ready {
            stream,
            boot_snapshot_bytes,
        }) = try_mux_boot(endpoint, node_window_limit).await
        {
            return Some((stream, boot_snapshot_bytes));
        }
        if tokio::time::Instant::now() + pause > deadline {
            return None;
        }
        tokio::time::sleep(pause).await;
        pause = (pause * 2).min(Duration::from_millis(50));
    }
}

async fn spawn_daemon_until_ready<F, E, W, Fut, T>(
    #[cfg(unix)] endpoint: &str,
    data_dir: &Path,
    lock_retry_wait: Duration,
    mut spawn_fn: F,
    mut wait_fn: W,
) -> Option<T>
where
    F: FnMut() -> Result<(), E>,
    E: std::fmt::Display,
    W: FnMut() -> Fut,
    Fut: Future<Output = Option<T>>,
{
    #[cfg(unix)]
    if unix_endpoint_is_blocked(endpoint).await {
        tracing::warn!(
            endpoint,
            "local IPC socket path is blocked by a non-socket entry; skipping daemon spawn"
        );
        return None;
    }
    if !writer_lock_is_free(data_dir).await
        && !wait_until_writer_lock_free(data_dir, lock_retry_wait).await
    {
        tracing::debug!("daemon.lock still held before initial spawn");
    }
    for attempt in 0..2_u8 {
        match spawn_fn() {
            Ok(()) => {
                if let Some(ready) = wait_fn().await {
                    return Some(ready);
                }
            }
            Err(err) => {
                tracing::warn!(error = %err, attempt, "daemon could not be started");
                return None;
            }
        }
        if attempt == 0 && wait_until_writer_lock_free(data_dir, lock_retry_wait).await {
            tracing::info!("daemon.lock cleared after contention race; retrying spawn once");
            continue;
        }
        break;
    }
    None
}

#[cfg(unix)]
async fn unix_endpoint_is_blocked(endpoint: &str) -> bool {
    use std::os::unix::fs::FileTypeExt as _;
    let path = PathBuf::from(endpoint);
    match crate::task_spawn::spawn_blocking_erased(move || std::fs::symlink_metadata(&path)).await {
        Ok(Ok(meta)) => !meta.file_type().is_socket(),
        Ok(Err(err)) if err.kind() == std::io::ErrorKind::NotFound => false,
        Ok(Err(err)) => {
            tracing::debug!(error = %err, "Unix IPC endpoint pre-check stat failed");
            false
        }
        Err(err) => {
            tracing::debug!(error = %err, "Unix IPC endpoint pre-check task failed");
            false
        }
    }
}

#[cfg(all(test, unix))]
pub(crate) async fn spawn_daemon_with_retry<F, E>(
    endpoint: &str,
    data_dir: &Path,
    start_wait: Duration,
    lock_retry_wait: Duration,
    spawn_fn: F,
) -> Option<AppHealthSnapshot>
where
    F: FnMut() -> Result<(), E>,
    E: std::fmt::Display,
{
    spawn_daemon_until_ready(endpoint, data_dir, lock_retry_wait, spawn_fn, || {
        wait_until_daemon_ready(endpoint, start_wait)
    })
    .await
}
