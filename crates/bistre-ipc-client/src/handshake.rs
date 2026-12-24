//! Protocol-agnostic daemon version handshake and ordered semver comparison.

use std::cmp::Ordering;

use bistre_protocol::semver::parse_semver_strict;
use bistre_protocol::{
    AppHealthSnapshot, BistreError, BistreResult, DaemonRpcRequest, DaemonRpcResponse,
    DiagnosticKey, IPC_PROTOCOL_VERSION,
};

use crate::CORE_VERSION;
use crate::client::{
    DAEMON_VERSION_PROBE, IPC_FRAME_TIMEOUT, is_protocol_mismatch_error, open_daemon_stream_probe,
    read_ipc_frame_within, send_daemon_rpc_probe, write_ipc_frame,
};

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
/// `daemon_version_probe` RPC, falling back to legacy `health` for older daemons.
pub async fn probe_handshake(endpoint: &str) -> BistreResult<DaemonHandshake> {
    let mut stream = open_daemon_stream_probe(endpoint).await?;
    let request = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 0,
        method: DAEMON_VERSION_PROBE.to_owned(),
        params: serde_json::Value::Null,
    };
    write_ipc_frame(&mut stream, &request).await?;
    let response: DaemonRpcResponse =
        match read_ipc_frame_within(&mut stream, IPC_FRAME_TIMEOUT).await {
            Ok(resp) => resp,
            Err(_) => return probe_health_legacy(endpoint).await,
        };
    if let Some(err) = response.error {
        if is_protocol_mismatch_error(&err) {
            return Ok(DaemonHandshake {
                protocol_version: response.protocol_version,
                core_version: String::new(),
                health: None,
            });
        }
        if err.detail_code.as_deref() == Some("unknown_rpc_method") {
            return probe_health_legacy(endpoint).await;
        }
        return Err(err);
    }
    parse_version_probe_payload(&response)
}

fn parse_version_probe_payload(response: &DaemonRpcResponse) -> BistreResult<DaemonHandshake> {
    let protocol_version = response
        .payload
        .get("protocol_version")
        .and_then(serde_json::Value::as_u64)
        .and_then(|v| match u32::try_from(v) {
            Ok(n) => Some(n),
            Err(_) => None,
        })
        .unwrap_or(response.protocol_version);
    let core_version = response
        .payload
        .get("core_version")
        .and_then(serde_json::Value::as_str)
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InternalError, "rpc_decode"))?
        .to_owned();
    let health = response
        .payload
        .get("health")
        .filter(|v| !v.is_null())
        .and_then(
            |v| match serde_json::from_value::<AppHealthSnapshot>(v.clone()) {
                Ok(snap) => Some(snap),
                Err(_) => None,
            },
        );
    Ok(DaemonHandshake {
        protocol_version,
        core_version,
        health,
    })
}

pub(crate) async fn probe_health_legacy(endpoint: &str) -> BistreResult<DaemonHandshake> {
    let request = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 0,
        method: "health".to_owned(),
        params: serde_json::Value::Null,
    };
    let response = send_daemon_rpc_probe(endpoint, request, IPC_FRAME_TIMEOUT).await?;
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
    if response.protocol_version != IPC_PROTOCOL_VERSION {
        return Ok(DaemonHandshake {
            protocol_version: response.protocol_version,
            core_version: String::new(),
            health: None,
        });
    }
    let health: AppHealthSnapshot = serde_json::from_value(response.payload)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "rpc_decode"))?;
    let core_version = health.core_version.clone();
    Ok(DaemonHandshake {
        protocol_version: response.protocol_version,
        core_version,
        health: Some(health),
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

/// Fast-path probe returning the inline health snapshot when a compatible daemon is already
/// listening on `endpoint`, allowing `open_desktop` to skip `StartupLock` filesystem I/O.
pub(crate) async fn probe_compatible_daemon_health(endpoint: &str) -> Option<AppHealthSnapshot> {
    let Ok(handshake) = probe_handshake(endpoint).await else {
        return None;
    };
    let compatible = compare_daemon_version(
        handshake.protocol_version,
        &handshake.core_version,
        IPC_PROTOCOL_VERSION,
        CORE_VERSION,
    ) == DaemonVersionRelation::Compatible;
    if compatible { handshake.health } else { None }
}
