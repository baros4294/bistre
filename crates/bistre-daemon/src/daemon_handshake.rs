//! Handshake, control-plane RPC handlers, and bounded frame writes for `daemon_serve`.

use bistre_protocol::{
    BinaryIpcFrame, BinaryRpcPayload, BistreError, BistreResult, DaemonRpcRequest,
    DaemonRpcResponse, DiagnosticKey, IPC_PROTOCOL_VERSION,
};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::watch;

use super::daemon_serve::{AttachedApps, serve_multiplexed_unary};
use bistre_core::EngineClient;
use bistre_ipc_client::SUBSCRIBE_EVENTS;
use bistre_ipc_client::client::{IPC_FRAME_TIMEOUT, write_ipc_frame, write_ipc_frame_with_buf};
use bistre_runtime::errors::err_invalid;

#[derive(serde::Serialize)]
struct VersionProbePayload<'a> {
    protocol_version: u32,
    core_version: &'a str,
    health: Option<bistre_protocol::AppHealthSnapshot>,
}

pub(super) async fn write_frame_bounded<S, T>(stream: &mut S, frame: &T) -> BistreResult<()>
where
    S: AsyncWrite + Unpin + Send,
    T: BinaryIpcFrame,
{
    tokio::time::timeout(IPC_FRAME_TIMEOUT, write_ipc_frame(stream, frame))
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_timeout"))?
}

pub(super) async fn handle_mux_boot_rpc<S>(
    engine: &dyn EngineClient,
    mut stream: S,
    request: &DaemonRpcRequest,
    apps: &AttachedApps,
    shutdown_trigger: Option<&watch::Sender<bool>>,
    shutdown_rx: Option<watch::Receiver<bool>>,
) where
    S: AsyncRead + AsyncWrite + Unpin + Send,
{
    let request_id = request.request_id;
    let server_core = env!("CARGO_PKG_VERSION");
    if request.protocol_version != IPC_PROTOCOL_VERSION {
        let err = BistreError::with_detail(
            DiagnosticKey::DaemonUnavailable,
            format!(
                "ipc_protocol_mismatch:client={};server={IPC_PROTOCOL_VERSION};core={server_core}",
                request.protocol_version
            ),
        );
        if let Err(write_err) =
            write_frame_bounded(&mut stream, &error_response(request_id, err)).await
        {
            tracing::debug!(error = %write_err, "mux boot protocol mismatch write failed");
        }
        return;
    }
    let Ok((client_core, node_window_limit)) =
        serde_json::from_str::<(String, usize)>(request.params.get())
    else {
        let err = err_invalid("rpc_params");
        if let Err(write_err) =
            write_frame_bounded(&mut stream, &error_response(request_id, err)).await
        {
            tracing::debug!(error = %write_err, "mux boot invalid params write failed");
        }
        return;
    };
    if client_core != server_core {
        let err = BistreError::with_detail(
            DiagnosticKey::DaemonUnavailable,
            format!("daemon_core_version_mismatch:{server_core}"),
        );
        if let Err(write_err) =
            write_frame_bounded(&mut stream, &error_response(request_id, err)).await
        {
            tracing::debug!(error = %write_err, "mux boot core mismatch write failed");
        }
        return;
    }
    apps.touch_activity();
    let encoded = engine
        .boot_snapshot(node_window_limit)
        .await
        .and_then(|snap| bistre_protocol::encode_boot_snapshot_ui(&snap));
    match encoded {
        Ok(bytes) => {
            let resp = DaemonRpcResponse::ok_binary(
                request_id,
                BinaryRpcPayload::BootSnapshotBytes(bytes),
            );
            let mut scratch = Vec::new();
            if write_unary_response(&mut stream, request_id, resp, &mut scratch).await {
                drop(scratch);
                serve_multiplexed_unary(engine, stream, apps, shutdown_trigger, shutdown_rx).await;
            }
        }
        Err(err) => {
            if let Err(write_err) =
                write_frame_bounded(&mut stream, &error_response(request_id, err)).await
            {
                tracing::debug!(error = %write_err, "mux boot error response write failed");
            }
        }
    }
}

