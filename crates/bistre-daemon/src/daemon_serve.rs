//! The daemon's side of one IPC connection: answer one call from the RPC table, or stream
//! events to an attached app (ADR-0003).

use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicI64, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll, Wake, Waker};

use bistre_ipc_client::pool::PersistentFrameReader;
use bistre_protocol::{
    DaemonRpcRequest, DaemonRpcResponse, IPC_PROTOCOL_VERSION, shrink_scratch_if_idle,
};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::{Notify, watch};

pub use super::daemon_events::MAX_REPLAY_EVENTS;
use super::daemon_events::handle_subscribe_rpc;
use super::daemon_handshake::{
    error_response, handle_mux_boot_rpc, handle_shutdown_rpc, handle_version_probe_rpc,
    ok_response, reject_protocol_mismatch, write_frame_bounded, write_unary_response,
};
use bistre_core::EngineClient;
use bistre_core::daemon_rpc::dispatch_engine_rpc;
use bistre_ipc_client::SUBSCRIBE_EVENTS;
use bistre_ipc_client::client::{
    DAEMON_SHUTDOWN, DAEMON_VERSION_PROBE, IPC_MUX_BOOT, IPC_MUX_OPEN, read_ipc_frame,
};
use bistre_runtime::errors::err_invalid;

/// Maximum concurrent multiplexed unary RPCs accepted on one persistent IPC connection.
const MAX_INFLIGHT_PER_CONN: usize = 16;

/// Monotonic daemon startup epoch counter (seeded with Unix ms and strictly incremented on ties).
static NEXT_DAEMON_EPOCH: AtomicU64 = AtomicU64::new(0);

fn next_daemon_epoch() -> u64 {
    let now_ms = u64::try_from(bistre_runtime::time::utc_now_unix_ms().max(1)).unwrap_or(1);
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
            .store(bistre_runtime::time::utc_now_unix_ms(), Ordering::Release);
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
            .store(bistre_runtime::time::utc_now_unix_ms(), Ordering::Release);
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
            .store(bistre_runtime::time::utc_now_unix_ms(), Ordering::Release);
        self.0.changed.notify_waiters();
    }
}

/// Serves one connection: reads one request, validates `protocol_version`, then answers it once
/// or, for [`SUBSCRIBE_EVENTS`], streams events until the app leaves.
pub async fn serve_ipc_connection<S>(engine: &dyn EngineClient, stream: S, apps: &AttachedApps)
where
    S: AsyncRead + AsyncWrite + Unpin + Send,
{
    serve_ipc_connection_shutdown(engine, stream, apps, None, None).await;
}

/// Same as [`serve_ipc_connection`], additionally wiring authenticated [`DAEMON_SHUTDOWN`] RPCs
/// and graceful shutdown interruption for open event streams (`D5-5`).
pub async fn serve_ipc_connection_shutdown<S>(
    engine: &dyn EngineClient,
    mut stream: S,
    apps: &AttachedApps,
    shutdown_trigger: Option<&watch::Sender<bool>>,
    mut shutdown_rx: Option<watch::Receiver<bool>>,
) where
    S: AsyncRead + AsyncWrite + Unpin + Send,
{
    let request = tokio::select! {
        biased;
        () = wait_shutdown_signal(&mut shutdown_rx) => {
            tracing::debug!("IPC connection closed before initial request due to daemon shutdown");
            return;
        }
        res = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream) => match res {
            Ok(request) => request,
            Err(err) => {
                tracing::debug!(key = err.key.as_key(), "IPC request unreadable");
                return;
            }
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
        if let Err(err) = write_frame_bounded(&mut stream, &ack).await {
            tracing::debug!(error = %err, "mux open ack write failed");
            return;
        }
        serve_multiplexed_unary(engine, stream, apps, shutdown_trigger, shutdown_rx).await;
        return;
    }
    // Single-shot unary RPC connection path.
    let (resp_id, response) = spawn_unary_future(engine, request, apps).await;
    let mut scratch = Vec::new();
    let _sent = write_unary_response(&mut stream, resp_id, response, &mut scratch).await;
}

type InflightRpc<'a> = Pin<Box<dyn Future<Output = (u64, DaemonRpcResponse)> + Send + 'a>>;

