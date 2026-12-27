//! The daemon's side of one IPC connection: answer one call from the RPC table, or stream
//! events to an attached app (ADR-0003).

use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicI64, AtomicU64, AtomicUsize, Ordering};
use std::task::Poll;

use bistre_protocol::{
    BinaryRpcPayload, BistreError, BistreResult, DaemonRpcRequest, DaemonRpcResponse,
    DiagnosticKey, IPC_PROTOCOL_VERSION, shrink_scratch_if_idle,
};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::{Notify, watch};

#[cfg(test)]
pub(crate) use super::daemon_events::MAX_REPLAY_EVENTS;
use super::daemon_events::handle_subscribe_rpc;
use crate::EngineClient;
use crate::engine_rpc::{SUBSCRIBE_EVENTS, dispatch_engine_rpc};
use crate::ipc_client::{
    DAEMON_SHUTDOWN, DAEMON_VERSION_PROBE, IPC_MUX_BOOT, IPC_MUX_OPEN, read_ipc_frame,
    write_ipc_frame, write_ipc_frame_with_buf,
};
use crate::ipc_pool::PersistentFrameReader;
use crate::tool_spill::err_invalid;

/// Maximum concurrent multiplexed unary RPCs accepted on one persistent IPC connection.
const MAX_INFLIGHT_PER_CONN: usize = 16;

/// Monotonic daemon startup epoch counter (seeded with Unix ms and strictly incremented on ties).
static NEXT_DAEMON_EPOCH: AtomicU64 = AtomicU64::new(0);

fn next_daemon_epoch() -> u64 {
    let now_ms = u64::try_from(crate::turn_context::utc_now_unix_ms().max(1)).unwrap_or(1);
    let prev = NEXT_DAEMON_EPOCH.update(Ordering::AcqRel, Ordering::Acquire, |prev| {
        now_ms.max(prev.saturating_add(1))
    });
    now_ms.max(prev.saturating_add(1))
}

/// How many apps hold an event subscription plus recent unary RPC activity.
/// An app is attached while its stream is open; unary RPCs always refresh `last_activity_ms`
/// and wake state-transition waiters via `notify_waiters()` when no app is attached.
/// Also carries the daemon instance's monotonic `daemon_epoch`.
#[derive(Debug)]
pub struct AttachedApps {
    daemon_epoch: u64,
    count: AtomicUsize,
    last_activity_ms: AtomicI64,
    changed: Notify,
}

impl Default for AttachedApps {
    fn default() -> Self {
        Self::with_epoch(next_daemon_epoch())
    }
}

impl AttachedApps {
    /// Creates an [`AttachedApps`] tracker bound to an explicit monotonic daemon epoch.
    #[must_use]
    pub fn with_epoch(daemon_epoch: u64) -> Self {
        Self {
            daemon_epoch: daemon_epoch.max(1),
            count: AtomicUsize::new(0),
            last_activity_ms: AtomicI64::new(0),
            changed: Notify::new(),
        }
    }

    /// Returns this daemon instance's monotonic startup epoch identifier.
    #[must_use]
    pub const fn daemon_epoch(&self) -> u64 {
        self.daemon_epoch
    }
    /// Whether any app is attached.
    pub fn any(&self) -> bool {
        self.count.load(Ordering::SeqCst) > 0
    }

    /// Timestamp (Unix ms) of the latest attach, detach, or unary RPC activity.
    pub fn last_activity_ms(&self) -> i64 {
        self.last_activity_ms.load(Ordering::Acquire)
    }

    /// Records unary RPC activity and wakes state-transition waiters when no app is attached.
    pub fn touch_activity(&self) {
        self.last_activity_ms
            .store(crate::turn_context::utc_now_unix_ms(), Ordering::Release);
        if self.count.load(Ordering::SeqCst) == 0 {
            self.changed.notify_waiters();
        }
    }

