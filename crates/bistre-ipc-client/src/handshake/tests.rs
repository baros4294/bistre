use super::mux_boot::{MuxBootOutcome, parse_mux_boot_mismatch};
use super::{
    DaemonVersionRelation, compare_daemon_version, is_daemon_absent_error, is_handshake_auth_error,
    parse_version_probe_payload,
};
use bistre_protocol::{BistreError, DaemonRpcResponse, DiagnosticKey, IPC_PROTOCOL_VERSION};

#[cfg(unix)]
use std::time::Duration;

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn parse_version_probe_rejects_envelope_body_protocol_mismatch() -> TestResult {
    let payload = serde_json::value::to_raw_value(&serde_json::json!({
        "protocol_version": IPC_PROTOCOL_VERSION + 1,
        "core_version": crate::CORE_VERSION,
        "health": null,
    }))?;
    let resp = DaemonRpcResponse {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 0,
        payload,
        error: None,
        binary_payload: None,
    };
    let Err(err) = parse_version_probe_payload(&resp) else {
        return Err("mismatched envelope and body protocol_version must fail closed".into());
    };
    assert_eq!(err.key, DiagnosticKey::DaemonUnavailable);
    assert_eq!(
        err.detail_code.as_deref(),
        Some("ipc_protocol_header_mismatch")
    );
    Ok(())
}

#[test]
fn parse_version_probe_handles_malformed_health_without_panicking() -> TestResult {
    let payload = serde_json::value::to_raw_value(&serde_json::json!({
        "protocol_version": IPC_PROTOCOL_VERSION,
        "core_version": "0.1.0",
        "health": { "unexpected": true },
    }))?;
    let resp = DaemonRpcResponse {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 0,
        payload,
        error: None,
        binary_payload: None,
    };
    let parsed = parse_version_probe_payload(&resp)?;
    assert_eq!(parsed.protocol_version, IPC_PROTOCOL_VERSION);
    assert_eq!(parsed.core_version, "0.1.0");
    assert!(parsed.health.is_none());
    Ok(())
}

#[test]
fn error_classifiers_distinguish_absent_vs_auth_and_timeout() {
    let absent = BistreError::new(DiagnosticKey::DaemonUnavailable);
    let foreign =
        BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_server_foreign_user");
    let peer_cred = BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_peer_cred");
    let timeout = BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_timeout");

    assert!(is_daemon_absent_error(&absent));
    assert!(!is_daemon_absent_error(&foreign));
    assert!(!is_daemon_absent_error(&peer_cred));
    assert!(!is_daemon_absent_error(&timeout));

    assert!(!is_handshake_auth_error(&absent));
    assert!(is_handshake_auth_error(&foreign));
    assert!(is_handshake_auth_error(&peer_cred));
    assert!(!is_handshake_auth_error(&timeout));
}

#[test]
fn parse_mux_boot_mismatch_covers_all_detail_variants() {
    let resp = DaemonRpcResponse {
        protocol_version: IPC_PROTOCOL_VERSION + 2,
        request_id: 0,
        payload: Box::default(),
        error: None,
        binary_payload: None,
    };
    let core_err = BistreError::with_detail(
        DiagnosticKey::DaemonUnavailable,
        "daemon_core_version_mismatch:9.9.9",
    );
    assert!(matches!(
        parse_mux_boot_mismatch(&resp, &core_err),
        Some(MuxBootOutcome::Incompatible {
            protocol_version,
            ref core_version,
        }) if protocol_version == IPC_PROTOCOL_VERSION + 2 && core_version == "9.9.9"
    ));

    let unknown_err = BistreError::with_detail(DiagnosticKey::InvalidInput, "unknown_rpc_method");
    assert!(matches!(
        parse_mux_boot_mismatch(&resp, &unknown_err),
        Some(MuxBootOutcome::NeedsVersionProbe)
    ));

    let proto_err = BistreError::with_detail(
        DiagnosticKey::DaemonUnavailable,
        "ipc_protocol_mismatch:client=1;server=3;core=4.5.6",
    );
    assert!(matches!(
        parse_mux_boot_mismatch(&resp, &proto_err),
        Some(MuxBootOutcome::Incompatible {
            protocol_version,
            ref core_version,
        }) if protocol_version == IPC_PROTOCOL_VERSION + 2 && core_version == "4.5.6"
    ));

    let auth_err =
        BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_server_foreign_user");
    assert!(parse_mux_boot_mismatch(&resp, &auth_err).is_none());
}

#[test]
fn spoofed_protocol_mismatch_with_empty_core_fails_closed() {
    assert_eq!(
        compare_daemon_version(
            IPC_PROTOCOL_VERSION,
            "",
            IPC_PROTOCOL_VERSION,
            crate::CORE_VERSION
        ),
        DaemonVersionRelation::Unparseable
    );
}

#[cfg(unix)]
#[tokio::test]
async fn probe_handshake_within_times_out_on_stalled_peer() -> TestResult {
    let dir = tempfile::tempdir()?;
    let endpoint = format!("{}/stalled-probe.sock", dir.path().display());
    let listener = tokio::net::UnixListener::bind(&endpoint)?;
    let server = crate::task_spawn::spawn_erased(async move {
        if let Ok((_stream, _)) = listener.accept().await {
            std::future::pending::<()>().await;
        }
    });

    let Err(err) = super::probe_handshake_within(&endpoint, Duration::from_millis(40)).await else {
        server.abort();
        return Err("stalled peer must time out fail-closed".into());
    };
    assert_eq!(err.key, DiagnosticKey::DaemonUnavailable);
    assert_eq!(err.detail_code.as_deref(), Some("ipc_timeout"));
    server.abort();
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn try_mux_boot_within_times_out_on_stalled_peer() -> TestResult {
    let dir = tempfile::tempdir()?;
    let endpoint = format!("{}/stalled-mux.sock", dir.path().display());
    let listener = tokio::net::UnixListener::bind(&endpoint)?;
    let server = crate::task_spawn::spawn_erased(async move {
        if let Ok((_stream, _)) = listener.accept().await {
            std::future::pending::<()>().await;
        }
    });

    let Err(err) = super::mux_boot::try_mux_boot_within(
        &endpoint,
        16,
        Duration::from_millis(40),
        Duration::from_millis(40),
    )
    .await
    else {
        server.abort();
        return Err("stalled mux boot peer must time out fail-closed".into());
    };
    assert_eq!(err.key, DiagnosticKey::DaemonUnavailable);
    assert_eq!(err.detail_code.as_deref(), Some("ipc_timeout"));
    server.abort();
    Ok(())
}
