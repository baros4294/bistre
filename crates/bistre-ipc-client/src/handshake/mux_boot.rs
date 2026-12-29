//! Single-connection `ipc_mux_boot` handshake, version settling, and readiness-gated spawn.

use std::future::Future;
use std::path::{Path, PathBuf};
use std::time::Duration;

use bistre_crypto::containment::{
    DaemonReadiness, DaemonReadinessOutcome, spawn_detached_daemon_with_readiness,
};
#[cfg(all(test, unix))]
use bistre_protocol::AppHealthSnapshot;
use bistre_protocol::{
    BinaryRpcPayload, BistreError, BistreResult, DaemonRpcRequest, DaemonRpcResponse,
    DiagnosticKey, IPC_PROTOCOL_VERSION,
};

use super::{
    DaemonVersionRelation, compare_daemon_version, is_daemon_absent_error, is_handshake_auth_error,
};
use crate::client::{
    DaemonStream, IPC_FRAME_TIMEOUT, IPC_MUX_BOOT, IPC_REPLY_TIMEOUT, is_protocol_mismatch_error,
    open_daemon_stream_probe, read_ipc_frame_within, write_ipc_frame,
};
use crate::locks::{
    DAEMON_DOWNGRADE_BLOCKED, DAEMON_START_WAIT, DAEMON_VERSION_UNPARSEABLE, StartupLock,
    detached_daemon_relauncher, probe_daemon_health, stop_outdated_daemon,
    wait_until_writer_lock_free,
};
#[cfg(all(test, unix))]
use crate::locks::{inspect_spawn_preflight, wait_until_daemon_ready};
use crate::{CORE_VERSION, DaemonRelauncher};

/// Bounded grace period waiting for `daemon.lock` to clear before performing one spawn retry.
const DAEMON_LOCK_RETRY_WAIT: Duration = Duration::from_secs(2);

/// Outcome of a single-connection `ipc_mux_boot` handshake against a running daemon.
#[derive(Debug)]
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

pub(super) fn parse_mux_boot_mismatch(
    response: &DaemonRpcResponse,
    err: &BistreError,
) -> Option<MuxBootOutcome> {
    let detail = err.detail_code.as_deref()?;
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
    None
}

/// Opens one IPC stream, negotiates `ipc_mux_boot` with `(CORE_VERSION, node_window_limit)`,
/// and returns the live multiplexed stream plus inline `BootSnapshotBytes` on version match.
pub(crate) async fn try_mux_boot(
    endpoint: &str,
    node_window_limit: usize,
) -> BistreResult<MuxBootOutcome> {
    try_mux_boot_within(
        endpoint,
        node_window_limit,
        IPC_FRAME_TIMEOUT,
        IPC_REPLY_TIMEOUT,
    )
    .await
}