    /// Wakes when an app attaches, detaches, or sends unattached unary RPC activity.
    pub fn changed(&self) -> &Notify {
        &self.changed
    }

    pub(crate) fn attach(&self) -> AttachGuard<'_> {
        self.count.fetch_add(1, Ordering::SeqCst);
        self.last_activity_ms
            .store(crate::turn_context::utc_now_unix_ms(), Ordering::Release);
        self.changed.notify_waiters();
        AttachGuard(self)
    }
}

pub(crate) struct AttachGuard<'a>(&'a AttachedApps);

impl Drop for AttachGuard<'_> {
    fn drop(&mut self) {
        self.0.count.fetch_sub(1, Ordering::SeqCst);
        self.0
            .last_activity_ms
            .store(crate::turn_context::utc_now_unix_ms(), Ordering::Release);
        self.0.changed.notify_waiters();
    }
}

/// Serves one connection: reads one request, validates `protocol_version`, then answers it once
/// or, for [`SUBSCRIBE_EVENTS`], streams events until the app leaves.
pub async fn serve_ipc_connection<S>(engine: &dyn EngineClient, stream: S, apps: &AttachedApps)
where
    S: AsyncRead + AsyncWrite + Unpin + Send,
{
    serve_ipc_connection_with_shutdown(engine, stream, apps, None, None).await;
}

/// Same as [`serve_ipc_connection`], additionally wiring authenticated [`DAEMON_SHUTDOWN`] RPCs
/// and graceful shutdown interruption for open event streams (`D5-5`).
pub async fn serve_ipc_connection_with_shutdown<S>(
    engine: &dyn EngineClient,
    mut stream: S,
    apps: &AttachedApps,
    shutdown_trigger: Option<&watch::Sender<bool>>,
    shutdown_rx: Option<watch::Receiver<bool>>,
) where
    S: AsyncRead + AsyncWrite + Unpin + Send,
{
    let request = match read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await {
        Ok(request) => request,
        Err(err) => {
            tracing::debug!(key = err.key.as_key(), "IPC request unreadable");
            return;
        }
    };
    let request_id = request.request_id;
    // Allow authenticated `daemon_shutdown` even across minor protocol skew so upgrades stop old daemons cleanly.
    if request.method == DAEMON_SHUTDOWN {
        handle_shutdown_rpc(&mut stream, request_id, apps, shutdown_trigger).await;
        return;
    }
    // Read-only, protocol-agnostic version and health probe (never resets the idle timer).
    if request.method == DAEMON_VERSION_PROBE {
        handle_version_probe_rpc(engine, &mut stream, request_id).await;
        return;
    }
    // Fused startup handshake: verify protocol + core version, return BootSnapshotBytes, and
    // promote the same stream directly into multiplexed unary mode.
    if request.method == IPC_MUX_BOOT {
        handle_mux_boot_rpc(
            engine,
            stream,
            &request,
            apps,
            shutdown_trigger,
            shutdown_rx,
        )
        .await;
        return;
    }
    if request.protocol_version != IPC_PROTOCOL_VERSION {
        reject_protocol_mismatch(&mut stream, &request).await;
        return;
    }
    if request.method == SUBSCRIBE_EVENTS {
        handle_subscribe_rpc(engine, stream, &request.params, apps, shutdown_rx).await;
        return;
    }
    if request.method == IPC_MUX_OPEN {
        let ack = ok_response(
            request_id,
            serde_json::value::RawValue::from_string("true".to_owned())
                .unwrap_or_else(|_| Box::default()),
        );
        if write_ipc_frame(&mut stream, &ack).await.is_ok() {
            serve_multiplexed_unary(engine, stream, apps, shutdown_trigger, shutdown_rx).await;
        }
        return;
    }
    // Single-shot unary RPC path (100% backward-compatible with legacy callers).
    let (resp_id, response) = spawn_unary_future(engine, request, apps).await;
    let mut scratch = Vec::new();
    write_unary_response(&mut stream, resp_id, response, &mut scratch).await;
}