pub(super) async fn handle_version_probe_rpc<S>(
    engine: &dyn EngineClient,
    stream: &mut S,
    request_id: u64,
) where
    S: AsyncWrite + Unpin + Send,
{
    let health = match engine.health().await {
        Ok(h) => Some(h),
        Err(err) => {
            tracing::debug!(error = %err, "version probe health fetch failed");
            None
        }
    };
    let payload = serde_json::value::to_raw_value(&VersionProbePayload {
        protocol_version: IPC_PROTOCOL_VERSION,
        core_version: env!("CARGO_PKG_VERSION"),
        health,
    })
    .unwrap_or_else(|_| Box::default());
    let resp = DaemonRpcResponse::ok_json(request_id, payload);
    if let Err(err) = write_frame_bounded(stream, &resp).await {
        tracing::debug!(error = %err, "version probe client disconnected early");
    }
}

pub(super) async fn handle_shutdown_rpc<S>(
    stream: &mut S,
    request_id: u64,
    apps: &AttachedApps,
    shutdown_trigger: Option<&watch::Sender<bool>>,
) where
    S: AsyncWrite + Unpin + Send,
{
    apps.touch_activity();
    if let Some(tx) = shutdown_trigger
        && let Err(err) = tx.send(true)
    {
        tracing::debug!(%err, "daemon shutdown receiver already dropped");
    }
    let resp = ok_response(
        request_id,
        serde_json::value::RawValue::from_string(r#"{"shutting_down":true}"#.to_owned())
            .unwrap_or_else(|_| Box::default()),
    );
    if let Err(err) = write_frame_bounded(stream, &resp).await {
        tracing::debug!(error = %err, "shutdown RPC client disconnected early");
    }
}

pub(super) async fn reject_protocol_mismatch<S>(stream: &mut S, request: &DaemonRpcRequest)
where
    S: AsyncWrite + Unpin + Send,
{
    let mismatch = BistreError::with_detail(
        DiagnosticKey::DaemonUnavailable,
        format!(
            "ipc_protocol_mismatch:client={};server={IPC_PROTOCOL_VERSION}",
            request.protocol_version
        ),
    );
    if request.method == SUBSCRIBE_EVENTS {
        tracing::warn!(
            error = %mismatch,
            "rejected event stream with mismatched protocol version"
        );
        return;
    }
    if let Err(err) =
        write_frame_bounded(stream, &error_response(request.request_id, mismatch)).await
    {
        tracing::debug!(key = err.key.as_key(), "mismatch response write failed");
    }
}

pub(super) async fn write_unary_response<S>(
    stream: &mut S,
    request_id: u64,
    response: DaemonRpcResponse,
    scratch: &mut Vec<u8>,
) -> bool
where
    S: AsyncWrite + Unpin + Send,
{
    let write_res = tokio::time::timeout(
        IPC_FRAME_TIMEOUT,
        write_ipc_frame_with_buf(stream, &response, scratch),
    )
    .await
    .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_timeout"))
    .and_then(|res| res);
    if let Err(err) = write_res {
        // A reply too large for one frame still gets an answer, so the app never waits it out.
        let answered = if err.detail_code.as_deref() == Some("ipc_frame_too_large") {
            tokio::time::timeout(
                IPC_FRAME_TIMEOUT,
                write_ipc_frame_with_buf(stream, &error_response(request_id, err), scratch),
            )
            .await
            .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_timeout"))
            .and_then(|res| res)
        } else {
            Err(err)
        };
        if let Err(err) = answered {
            tracing::debug!(key = err.key.as_key(), "IPC client left before the reply");
            return false;
        }
    }
    true
}

pub(super) fn ok_response(
    request_id: u64,
    payload: Box<serde_json::value::RawValue>,
) -> DaemonRpcResponse {
    DaemonRpcResponse::ok_json(request_id, payload)
}

pub(super) fn error_response(request_id: u64, err: BistreError) -> DaemonRpcResponse {
    DaemonRpcResponse::from_error(request_id, err)
}