fn spawn_unary_future<'a>(
    engine: &'a dyn EngineClient,
    request: DaemonRpcRequest,
    apps: &'a AttachedApps,
) -> InflightRpc<'a> {
    // Passive liveness and memory-reclaim probes (`health`, `bin:health`, `reclaim_idle_memory`)
    // must not reset the active-scoped idle timer; real app unary RPCs touch activity and wake all
    // waiters.
    if !matches!(
        request.method.as_str(),
        "health" | "bin:health" | "reclaim_idle_memory"
    ) {
        apps.touch_activity();
    }
    let request_id = request.request_id;
    let mut request = request;
    Box::pin(async move {
        if let Some(bin_method) = request.method.strip_prefix("bin:") {
            let response = match bistre_core::daemon_rpc::try_dispatch_binary_rpc(
                engine,
                bin_method,
                request.params.get(),
            )
            .await
            {
                Some(Ok(payload)) => DaemonRpcResponse::ok_binary(request_id, payload),
                Some(Err(err)) => error_response(request_id, err),
                None => error_response(request_id, err_invalid("rpc_bin_method")),
            };
            return (request_id, response);
        }
        if let Some(res) = bistre_core::daemon_rpc::try_dispatch_core_binary_rpc(
            engine,
            &request.method,
            request.params.get(),
        )
        .await
        {
            let response = match res {
                Ok(payload) => DaemonRpcResponse::ok_binary(request_id, payload),
                Err(err) => error_response(request_id, err),
            };
            return (request_id, response);
        }
        if let Some(res) = bistre_core::daemon_rpc::try_dispatch_binary_body_rpc(
            engine,
            &request.method,
            &request.params,
            &mut request.binary_body,
        )
        .await
        {
            let response = match res {
                Ok(payload) => ok_response(request_id, payload),
                Err(err) => error_response(request_id, err),
            };
            return (request_id, response);
        }
        if let Some(response) = crate::host_rpc::try_dispatch_host_rpc(
            request_id,
            &request.method,
            &request.params,
            request.binary_body,
        )
        .await
        {
            return (request_id, response);
        }
        let dispatched = dispatch_engine_rpc(engine, &request.method, &request.params).await;
        let response = match dispatched {
            Ok(payload) => ok_response(request_id, payload),
            Err(err) => error_response(request_id, err),
        };
        (request_id, response)
    })
}

struct MuxReadyMask {
    ready_bits: AtomicU64,
    parent_waker: Mutex<Option<Waker>>,
}

struct SlotWaker {
    slot_bit: u64,
    shared: Arc<MuxReadyMask>,
}

impl Wake for SlotWaker {
    fn wake(self: Arc<Self>) {
        self.wake_by_ref();
    }

    fn wake_by_ref(self: &Arc<Self>) {
        self.shared
            .ready_bits
            .fetch_or(self.slot_bit, Ordering::SeqCst);
        let waker = bistre_protocol::lock_or_recover(&self.shared.parent_waker, "mux_waker").take();
        if let Some(w) = waker {
            w.wake();
        }
    }
}

struct InflightMux<'a> {
    slots: [Option<InflightRpc<'a>>; MAX_INFLIGHT_PER_CONN],
    wakers: [Waker; MAX_INFLIGHT_PER_CONN],
    shared: Arc<MuxReadyMask>,
    active_count: usize,
}

impl<'a> InflightMux<'a> {
    fn new() -> Self {
        let shared = Arc::new(MuxReadyMask {
            ready_bits: AtomicU64::new(0),
            parent_waker: Mutex::new(None),
        });
        let wakers = std::array::from_fn(|idx| {
            Waker::from(Arc::new(SlotWaker {
                slot_bit: 1_u64 << idx,
                shared: Arc::clone(&shared),
            }))
        });
        Self {
            slots: std::array::from_fn(|_| None),
            wakers,
            shared,
            active_count: 0,
        }
    }

    const fn is_empty(&self) -> bool {
        self.active_count == 0
    }

    const fn is_full(&self) -> bool {
        self.active_count >= MAX_INFLIGHT_PER_CONN
    }

    fn push(&mut self, fut: InflightRpc<'a>) {
        for (idx, slot) in self.slots.iter_mut().enumerate() {
            if slot.is_none() {
                *slot = Some(fut);
                self.active_count += 1;
                self.shared
                    .ready_bits
                    .fetch_or(1_u64 << idx, Ordering::SeqCst);
                return;
            }
        }
    }

    async fn poll_next_completed(&mut self) -> (u64, DaemonRpcResponse) {
        std::future::poll_fn(|cx| {
            {
                let mut guard =
                    bistre_protocol::lock_or_recover(&self.shared.parent_waker, "mux_waker");
                *guard = Some(cx.waker().clone());
            }
            let mut bits = self.shared.ready_bits.swap(0, Ordering::SeqCst);
            while bits != 0 {
                let idx = usize::try_from(bits.trailing_zeros()).unwrap_or(MAX_INFLIGHT_PER_CONN);
                bits &= bits.wrapping_sub(1);
                if let (Some(slot), Some(waker)) = (self.slots.get_mut(idx), self.wakers.get(idx))
                    && let Some(fut) = slot.as_mut()
                {
                    let mut slot_cx = Context::from_waker(waker);
                    if let Poll::Ready(done) = fut.as_mut().poll(&mut slot_cx) {
                        *slot = None;
                        self.active_count = self.active_count.saturating_sub(1);
                        if bits != 0 {
                            self.shared.ready_bits.fetch_or(bits, Ordering::SeqCst);
                        }
                        return Poll::Ready(done);
                    }
                }
            }
            Poll::Pending
        })
        .await
    }
}