type InflightRpc<'a> = Pin<Box<dyn Future<Output = (u64, DaemonRpcResponse)> + Send + 'a>>;

fn encode_bin_slice<T>(
    items: &[T],
    encode: fn(&[T], &mut Vec<u8>) -> BistreResult<()>,
) -> BistreResult<Vec<u8>> {
    let mut out = Vec::new();
    encode(items, &mut out)?;
    Ok(out)
}

async fn try_dispatch_binary_rpc(
    engine: &dyn EngineClient,
    method: &str,
    params: &serde_json::value::RawValue,
) -> Option<BistreResult<BinaryRpcPayload>> {
    let parse_err = || err_invalid("rpc_params");
    match method {
        "list_threads" => {
            let Ok((workspace_id,)) = serde_json::from_str::<(Option<String>,)>(params.get())
            else {
                return Some(Err(parse_err()));
            };
            Some(
                engine
                    .list_threads(workspace_id)
                    .await
                    .and_then(|t| encode_bin_slice(&t, bistre_protocol::encode_thread_summaries))
                    .map(BinaryRpcPayload::ThreadsBytes),
            )
        }
        "list_threads_page" => {
            let Ok((workspace_id, limit, offset)) =
                serde_json::from_str::<(Option<String>, usize, usize)>(params.get())
            else {
                return Some(Err(parse_err()));
            };
            Some(
                engine
                    .list_threads_page(workspace_id, limit, offset)
                    .await
                    .and_then(|t| encode_bin_slice(&t, bistre_protocol::encode_thread_summaries))
                    .map(BinaryRpcPayload::ThreadsBytes),
            )
        }
        "list_nodes" => {
            let Ok((thread_id,)) = serde_json::from_str::<(String,)>(params.get()) else {
                return Some(Err(parse_err()));
            };
            Some(
                engine
                    .list_nodes(thread_id)
                    .await
                    .and_then(|n| encode_bin_slice(&n, bistre_protocol::encode_projected_nodes))
                    .map(BinaryRpcPayload::ProjectedNodesBytes),
            )
        }
        "list_nodes_window" => {
            let Ok((thread_id, before_node_id, limit)) =
                serde_json::from_str::<(String, Option<String>, usize)>(params.get())
            else {
                return Some(Err(parse_err()));
            };
            Some(
                engine
                    .list_nodes_window(thread_id, before_node_id, limit)
                    .await
                    .and_then(|n| encode_bin_slice(&n, bistre_protocol::encode_projected_nodes))
                    .map(BinaryRpcPayload::ProjectedNodesBytes),
            )
        }
        "list_nodes_window_around" => {
            let Ok((thread_id, anchor_node_id, before, after)) =
                serde_json::from_str::<(String, String, u32, u32)>(params.get())
            else {
                return Some(Err(parse_err()));
            };
            Some(
                engine
                    .list_nodes_window_around(thread_id, anchor_node_id, before, after)
                    .await
                    .and_then(|n| encode_bin_slice(&n, bistre_protocol::encode_projected_nodes))
                    .map(BinaryRpcPayload::ProjectedNodesBytes),
            )
        }
        "list_pinned_nodes" => {
            let Ok((thread_id,)) = serde_json::from_str::<(String,)>(params.get()) else {
                return Some(Err(parse_err()));
            };
            Some(
                engine
                    .list_pinned_nodes(thread_id)
                    .await
                    .and_then(|n| encode_bin_slice(&n, bistre_protocol::encode_projected_nodes))
                    .map(BinaryRpcPayload::ProjectedNodesBytes),
            )
        }
        "list_tree_outline" => {
            let Ok((thread_id,)) = serde_json::from_str::<(String,)>(params.get()) else {
                return Some(Err(parse_err()));
            };
            Some(
                engine
                    .list_tree_outline(thread_id)
                    .await
                    .and_then(|o| encode_bin_slice(&o, bistre_protocol::encode_tree_outline))
                    .map(BinaryRpcPayload::TreeOutlineBytes),
            )
        }
        _ => try_dispatch_binary_projection_rpc(engine, method, params).await,
    }
}

