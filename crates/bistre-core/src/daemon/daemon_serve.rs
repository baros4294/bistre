//! The daemon's side of one IPC connection: answer one call from the RPC table, or stream
//! events to an attached app (ADR-0003).

use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicI64, AtomicUsize, Ordering};
use std::task::Poll;

use bistre_protocol::{
    BistreError, BistreResult, DaemonEventFrame, DaemonRpcRequest, DaemonRpcResponse,
    DiagnosticKey, EngineEvent, IPC_PROTOCOL_VERSION,
};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite};
use tokio::sync::{Notify, broadcast, watch};

use crate::EngineClient;
use crate::engine_rpc::{SUBSCRIBE_EVENTS, dispatch_engine_rpc};
use crate::ipc_client::{
    DAEMON_SHUTDOWN, IPC_FRAME_TIMEOUT, IPC_HEARTBEAT_INTERVAL, IPC_MUX_OPEN, read_ipc_frame,
    write_ipc_frame,
};
use crate::ipc_pool::PersistentFrameReader;

/// Maximum concurrent multiplexed unary RPCs accepted on one persistent IPC connection.
const MAX_INFLIGHT_PER_CONN: usize = 16;

/// How many apps hold an event subscription plus recent unary RPC activity (`A-147`).
/// An app is attached while its stream is open; unary RPCs always refresh `last_activity_ms`
/// and wake state-transition waiters via `notify_waiters()` when no app is attached.
#[derive(Debug, Default)]
pub struct AttachedApps {
    count: AtomicUsize,
    last_activity_ms: AtomicI64,
    changed: Notify,
}

impl AttachedApps {
    /// Whether any app is attached.
    pub fn any(&self) -> bool {
        self.count.load(Ordering::SeqCst) > 0
    }

    /// Timestamp (Unix ms) of the latest attach, detach, or unary RPC activity (`A-147`).
    pub fn last_activity_ms(&self) -> i64 {
        self.last_activity_ms.load(Ordering::Acquire)
    }

    /// Records unary RPC activity and wakes state-transition waiters when no app is attached (`A-147`).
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

    fn attach(&self) -> AttachGuard<'_> {
        self.count.fetch_add(1, Ordering::SeqCst);
        self.last_activity_ms
            .store(crate::turn_context::utc_now_unix_ms(), Ordering::Release);
        self.changed.notify_waiters();
        AttachGuard(self)
    }
}

struct AttachGuard<'a>(&'a AttachedApps);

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
/// and graceful shutdown interruption for open event streams (`D5-5`, `A-082`).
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
    if request.protocol_version != IPC_PROTOCOL_VERSION {
        reject_protocol_mismatch(&mut stream, &request).await;
        return;
    }
    if request.method == SUBSCRIBE_EVENTS {
        handle_subscribe_rpc(engine, stream, request.params, apps, shutdown_rx).await;
        return;
    }
    if request.method == IPC_MUX_OPEN {
        let ack = DaemonRpcResponse {
            protocol_version: IPC_PROTOCOL_VERSION,
            request_id,
            payload: serde_json::Value::Bool(true),
            error: None,
        };
        if write_ipc_frame(&mut stream, &ack).await.is_ok() {
            serve_multiplexed_unary(engine, stream, apps, shutdown_trigger, shutdown_rx).await;
        }
        return;
    }
    // Single-shot unary RPC path (100% backward-compatible with legacy callers).
    let (resp_id, response) = spawn_unary_future(engine, request, apps).await;
    write_unary_response(&mut stream, resp_id, response).await;
}

type InflightRpc<'a> = Pin<Box<dyn Future<Output = (u64, DaemonRpcResponse)> + Send + 'a>>;