pub(super) async fn wait_shutdown_signal(shutdown_rx: &mut Option<watch::Receiver<bool>>) {
    let Some(rx) = shutdown_rx.as_mut() else {
        return std::future::pending::<()>().await;
    };
    while !*rx.borrow_and_update() {
        if rx.changed().await.is_err() {
            tracing::debug!("shutdown watch channel closed");
            return;
        }
    }
}

/// Serves multiplexed unary RPC frames over an opted-in persistent connection using a
/// cancel-safe frame reader until EOF, shutdown drain, or a protocol error.
pub(super) async fn serve_multiplexed_unary<S>(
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
    let mut inflight = InflightMux::new();
    let mut reader_eof = false;
    let mut shutting_down = false;

    loop {
        if inflight.is_empty() && reader_eof {
            break;
        }
        let can_read = !reader_eof && !inflight.is_full();
        tokio::select! {
            done = inflight.poll_next_completed(), if !inflight.is_empty() => {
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
            () = wait_shutdown_signal(&mut shutdown_rx), if !shutting_down => {
                shutting_down = true;
                reader_eof = true;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;
    use tokio::io::AsyncWriteExt;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    #[tokio::test(flavor = "current_thread")]
    async fn bad_frames_stop_cancel_exit() -> TestResult {
        let dir = tempfile::tempdir()?;
        let engine = bistre_core::InProcessEngine::open(dir.path(), None)?;
        let apps = AttachedApps::default();

        // 1. Spurious `false` on shutdown_rx does not terminate an idle connection; `true` cancels it immediately.
        let (tx, rx) = watch::channel(false);
        let (mut client, server) = tokio::io::duplex(4096);
        let serve_task = bistre_runtime::task_spawn::spawn_erased_value({
            let engine = Arc::clone(&engine);
            let apps = AttachedApps::with_epoch(apps.daemon_epoch());
            async move {
                serve_ipc_connection_shutdown(engine.as_ref(), server, &apps, None, Some(rx)).await;
            }
        });
        tx.send(false)?;
        tokio::task::yield_now().await;
        assert!(!serve_task.is_finished());

        tx.send(true)?;
        tokio::time::timeout(Duration::from_secs(2), serve_task).await??;
        drop(client.shutdown().await);

        // 2. Zero-length and oversized frame headers close cleanly without panicking.
        for bad_header in [0_u32, 0x3FFF_FFFF_u32, 0x4000_0001_u32] {
            let (mut c, s) = tokio::io::duplex(4096);
            let apps_bad = AttachedApps::default();
            c.write_all(&bad_header.to_be_bytes()).await?;
            c.shutdown().await?;
            tokio::time::timeout(
                Duration::from_secs(2),
                serve_ipc_connection(engine.as_ref(), s, &apps_bad),
            )
            .await?;
        }

        engine.shutdown().await?;
        Ok(())
    }

    #[tokio::test(flavor = "current_thread")]
    async fn multiplexed_conn_stops_accepting() -> TestResult {
        let dir = tempfile::tempdir()?;
        let engine = bistre_core::InProcessEngine::open(dir.path(), None)?;
        let (tx, rx) = watch::channel(false);
        let (mut client, server) = tokio::io::duplex(16 * 1024);

        let serve_task = bistre_runtime::task_spawn::spawn_erased_value({
            let engine = Arc::clone(&engine);
            async move {
                let apps = AttachedApps::default();
                serve_ipc_connection_shutdown(engine.as_ref(), server, &apps, None, Some(rx)).await;
            }
        });

        let open_req = DaemonRpcRequest {
            protocol_version: IPC_PROTOCOL_VERSION,
            request_id: 1,
            method: IPC_MUX_OPEN.to_owned(),
            params: Box::default(),
            binary_body: None,
        };
        bistre_ipc_client::client::write_ipc_frame(&mut client, &open_req).await?;
        let ack: DaemonRpcResponse = read_ipc_frame(&mut client).await?;
        assert_eq!(ack.request_id, 1);
        assert!(ack.error.is_none());

        // Spurious `false` must keep the multiplexed loop alive.
        tx.send(false)?;
        let health_req = DaemonRpcRequest {
            protocol_version: IPC_PROTOCOL_VERSION,
            request_id: 2,
            method: "health".to_owned(),
            params: Box::default(),
            binary_body: None,
        };
        bistre_ipc_client::client::write_ipc_frame(&mut client, &health_req).await?;
        let health_resp: DaemonRpcResponse = read_ipc_frame(&mut client).await?;
        assert_eq!(health_resp.request_id, 2);
        assert!(health_resp.error.is_none());

        // Real shutdown signal terminates the idle mux connection promptly.
        tx.send(true)?;
        tokio::time::timeout(Duration::from_secs(2), serve_task).await??;
        engine.shutdown().await?;
        Ok(())
    }
}