async fn try_dispatch_binary_projection_rpc(
    engine: &dyn EngineClient,
    method: &str,
    params: &serde_json::value::RawValue,
) -> Option<BistreResult<BinaryRpcPayload>> {
    let parse_err = || err_invalid("rpc_params");
    match method {
        "get_thread_render_projection" => {
            let Ok((req,)) =
                serde_json::from_str::<(bistre_protocol::RenderProjectionRequest,)>(params.get())
            else {
                return Some(Err(parse_err()));
            };
            Some(
                engine
                    .get_thread_render_projection(req)
                    .await
                    .and_then(|proj| bistre_protocol::encode_render_projection(&proj))
                    .map(BinaryRpcPayload::RenderProjectionBytes),
            )
        }
        "get_settings_projection" => Some(
            engine
                .get_settings_projection()
                .await
                .and_then(|proj| bistre_protocol::encode_settings_projection(&proj))
                .map(BinaryRpcPayload::SettingsProjectionBytes),
        ),
        "apply_setting_mutation" => {
            let Ok((mutation,)) =
                serde_json::from_str::<(bistre_protocol::SettingMutation,)>(params.get())
            else {
                return Some(Err(parse_err()));
            };
            Some(
                engine
                    .apply_setting_mutation(mutation)
                    .await
                    .and_then(|res| bistre_protocol::encode_setting_mutation_result(&res))
                    .map(BinaryRpcPayload::SettingMutationResultBytes),
            )
        }
        "boot_snapshot" => {
            let Ok((node_window_limit,)) = serde_json::from_str::<(usize,)>(params.get()) else {
                return Some(Err(parse_err()));
            };
            Some(
                engine
                    .boot_snapshot(node_window_limit)
                    .await
                    .and_then(|snap| bistre_protocol::encode_boot_snapshot_ui(&snap))
                    .map(BinaryRpcPayload::BootSnapshotBytes),
            )
        }
        "load_thread_snapshot" => {
            let Ok((req,)) =
                serde_json::from_str::<(bistre_protocol::ThreadSnapshotRequest,)>(params.get())
            else {
                return Some(Err(parse_err()));
            };
            Some(
                engine
                    .load_thread_snapshot(req)
                    .await
                    .and_then(|snap| bistre_protocol::encode_thread_snapshot_ui(&snap))
                    .map(BinaryRpcPayload::ThreadSnapshotBytes),
            )
        }
        "unfold_branch" => {
            let Ok((req,)) =
                serde_json::from_str::<(bistre_protocol::UnfoldBranchRequest,)>(params.get())
            else {
                return Some(Err(parse_err()));
            };
            Some(
                engine
                    .unfold_branch(req)
                    .await
                    .and_then(|res| bistre_protocol::encode_unfold_branch_response(&res))
                    .map(BinaryRpcPayload::UnfoldBranchBytes),
            )
        }
        _ => {
            crate::engine::bin_rpc::try_dispatch_binary_record_rpc(engine, method, params.get())
                .await
        }
    }
}

fn spawn_unary_future<'a>(
    engine: &'a dyn EngineClient,
    request: DaemonRpcRequest,
    apps: &'a AttachedApps,
) -> InflightRpc<'a> {
    // Passive liveness probes (`health`) must not reset the active-scoped idle timer; real app
    // unary RPCs touch activity and wake all waiters.
    if request.method != "health" {
        apps.touch_activity();
    }
    let request_id = request.request_id;
    Box::pin(async move {
        if let Some(res) = try_dispatch_binary_rpc(engine, &request.method, &request.params).await {
            let response = match res {
                Ok(payload) => DaemonRpcResponse::ok_binary(request_id, payload),
                Err(err) => error_response(request_id, err),
            };
            return (request_id, response);
        }
        let dispatched =
            match crate::daemon::host_rpc::try_dispatch_host_rpc(&request.method, &request.params)
                .await
            {
                Some(res) => res,
                None => dispatch_engine_rpc(engine, &request.method, &request.params).await,
            };
        let response = match dispatched {
            Ok(payload) => ok_response(request_id, payload),
            Err(err) => error_response(request_id, err),
        };
        (request_id, response)
    })
}