fn spawn_unary_future<'a>(
    engine: &'a dyn EngineClient,
    request: DaemonRpcRequest,
    apps: &'a AttachedApps,
) -> InflightRpc<'a> {
    // Passive liveness probes (`health`) must not reset the active-scoped idle timer; real app
    // unary RPCs touch activity and wake all waiters (`A-147`).
    if request.method != "health" {
        apps.touch_activity();
    }
    let request_id = request.request_id;
    Box::pin(async move {
        let dispatched =
            match crate::daemon::host_rpc::try_dispatch_host_rpc(&request.method, &request.params)
                .await
            {
                Some(res) => res,
                None => dispatch_engine_rpc(engine, &request.method, request.params).await,
            };
        let response = match dispatched {
            Ok(payload) => DaemonRpcResponse {
                protocol_version: IPC_PROTOCOL_VERSION,
                request_id,
                payload,
                error: None,
            },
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

async fn wait_shutdown_signal(shutdown_rx: &mut Option<watch::Receiver<bool>>) {
    match shutdown_rx.as_mut() {
        Some(rx) => {
            if *rx.borrow() {
                return;
            }
            if rx.changed().await.is_err() {
                tracing::debug!("shutdown watch channel closed");
            }
        }
        None => std::future::pending::<()>().await,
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
                if !write_unary_response(&mut writer, request_id, response).await {
                    break;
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
                            let err = BistreError::with_detail(DiagnosticKey::InvalidInput, "subscribe_on_unary_conn");
                            if !write_unary_response(&mut writer, req.request_id, error_response(req.request_id, err)).await {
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
    let resp = DaemonRpcResponse {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id,
        payload: serde_json::json!({ "shutting_down": true }),
        error: None,
    };
    if let Err(err) = write_ipc_frame(stream, &resp).await {
        tracing::debug!(
            key = err.key.as_key(),
            "shutdown RPC client disconnected early"
        );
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
        tracing::warn!(
            key = mismatch.key.as_key(),
            "rejected event stream with mismatched protocol version"
        );
        return;
    }
    if let Err(err) = write_ipc_frame(stream, &error_response(request.request_id, mismatch)).await {
        tracing::debug!(key = err.key.as_key(), "mismatch response write failed");
    }
}

async fn handle_subscribe_rpc<S>(
    engine: &dyn EngineClient,
    stream: S,
    params: serde_json::Value,
    apps: &AttachedApps,
    shutdown_rx: Option<watch::Receiver<bool>>,
) where
    S: AsyncRead + AsyncWrite + Unpin + Send,
{
    let ended = match serde_json::from_value::<(Option<u64>,)>(params) {
        Ok((after,)) => stream_events(engine, stream, after, apps, shutdown_rx).await,
        Err(_) => Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "rpc_params",
        )),
    };
    if let Err(err) = ended {
        tracing::debug!(key = err.key.as_key(), "event stream ended");
    }
}

async fn write_unary_response<S>(
    stream: &mut S,
    request_id: u64,
    response: DaemonRpcResponse,
) -> bool
where
    S: AsyncWrite + Unpin + Send,
{
    if let Err(err) = write_ipc_frame(stream, &response).await {
        // A reply too large for one frame still gets an answer, so the app never waits it out.
        let answered = if err.detail_code.as_deref() == Some("ipc_frame_too_large") {
            write_ipc_frame(stream, &error_response(request_id, err)).await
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

fn error_response(request_id: u64, err: BistreError) -> DaemonRpcResponse {
    DaemonRpcResponse {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id,
        payload: serde_json::Value::Null,
        error: Some(err),
    }
}

/// Logged events replayed per request to the engine.
const REPLAY_PAGE: u32 = 200;
/// Most logged events one replay sends; older ones are skipped, since the newest say where
/// runs stand now (the app reloads its chats from storage anyway).
pub(crate) const MAX_REPLAY_EVENTS: u64 = 2_000;

/// Events whose stream is the content itself and that are never logged: they never move the
/// cursor, so they cost no storage read.
const fn is_streamed_only(event: &EngineEvent) -> bool {
    matches!(
        event,
        EngineEvent::DeltaBatch { .. }
            | EngineEvent::ThinkingDelta { .. }
            | EngineEvent::ToolExecutionUpdated { .. }
            | EngineEvent::LiveVoiceAudio { .. }
            | EngineEvent::LiveVoiceTranscript { .. }
    )
}

/// Streams events to one app: replays what was logged after `after`, says where the live
/// stream starts, then forwards every live event until the app closes the connection.
///
/// Each frame carries the log cursor the app has seen through. It advances only when no
/// event is queued, so a reconnect replays from there; an event logged in the instant between
/// its log write and its broadcast, exactly when the connection drops, can be missed (the app
/// reloads chats and runs from storage, so nothing is lost from history).
async fn stream_events<S>(
    engine: &dyn EngineClient,
    stream: S,
    after: Option<u64>,
    apps: &AttachedApps,
    mut shutdown_rx: Option<watch::Receiver<bool>>,
) -> BistreResult<()>
where
    S: AsyncRead + AsyncWrite + Unpin + Send,
{
    // Subscribe before reading the log, so nothing logged after the read is missed.
    let mut rx = engine.subscribe_events();
    let _attached = apps.attach();
    let (mut reader, mut writer) = tokio::io::split(stream);
    let mut cursor = match after {
        Some(after) => replay(engine, after, &mut writer).await?,
        None => engine.latest_event_cursor().await?,
    };
    send(&mut writer, cursor, None).await?;
    let mut probe = [0_u8; 1];
    let mut heartbeat = tokio::time::interval(IPC_HEARTBEAT_INTERVAL);
    heartbeat.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    // First tick completes immediately; consume it so heartbeats fire every `IPC_HEARTBEAT_INTERVAL`.
    heartbeat.tick().await;
    loop {
        let shutting_down = async {
            match shutdown_rx.as_mut() {
                Some(rx) => {
                    if *rx.borrow() {
                        return;
                    }
                    if rx.changed().await.is_err() {
                        tracing::debug!("shutdown watch channel closed");
                    }
                }
                None => std::future::pending::<()>().await,
            }
        };
        tokio::select! {
            recv = rx.recv() => match recv {
                Ok(event) => {
                    if is_streamed_only(&event) {
                        send(&mut writer, cursor, Some(event)).await?;
                    } else {
                        // R2-E3: advance `cursor` strictly to each delivered event's own log
                        // cursor instead of jumping to `engine.latest_event_cursor()`.
                        let logged = engine.replay_events_after(cursor, REPLAY_PAGE).await?;
                        if logged.is_empty() {
                            send(&mut writer, cursor, Some(event)).await?;
                        } else {
                            let encode_event = |ev: &EngineEvent| match serde_json::to_string(ev) {
                                Ok(s) => Some(s),
                                Err(err) => {
                                    tracing::trace!(
                                        error = %err,
                                        "event serialization skipped for cursor match"
                                    );
                                    None
                                }
                            };
                            let ev_json = encode_event(&event);
                            let mut matched = false;
                            for record in logged {
                                if !matched
                                    && ev_json.is_some()
                                    && encode_event(&record.event) == ev_json
                                {
                                    matched = true;
                                }
                                cursor = record.cursor;
                                send(&mut writer, cursor, Some(record.event)).await?;
                            }
                            if !matched {
                                send(&mut writer, cursor, Some(event)).await?;
                            }
                        }
                    }
                }
                Err(broadcast::error::RecvError::Lagged(skipped)) => {
                    tracing::warn!(skipped, "event stream fell behind; replaying the log");
                    cursor = replay(engine, cursor, &mut writer).await?;
                }
                Err(broadcast::error::RecvError::Closed) => return Ok(()),
            },
            _ = heartbeat.tick() => {
                send(&mut writer, cursor, None).await?;
            }
            () = shutting_down => return Ok(()),
            // The app never writes after its request: any read result means it left.
            _ = reader.read(&mut probe) => return Ok(()),
        }
    }
}

/// Sends the newest [`MAX_REPLAY_EVENTS`] events logged after `after` and returns the cursor
/// reached. Cursors are `AUTOINCREMENT` row ids, so starting at `latest - MAX_REPLAY_EVENTS`
/// skips only the oldest backlog.
async fn replay<W>(engine: &dyn EngineClient, after: u64, writer: &mut W) -> BistreResult<u64>
where
    W: AsyncWrite + Unpin + Send,
{
    let latest = engine.latest_event_cursor().await?;
    let mut cursor = after.max(latest.saturating_sub(MAX_REPLAY_EVENTS));
    if cursor > after {
        tracing::warn!(
            skipped = cursor - after,
            "replay backlog over the cap; skipping the oldest logged events"
        );
    }
    let mut sent = 0_u64;
    loop {
        let page = engine.replay_events_after(cursor, REPLAY_PAGE).await?;
        let full = page.len() >= REPLAY_PAGE as usize;
        for record in page {
            cursor = record.cursor;
            send(writer, cursor, Some(record.event)).await?;
            sent = sent.saturating_add(1);
        }
        if !full {
            return Ok(cursor);
        }
        // Events logged while the replay runs can keep pages full; stop at the cap and let the
        // live stream carry on from the latest cursor.
        if sent >= MAX_REPLAY_EVENTS {
            tracing::warn!(sent, "replay cap reached while events kept arriving");
            return engine.latest_event_cursor().await;
        }
    }
}

/// Writes one frame, giving up after [`IPC_FRAME_TIMEOUT`] so an app that stopped reading
/// cannot hold the stream.
async fn send<W>(writer: &mut W, cursor: u64, event: Option<EngineEvent>) -> BistreResult<()>
where
    W: AsyncWrite + Unpin + Send,
{
    let frame = DaemonEventFrame {
        protocol_version: IPC_PROTOCOL_VERSION,
        cursor,
        event,
    };
    tokio::time::timeout(IPC_FRAME_TIMEOUT, write_ipc_frame(writer, &frame))
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_timeout"))?
}