pub(super) async fn try_mux_boot_within(
    endpoint: &str,
    node_window_limit: usize,
    write_timeout: Duration,
    reply_timeout: Duration,
) -> BistreResult<MuxBootOutcome> {
    let mut stream = match open_daemon_stream_probe(endpoint).await {
        Ok(stream) => stream,
        Err(err) if is_daemon_absent_error(&err) => return Ok(MuxBootOutcome::Unavailable),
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
    tokio::time::timeout(write_timeout, write_ipc_frame(&mut stream, &request))
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_timeout"))??;
    let response: DaemonRpcResponse = read_ipc_frame_within(&mut stream, reply_timeout).await?;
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

async fn settle_mux_boot_outcome(
    endpoint: &str,
    dir: &Path,
    node_window_limit: usize,
    outcome: MuxBootOutcome,
) -> BistreResult<Option<(DaemonStream, Vec<u8>)>> {
    match outcome {
        MuxBootOutcome::Ready {
            stream,
            boot_snapshot_bytes,
        } => Ok(Some((stream, boot_snapshot_bytes))),
        MuxBootOutcome::Incompatible {
            protocol_version,
            core_version,
        } => {
            settle_incompatible_daemon(endpoint, dir, protocol_version, &core_version).await?;
            Ok(None)
        }
        MuxBootOutcome::NeedsVersionProbe => {
            if probe_daemon_health(endpoint, dir).await?.is_some()
                && let MuxBootOutcome::Ready {
                    stream,
                    boot_snapshot_bytes,
                } = try_mux_boot(endpoint, node_window_limit).await?
            {
                return Ok(Some((stream, boot_snapshot_bytes)));
            }
            Ok(None)
        }
        MuxBootOutcome::Unavailable => Ok(None),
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
    let first_outcome = try_mux_boot(endpoint, node_window_limit).await?;
    if let MuxBootOutcome::Ready {
        stream,
        boot_snapshot_bytes,
    } = first_outcome
    {
        return Ok((stream, boot_snapshot_bytes, relaunch));
    }
    let preflight = StartupLock::acquire_preflight_async(
        dir.to_path_buf(),
        #[cfg(unix)]
        endpoint.to_owned(),
    )
    .await?;
    let locked_outcome = if preflight.contended || !preflight.writer_lock_free {
        try_mux_boot(endpoint, node_window_limit).await?
    } else {
        first_outcome
    };
    let settled_outdated = !matches!(locked_outcome, MuxBootOutcome::Unavailable);
    if let Some((stream, boot_snapshot_bytes)) =
        settle_mux_boot_outcome(endpoint, dir, node_window_limit, locked_outcome).await?
    {
        drop(preflight.lock);
        return Ok((stream, boot_snapshot_bytes, relaunch));
    }
    let Some(exe) = daemon_exe else {
        drop(preflight.lock);
        return Err(BistreError::with_detail(
            DiagnosticKey::DaemonUnavailable,
            "daemon_not_running",
        ));
    };
    let writer_lock_free = preflight.writer_lock_free || settled_outdated;
    let booted = spawn_daemon_until_ready(
        #[cfg(unix)]
        preflight.endpoint_blocked,
        writer_lock_free,
        dir,
        DAEMON_LOCK_RETRY_WAIT,
        || spawn_detached_daemon_with_readiness(&exe, dir),
        |readiness| {
            connect_after_readiness(endpoint, node_window_limit, readiness, DAEMON_START_WAIT)
        },
    )
    .await;
    drop(preflight.lock);
    let Some((stream, boot_snapshot_bytes)) = booted? else {
        return Err(BistreError::with_detail(
            DiagnosticKey::DaemonUnavailable,
            "daemon_not_running",
        ));
    };
    Ok((stream, boot_snapshot_bytes, relaunch))
}

#[cfg(all(unix, not(target_os = "android")))]
async fn wait_for_daemon_readiness(
    readiness: DaemonReadiness,
    limit: Duration,
) -> DaemonReadinessOutcome {
    use tokio::io::AsyncReadExt as _;
    let Ok(mut rx) = tokio::net::unix::pipe::Receiver::from_owned_fd(readiness.into_read_fd())
    else {
        return DaemonReadinessOutcome::ExitedEarly;
    };
    let mut byte = [0_u8; 1];
    match tokio::time::timeout(limit, rx.read(&mut byte)).await {
        Ok(Ok(1)) if byte[0] == bistre_crypto::containment::DAEMON_READY_BYTE => {
            DaemonReadinessOutcome::Ready
        }
        Ok(_) => DaemonReadinessOutcome::ExitedEarly,
        Err(_) => DaemonReadinessOutcome::TimedOut,
    }
}

#[cfg(not(all(unix, not(target_os = "android"))))]
async fn wait_for_daemon_readiness(
    readiness: DaemonReadiness,
    limit: Duration,
) -> DaemonReadinessOutcome {
    match crate::task_spawn::spawn_blocking_erased(move || readiness.wait_timeout(limit)).await {
        Ok(outcome) => outcome,
        Err(_) => DaemonReadinessOutcome::ExitedEarly,
    }
}

async fn connect_after_readiness(
    endpoint: &str,
    node_window_limit: usize,
    readiness: DaemonReadiness,
    limit: Duration,
) -> BistreResult<Option<(DaemonStream, Vec<u8>)>> {
    match wait_for_daemon_readiness(readiness, limit).await {
        DaemonReadinessOutcome::Ready | DaemonReadinessOutcome::ExitedEarly => {
            match try_mux_boot(endpoint, node_window_limit).await {
                Ok(MuxBootOutcome::Ready {
                    stream,
                    boot_snapshot_bytes,
                }) => Ok(Some((stream, boot_snapshot_bytes))),
                Ok(_) => Ok(None),
                Err(err) if is_handshake_auth_error(&err) => Err(err),
                Err(err) => {
                    tracing::debug!(
                        key = err.key.as_key(),
                        detail = err.detail_code.as_deref().unwrap_or(""),
                        "post-readiness mux boot attempt failed"
                    );
                    Ok(None)
                }
            }
        }
        DaemonReadinessOutcome::TimedOut => Ok(None),
    }
}

async fn spawn_daemon_until_ready<S, F, E, W, Fut, T>(
    #[cfg(unix)] endpoint_blocked: bool,
    writer_lock_free: bool,
    data_dir: &Path,
    lock_retry_wait: Duration,
    mut spawn_fn: F,
    mut wait_fn: W,
) -> BistreResult<Option<T>>
where
    F: FnMut() -> Result<S, E>,
    E: std::fmt::Display,
    W: FnMut(S) -> Fut,
    Fut: Future<Output = BistreResult<Option<T>>>,
{
    #[cfg(unix)]
    if endpoint_blocked {
        tracing::warn!(
            "local IPC socket path is blocked by a non-socket entry; skipping daemon spawn"
        );
        return Ok(None);
    }
    if !writer_lock_free && !wait_until_writer_lock_free(data_dir, lock_retry_wait).await {
        tracing::debug!("daemon.lock still held before initial spawn");
    }
    for attempt in 0..2_u8 {
        match spawn_fn() {
            Ok(state) => {
                if let Some(ready) = wait_fn(state).await? {
                    return Ok(Some(ready));
                }
            }
            Err(err) => {
                tracing::warn!(error = %err, attempt, "daemon could not be started");
                return Ok(None);
            }
        }
        if attempt == 0 && wait_until_writer_lock_free(data_dir, lock_retry_wait).await {
            tracing::info!("daemon.lock cleared after contention race; retrying spawn once");
            continue;
        }
        break;
    }
    Ok(None)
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
    let (endpoint_blocked, writer_lock_free) = inspect_spawn_preflight(data_dir, endpoint).await;
    match spawn_daemon_until_ready(
        endpoint_blocked,
        writer_lock_free,
        data_dir,
        lock_retry_wait,
        spawn_fn,
        |()| async { Ok(wait_until_daemon_ready(endpoint, start_wait).await) },
    )
    .await
    {
        Ok(ready) => ready,
        Err(err) => {
            tracing::debug!(key = err.key.as_key(), "spawn_daemon_with_retry failed");
            None
        }
    }
}