async fn poll_next_completed(inflight: &mut Vec<InflightRpc<'_>>) -> (u64, DaemonRpcResponse) {
    std::future::poll_fn(|cx| {
        for idx in 0..inflight.len() {
            if let Some(fut) = inflight.get_mut(idx)
                && let Poll::Ready(done) = fut.as_mut().poll(cx)
            {
                drop(inflight.swap_remove(idx));
                return Poll::Ready(done);
            }
        }
        Poll::Pending
    })
    .await
}

pub(super) async fn wait_shutdown_signal(shutdown_rx: &mut Option<watch::Receiver<bool>>) {
    let Some(rx) = shutdown_rx.as_mut() else {
        return std::future::pending::<()>().await;
    };
    if !*rx.borrow() && rx.changed().await.is_err() {
        tracing::debug!("shutdown watch channel closed");
    }
}

/// Serves multiplexed unary RPC frames over an opted-in persistent connection using a
/// cancel-safe frame reader until EOF, shutdown while idle, or a protocol error.
async fn serve_multiplexed_unary<S>(
    engine: &dyn EngineClient,
    stream: S,
    apps: &AttachedApps,
    shutdown_trigger: Option<&watch::Sender<bool>>,
    mut shutdown_rx: Option<watch::Receiver<bool>>,
) where
    S: AsyncRead + AsyncWrite + Unpin + Send,
{
    let (mut reader, mut writer) = tokio::io::split(stream);
    let mut frame_reader = PersistentFrameReader::default();
    let mut write_scratch = Vec::new();
    let mut inflight: Vec<InflightRpc<'_>> = Vec::with_capacity(MAX_INFLIGHT_PER_CONN);
    let mut reader_eof = false;

    loop {
        if inflight.is_empty() && reader_eof {
            break;
        }
        let can_read = !reader_eof && inflight.len() < MAX_INFLIGHT_PER_CONN;
        tokio::select! {
            done = poll_next_completed(&mut inflight), if !inflight.is_empty() => {
                let (request_id, response) = done;
                if !write_unary_response(&mut writer, request_id, response, &mut write_scratch).await {
                    break;
                }
                if inflight.is_empty() {
                    shrink_scratch_if_idle(&mut write_scratch);
                    frame_reader.shrink_idle();
                }
            }
            next = frame_reader.read_next::<_, DaemonRpcRequest>(&mut reader), if can_read => {
                match next {
                    Ok(Some(req)) => {
                        if req.method == DAEMON_SHUTDOWN {
                            handle_shutdown_rpc(&mut writer, req.request_id, apps, shutdown_trigger).await;
                            reader_eof = true;
                        } else if req.protocol_version != IPC_PROTOCOL_VERSION {
                            reject_protocol_mismatch(&mut writer, &req).await;
                            reader_eof = true;
                        } else if req.method == SUBSCRIBE_EVENTS {
                            let err = err_invalid("subscribe_on_unary_conn");
                            if !write_unary_response(&mut writer, req.request_id, error_response(req.request_id, err), &mut write_scratch).await {
                                break;
                            }
                            reader_eof = true;
                        } else {
                            inflight.push(spawn_unary_future(engine, req, apps));
                        }
                    }
                    Ok(None) => reader_eof = true,
                    Err(err) => {
                        tracing::debug!(key = err.key.as_key(), "persistent IPC read ended");
                        reader_eof = true;
                    }
                }
            }
            () = wait_shutdown_signal(&mut shutdown_rx), if inflight.is_empty() => {
                break;
            }
        }
    }
}

