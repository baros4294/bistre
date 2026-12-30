//! Protocol-agnostic daemon version handshake and ordered semver comparison.

mod mux_boot;

use bistre_protocol::ThinDeserialize;
use std::cmp::Ordering;
use std::time::Duration;

use bistre_protocol::semver::parse_semver_strict;
use bistre_protocol::{
    AppHealthSnapshot, BistreError, BistreResult, DaemonRpcRequest, DaemonRpcResponse,
    DiagnosticKey, IPC_PROTOCOL_VERSION,
};

use crate::CORE_VERSION;
use crate::client::{
    DAEMON_VERSION_PROBE, IPC_FRAME_TIMEOUT, is_protocol_mismatch_error, open_daemon_stream_probe,
    read_ipc_frame_within, write_ipc_frame,
};

pub(crate) use mux_boot::ensure_desktop_daemon_mux_boot;
#[cfg(all(test, unix))]
pub(crate) use mux_boot::spawn_daemon_with_retry;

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

/// Returns `true` when `err` indicates no daemon is listening on the local IPC endpoint.
///
/// Auth failures (`ipc_server_foreign_user`, `ipc_peer_cred`), timeouts (`ipc_timeout`), and
/// protocol errors carry a detail code and must fail closed instead of looking absent.
pub(crate) fn is_daemon_absent_error(err: &BistreError) -> bool {
    err.key == DiagnosticKey::DaemonUnavailable && err.detail_code.is_none()
}

/// Returns `true` when `err` indicates a local IPC peer-identity or authentication violation.
pub(crate) fn is_handshake_auth_error(err: &BistreError) -> bool {
    matches!(
        err.detail_code.as_deref(),
        Some("ipc_server_foreign_user" | "ipc_peer_cred")
    )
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
    probe_handshake_within(endpoint, IPC_FRAME_TIMEOUT).await
}

/// Probes the daemon handshake with an explicit timeout covering both frame write and reply read.
pub(crate) async fn probe_handshake_within(
    endpoint: &str,
    timeout: Duration,
) -> BistreResult<DaemonHandshake> {
    let mut stream = open_daemon_stream_probe(endpoint).await?;
    let request = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 0,
        method: DAEMON_VERSION_PROBE.to_owned(),
        params: Box::default(),
        binary_body: None,
    };
    tokio::time::timeout(timeout, write_ipc_frame(&mut stream, &request))
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_timeout"))??;
    let response: DaemonRpcResponse = read_ipc_frame_within(&mut stream, timeout).await?;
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

#[derive(ThinDeserialize)]
struct VersionProbeWire {
    #[thin_serde(default)]
    protocol_version: Option<u32>,
    core_version: String,
    #[thin_serde(default)]
    health: Option<Box<serde_json::value::RawValue>>,
}

fn parse_version_probe_payload(response: &DaemonRpcResponse) -> BistreResult<DaemonHandshake> {
    let wire: VersionProbeWire = serde_json::from_str(response.payload.get())
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "rpc_decode"))?;
    if let Some(body_protocol) = wire.protocol_version
        && body_protocol != response.protocol_version
    {
        return Err(BistreError::with_detail(
            DiagnosticKey::DaemonUnavailable,
            "ipc_protocol_header_mismatch",
        ));
    }
    let health = match wire.health.as_deref() {
        Some(raw) if raw.get() != "null" => {
            match serde_json::from_str::<AppHealthSnapshot>(raw.get()) {
                Ok(snap) => Some(snap),
                Err(err) => {
                    tracing::debug!(error = %err, "version probe health payload decode failed");
                    None
                }
            }
        }
        _ => None,
    };
    Ok(DaemonHandshake {
        protocol_version: response.protocol_version,
        core_version: wire.core_version,
        health,
    })
}

/// Checks whether a compatible daemon answers on `endpoint`, propagating peer-auth errors
/// fail-closed instead of masking them as a missing daemon.
pub(crate) async fn probe_handshake_match(endpoint: &str) -> BistreResult<bool> {
    match probe_handshake(endpoint).await {
        Ok(handshake) => Ok(compare_daemon_version(
            handshake.protocol_version,
            &handshake.core_version,
            IPC_PROTOCOL_VERSION,
            CORE_VERSION,
        ) == DaemonVersionRelation::Compatible),
        Err(err) if is_handshake_auth_error(&err) => Err(err),
        Err(err) => {
            if !is_daemon_absent_error(&err) {
                tracing::debug!(
                    key = err.key.as_key(),
                    detail = err.detail_code.as_deref().unwrap_or(""),
                    "handshake probe failed"
                );
            }
            Ok(false)
        }
    }
}

pub(crate) async fn handshake_matches(endpoint: &str) -> bool {
    match probe_handshake_match(endpoint).await {
        Ok(matched) => matched,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                detail = err.detail_code.as_deref().unwrap_or(""),
                "handshake rejected due to peer authentication failure"
            );
            false
        }
    }
}

#[cfg(test)]
mod tests;