#[derive(serde::Serialize)]
struct VersionProbePayload<'a> {
    protocol_version: u32,
    core_version: &'a str,
    health: Option<bistre_protocol::AppHealthSnapshot>,
}

async fn handle_mux_boot_rpc<S>(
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
        if let Err(write_err) = write_ipc_frame(&mut stream, &error_response(request_id, err)).await
        {
            crate::events::debug_err(&write_err, "mux boot protocol mismatch write failed");
        }
        return;
    }
    let Ok((client_core, node_window_limit)) =
        serde_json::from_str::<(String, usize)>(request.params.get())
    else {
        let err = err_invalid("rpc_params");
        if let Err(write_err) = write_ipc_frame(&mut stream, &error_response(request_id, err)).await
        {
            crate::events::debug_err(&write_err, "mux boot invalid params write failed");
        }
        return;
    };
    if client_core != server_core {
        let err = BistreError::with_detail(
            DiagnosticKey::DaemonUnavailable,
            format!("daemon_core_version_mismatch:{server_core}"),
        );
        if let Err(write_err) = write_ipc_frame(&mut stream, &error_response(request_id, err)).await
        {
            crate::events::debug_err(&write_err, "mux boot core mismatch write failed");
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
                write_ipc_frame(&mut stream, &error_response(request_id, err)).await
            {
                crate::events::debug_err(&write_err, "mux boot error response write failed");
            }
        }
    }
}

async fn handle_version_probe_rpc<S>(engine: &dyn EngineClient, stream: &mut S, request_id: u64)
where
    S: AsyncWrite + Unpin + Send,
{
    let health =
        crate::events::ok_or_debug(engine.health().await, "version probe health fetch failed");
    let payload = serde_json::value::to_raw_value(&VersionProbePayload {
        protocol_version: IPC_PROTOCOL_VERSION,
        core_version: env!("CARGO_PKG_VERSION"),
        health,
    })
    .unwrap_or_else(|_| Box::default());
    let resp = DaemonRpcResponse::ok_json(request_id, payload);
    if let Err(err) = write_ipc_frame(stream, &resp).await {
        crate::events::debug_err(&err, "version probe client disconnected early");
    }
}

async fn handle_shutdown_rpc<S>(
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
    if let Err(err) = write_ipc_frame(stream, &resp).await {
        crate::events::debug_err(&err, "shutdown RPC client disconnected early");
    }
}

async fn reject_protocol_mismatch<S>(stream: &mut S, request: &DaemonRpcRequest)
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
        crate::events::warn_err(
            &mismatch,
            "rejected event stream with mismatched protocol version",
        );
        return;
    }
    if let Err(err) = write_ipc_frame(stream, &error_response(request.request_id, mismatch)).await {
        tracing::debug!(key = err.key.as_key(), "mismatch response write failed");
    }
}

async fn write_unary_response<S>(
    stream: &mut S,
    request_id: u64,
    response: DaemonRpcResponse,
    scratch: &mut Vec<u8>,
) -> bool
where
    S: AsyncWrite + Unpin + Send,
{
    if let Err(err) = write_ipc_frame_with_buf(stream, &response, scratch).await {
        // A reply too large for one frame still gets an answer, so the app never waits it out.
        let answered = if err.detail_code.as_deref() == Some("ipc_frame_too_large") {
            write_ipc_frame_with_buf(stream, &error_response(request_id, err), scratch).await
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

fn ok_response(request_id: u64, payload: Box<serde_json::value::RawValue>) -> DaemonRpcResponse {
    DaemonRpcResponse::ok_json(request_id, payload)
}

fn error_response(request_id: u64, err: BistreError) -> DaemonRpcResponse {
    DaemonRpcResponse::from_error(request_id, err)
}
