//! Persistent multiplexed local IPC connection pool and cancel-safe frame reader.
//!
//! Eliminates per-RPC Named Pipe / Unix Domain Socket reconnects by negotiating one persistent
//! bidirectional stream via `IPC_MUX_OPEN` and multiplexing concurrent requests by `request_id`.
//! Uses `parking_lot::Mutex` (non-poisonable) and strictly preserves `D5-6` non-replay semantics.

use std::collections::HashMap;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use bistre_protocol::{
    BistreError, BistreResult, DaemonRpcRequest, DaemonRpcResponse, DiagnosticKey,
    IPC_PROTOCOL_VERSION,
};
use parking_lot::Mutex;
use serde::de::DeserializeOwned;
use tokio::io::{AsyncRead, AsyncReadExt};
use tokio::sync::{mpsc, oneshot};

use crate::DaemonRelauncher;
use crate::client::{
    DaemonStream, IPC_FRAME_TIMEOUT, IPC_MUX_OPEN, MAX_IPC_FRAME_BYTES, open_daemon_stream,
    read_ipc_frame_within, write_ipc_frame,
};
use crate::framing::{MAX_IPC_CHUNKS, MAX_RETAINED_FRAME_BUF_BYTES, decode_frame_header};
use crate::relaunch::RelaunchCoordinator;

const MUX_WRITE_QUEUE_CAP: usize = 64;

/// Cancel-safe length-prefixed JSON frame reader safe for direct use inside `tokio::select!`.
/// Supports inline frames (`<= 4 MiB`) and bounded chunked payloads (`<= 64 MiB`), releasing
/// oversized buffers back to the allocator after each frame (`A-085`).
#[derive(Debug, Default)]
pub struct PersistentFrameReader {
    len_buf: [u8; 4],
    len_read: usize,
    chunk_target: usize,
    chunk_is_final: bool,
    chunks_seen: usize,
    body: Vec<u8>,
    scratch: Vec<u8>,
}

impl PersistentFrameReader {
    fn reset_after_frame(&mut self) {
        self.len_read = 0;
        self.chunk_target = 0;
        self.chunk_is_final = false;
        self.chunks_seen = 0;
        if self.body.capacity() > MAX_RETAINED_FRAME_BUF_BYTES {
            self.body = Vec::new();
        } else {
            self.body.clear();
        }
    }

    /// Exposes retained body capacity for buffer-shrinking tests.
    #[cfg(test)]
    pub(crate) fn retained_capacity(&self) -> usize {
        self.body.capacity()
    }

    async fn read_next_header<R: AsyncRead + Unpin>(
        &mut self,
        reader: &mut R,
    ) -> BistreResult<bool> {
        let unavail = || BistreError::new(DiagnosticKey::DaemonUnavailable);
        while self.len_read < 4 {
            let n = reader
                .read(self.len_buf.get_mut(self.len_read..4).unwrap_or(&mut []))
                .await
                .map_err(|_| unavail())?;
            if n == 0 {
                return if self.len_read == 0 && self.body.is_empty() {
                    Ok(false)
                } else {
                    Err(unavail())
                };
            }
            self.len_read += n;
        }
        let header = decode_frame_header(u32::from_be_bytes(self.len_buf))?;
        self.chunks_seen = self.chunks_seen.saturating_add(1);
        let next_target = self.body.len().saturating_add(header.len);
        if self.chunks_seen > MAX_IPC_CHUNKS || next_target > MAX_IPC_FRAME_BYTES {
            self.reset_after_frame();
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "ipc_frame_too_large",
            ));
        }
        self.chunk_target = next_target;
        self.chunk_is_final = header.is_final;
        self.len_read = 0;
        Ok(true)
    }

    /// Reads the next complete frame (inline or chunked) without losing buffered bytes if
    /// cancelled mid-poll. Returns `Ok(None)` on clean EOF between frames.
    pub async fn read_next<R, T>(&mut self, reader: &mut R) -> BistreResult<Option<T>>
    where
        R: AsyncRead + Unpin,
        T: DeserializeOwned,
    {
        let unavail = || BistreError::new(DiagnosticKey::DaemonUnavailable);
        loop {
            if self.chunk_target == 0 && !self.read_next_header(reader).await? {
                return Ok(None);
            }
            if self.scratch.is_empty() {
                self.scratch.resize(8 * 1024, 0);
            }
            while self.body.len() < self.chunk_target {
                let want = (self.chunk_target - self.body.len()).min(self.scratch.len());
                let n = reader
                    .read(self.scratch.get_mut(..want).unwrap_or(&mut []))
                    .await
                    .map_err(|_| unavail())?;
                if n == 0 {
                    return Err(BistreError::with_detail(
                        DiagnosticKey::DaemonUnavailable,
                        "ipc_short_frame",
                    ));
                }
                self.body
                    .extend_from_slice(self.scratch.get(..n).unwrap_or(&[]));
            }
            self.chunk_target = 0;
            if self.chunk_is_final {
                let decoded = serde_json::from_slice::<T>(&self.body).map_err(|_| {
                    BistreError::with_detail(DiagnosticKey::InternalError, "ipc_decode")
                });
                self.reset_after_frame();
                return decoded.map(Some);
            }
        }
    }
}

/// Transport-layer error split preserving `D5-6` non-replay semantics for mutating RPCs.
#[derive(Debug)]
pub enum MuxCallError {
    /// Failed before writing the request to the daemon stream (safe to failover once).
    NotSent(BistreError),
    /// Failed while writing or waiting for the reply (daemon may have received the call).
    Transport(BistreError),
}

enum ConnectOutcome {
    Mux(Arc<MuxConnection>),
    SingleShot,
}

struct OutboundFrame {
    request: DaemonRpcRequest,
    written_tx: oneshot::Sender<BistreResult<()>>,
}

type PendingMap = Arc<Mutex<HashMap<u64, oneshot::Sender<BistreResult<DaemonRpcResponse>>>>>;

struct MuxConnection {
    outbound_tx: mpsc::Sender<OutboundFrame>,
    pending: PendingMap,
    alive: Arc<AtomicBool>,
    reader_task: Mutex<Option<tokio::task::JoinHandle<()>>>,
    writer_task: Mutex<Option<tokio::task::JoinHandle<()>>>,
}

impl MuxConnection {
    fn spawn(stream: DaemonStream) -> Arc<Self> {
        let (mut reader, mut writer) = tokio::io::split(stream);
        let (outbound_tx, mut outbound_rx) = mpsc::channel::<OutboundFrame>(MUX_WRITE_QUEUE_CAP);
        let pending: PendingMap = Arc::new(Mutex::new(HashMap::new()));
        let alive = Arc::new(AtomicBool::new(true));

        let writer_pending = Arc::clone(&pending);
        let writer_alive = Arc::clone(&alive);
        let writer_task = tokio::spawn(async move {
            while let Some(frame) = outbound_rx.recv().await {
                let res = write_ipc_frame(&mut writer, &frame.request).await;
                let failed = res.is_err();
                if frame.written_tx.send(res).is_err() {
                    tracing::debug!("IPC caller dropped before write completion");
                }
                if failed {
                    break;
                }
            }
            close_mux_half(&writer_alive, &writer_pending);
        });

        let reader_pending = Arc::clone(&pending);
        let reader_alive = Arc::clone(&alive);
        let reader_task = tokio::spawn(async move {
            let mut frame_reader = PersistentFrameReader::default();
            while let Ok(Some(resp)) = frame_reader
                .read_next::<_, DaemonRpcResponse>(&mut reader)
                .await
            {
                let waiter = reader_pending.lock().remove(&resp.request_id);
                if let Some(tx) = waiter
                    && tx.send(Ok(resp)).is_err()
                {
                    tracing::debug!("IPC caller timed out before response arrived");
                }
            }
            close_mux_half(&reader_alive, &reader_pending);
        });

        Arc::new(Self {
            outbound_tx,
            pending,
            alive,
            reader_task: Mutex::new(Some(reader_task)),
            writer_task: Mutex::new(Some(writer_task)),
        })
    }

    fn is_alive(&self) -> bool {
        self.alive.load(Ordering::Acquire) && !self.outbound_tx.is_closed()
    }

    fn close(&self) {
        self.alive.store(false, Ordering::Release);
        if let Some(task) = self.reader_task.lock().take() {
            task.abort();
        }
        if let Some(task) = self.writer_task.lock().take() {
            task.abort();
        }
        fail_all_pending(&self.pending, DiagnosticKey::DaemonUnavailable);
    }
}

impl Drop for MuxConnection {
    fn drop(&mut self) {
        self.close();
    }
}

fn close_mux_half(alive: &AtomicBool, pending: &PendingMap) {
    alive.store(false, Ordering::Release);
    fail_all_pending(pending, DiagnosticKey::DaemonUnavailable);
}

fn fail_all_pending(pending: &PendingMap, key: DiagnosticKey) {
    let waiters: Vec<_> = {
        let mut map = pending.lock();
        map.drain().map(|(_, tx)| tx).collect()
    };
    for tx in waiters {
        if tx.send(Err(BistreError::new(key))).is_err() {
            tracing::debug!("IPC waiter already dropped during disconnect");
        }
    }
}

/// Persistent multiplexed client pool shared by `IpcRawClient` and `LocalIpcEngine`.
pub struct IpcMuxPool {
    endpoint: String,
    conn: tokio::sync::Mutex<Option<Arc<MuxConnection>>>,
    active_conn: Mutex<Option<Arc<MuxConnection>>>,
    mux_unsupported: AtomicBool,
}

impl std::fmt::Debug for IpcMuxPool {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("IpcMuxPool")
            .field("endpoint", &self.endpoint)
            .finish_non_exhaustive()
    }
}

impl IpcMuxPool {
    /// Creates a new lazily-connected multiplexed IPC pool targeting `endpoint`.
    pub fn new(endpoint: String) -> Self {
        Self {
            endpoint,
            conn: tokio::sync::Mutex::new(None),
            active_conn: Mutex::new(None),
            mux_unsupported: AtomicBool::new(false),
        }
    }

    /// Sends one RPC over the persistent multiplexed connection, lazily opening or reconnecting
    /// if no live connection exists, and waits up to `limit` for the matching `request_id`.
    pub async fn call(
        &self,
        request: DaemonRpcRequest,
        limit: Duration,
        coordinator: &RelaunchCoordinator,
        data_dir: Option<&Path>,
        relaunch: Option<&DaemonRelauncher>,
    ) -> Result<DaemonRpcResponse, MuxCallError> {
        // R2-E4/R2-F4: validate frame size locally before sending so an oversized request never
        // tears down a healthy shared multiplexed connection.
        let encoded_len = serde_json::to_vec(&request)
            .map_err(|_| {
                MuxCallError::NotSent(BistreError::with_detail(
                    DiagnosticKey::InternalError,
                    "ipc_encode",
                ))
            })?
            .len();
        if encoded_len > MAX_IPC_FRAME_BYTES {
            return Err(MuxCallError::NotSent(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "ipc_frame_too_large",
            )));
        }
        let (conn, resp_rx) = loop {
            match self.get_or_connect(coordinator, data_dir, relaunch).await? {
                ConnectOutcome::SingleShot => {
                    return self
                        .call_single_shot(request, limit, coordinator, data_dir, relaunch)
                        .await;
                }
                ConnectOutcome::Mux(c) => {
                    // R2-F4: re-check `alive` under `pending.lock()` before inserting so a waiter
                    // is never parked on a connection whose reader/writer already drained `pending`.
                    let mut pending = c.pending.lock();
                    if c.is_alive() {
                        let (resp_tx, resp_rx) = oneshot::channel();
                        pending.insert(request.request_id, resp_tx);
                        drop(pending);
                        break (c, resp_rx);
                    }
                    drop(pending);
                    self.evict_if_same(&c).await;
                }
            }
        };
        self.write_and_await(conn, request, resp_rx, limit).await
    }

    async fn call_single_shot(
        &self,
        request: DaemonRpcRequest,
        limit: Duration,
        coordinator: &RelaunchCoordinator,
        data_dir: Option<&Path>,
        relaunch: Option<&DaemonRelauncher>,
    ) -> Result<DaemonRpcResponse, MuxCallError> {
        let request_id = request.request_id;
        let mut stream = self
            .open_stream_or_relaunch(coordinator, data_dir, relaunch)
            .await?;
        write_ipc_frame(&mut stream, &request)
            .await
            .map_err(MuxCallError::Transport)?;
        let response: DaemonRpcResponse = read_ipc_frame_within(&mut stream, limit)
            .await
            .map_err(MuxCallError::Transport)?;
        validate_response(response, request_id)
    }

    async fn write_and_await(
        &self,
        conn: Arc<MuxConnection>,
        request: DaemonRpcRequest,
        resp_rx: oneshot::Receiver<BistreResult<DaemonRpcResponse>>,
        limit: Duration,
    ) -> Result<DaemonRpcResponse, MuxCallError> {
        let request_id = request.request_id;
        let deadline = tokio::time::Instant::now() + limit;
        let unavailable = || BistreError::new(DiagnosticKey::DaemonUnavailable);
        let timeout_err =
            || BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_timeout");
        let (written_tx, written_rx) = oneshot::channel();
        let frame = OutboundFrame {
            request,
            written_tx,
        };
        // R2-F4: wrap both channel enqueue and frame write completion inside `deadline` so a
        // stalled peer never hangs a caller past `limit`.
        match tokio::time::timeout_at(deadline, conn.outbound_tx.send(frame)).await {
            Ok(Ok(())) => {}
            Ok(Err(_)) => {
                conn.pending.lock().remove(&request_id);
                self.evict_if_same(&conn).await;
                return Err(MuxCallError::NotSent(unavailable()));
            }
            Err(_) => {
                conn.pending.lock().remove(&request_id);
                self.evict_if_same(&conn).await;
                return Err(MuxCallError::NotSent(timeout_err()));
            }
        }
        match tokio::time::timeout_at(deadline, written_rx).await {
            Ok(Ok(Ok(()))) => {}
            Ok(Ok(Err(err))) => {
                conn.pending.lock().remove(&request_id);
                self.evict_if_same(&conn).await;
                return Err(MuxCallError::Transport(err));
            }
            Ok(Err(_)) => {
                conn.pending.lock().remove(&request_id);
                self.evict_if_same(&conn).await;
                return Err(MuxCallError::Transport(unavailable()));
            }
            Err(_) => {
                conn.pending.lock().remove(&request_id);
                self.evict_if_same(&conn).await;
                return Err(MuxCallError::Transport(timeout_err()));
            }
        }
        let response = match tokio::time::timeout_at(deadline, resp_rx).await {
            Ok(Ok(Ok(resp))) => resp,
            Ok(Ok(Err(err))) => {
                self.evict_if_same(&conn).await;
                return Err(MuxCallError::Transport(err));
            }
            Ok(Err(_)) => {
                self.evict_if_same(&conn).await;
                return Err(MuxCallError::Transport(unavailable()));
            }
            Err(_) => {
                conn.pending.lock().remove(&request_id);
                return Err(MuxCallError::Transport(timeout_err()));
            }
        };
        validate_response(response, request_id)
    }

    async fn open_stream_or_relaunch(
        &self,
        coordinator: &RelaunchCoordinator,
        data_dir: Option<&Path>,
        relaunch: Option<&DaemonRelauncher>,
    ) -> Result<DaemonStream, MuxCallError> {
        match open_daemon_stream(&self.endpoint).await {
            Ok(stream) => Ok(stream),
            Err(first_err) if first_err.key == DiagnosticKey::DaemonUnavailable => {
                match coordinator
                    .ensure_daemon_ready(&self.endpoint, data_dir, relaunch)
                    .await
                {
                    Ok(true) => open_daemon_stream(&self.endpoint)
                        .await
                        .map_err(MuxCallError::NotSent),
                    Ok(false) => Err(MuxCallError::NotSent(first_err)),
                    Err(err) => Err(MuxCallError::NotSent(err)),
                }
            }
            Err(err) => Err(MuxCallError::NotSent(err)),
        }
    }

    async fn get_or_connect(
        &self,
        coordinator: &RelaunchCoordinator,
        data_dir: Option<&Path>,
        relaunch: Option<&DaemonRelauncher>,
    ) -> Result<ConnectOutcome, MuxCallError> {
        if self.mux_unsupported.load(Ordering::Acquire) {
            return Ok(ConnectOutcome::SingleShot);
        }
        let mut slot = self.conn.lock().await;
        if let Some(existing) = slot.as_ref()
            && existing.is_alive()
        {
            return Ok(ConnectOutcome::Mux(Arc::clone(existing)));
        }
        *slot = None;
        let mut stream = self
            .open_stream_or_relaunch(coordinator, data_dir, relaunch)
            .await?;
        let open_req = DaemonRpcRequest {
            protocol_version: IPC_PROTOCOL_VERSION,
            request_id: 0,
            method: IPC_MUX_OPEN.to_owned(),
            params: serde_json::Value::Null,
        };
        write_ipc_frame(&mut stream, &open_req)
            .await
            .map_err(MuxCallError::NotSent)?;
        let ack: DaemonRpcResponse = read_ipc_frame_within(&mut stream, IPC_FRAME_TIMEOUT)
            .await
            .map_err(MuxCallError::NotSent)?;
        if ack
            .error
            .as_ref()
            .and_then(|e| e.detail_code.as_deref())
            .is_some_and(|code| code == "unknown_rpc_method")
        {
            self.mux_unsupported.store(true, Ordering::Release);
            return Ok(ConnectOutcome::SingleShot);
        }
        if ack.error.is_some() || ack.protocol_version != IPC_PROTOCOL_VERSION {
            return Err(MuxCallError::NotSent(ack.error.unwrap_or_else(|| {
                BistreError::new(DiagnosticKey::DaemonUnavailable)
            })));
        }
        let mux = MuxConnection::spawn(stream);
        *slot = Some(Arc::clone(&mux));
        *self.active_conn.lock() = Some(Arc::clone(&mux));
        Ok(ConnectOutcome::Mux(mux))
    }

    async fn evict_if_same(&self, dead: &Arc<MuxConnection>) {
        let mut slot = self.conn.lock().await;
        if slot.as_ref().is_some_and(|cur| Arc::ptr_eq(cur, dead))
            && let Some(old) = slot.take()
        {
            old.close();
        }
        let mut active = self.active_conn.lock();
        if active.as_ref().is_some_and(|cur| Arc::ptr_eq(cur, dead)) {
            *active = None;
        }
    }

    /// Closes any open persistent connection cleanly on engine shutdown or drop,
    /// even if `self.conn` is contended by an in-flight connect (`R2-F4`).
    pub fn close_now(&self) {
        if let Some(conn) = self.active_conn.lock().take() {
            conn.close();
        }
        if let Ok(mut slot) = self.conn.try_lock()
            && let Some(conn) = slot.take()
        {
            conn.close();
        }
    }
}

fn validate_response(
    response: DaemonRpcResponse,
    request_id: u64,
) -> Result<DaemonRpcResponse, MuxCallError> {
    if response.protocol_version != IPC_PROTOCOL_VERSION {
        return Err(MuxCallError::Transport(BistreError::with_detail(
            DiagnosticKey::DaemonUnavailable,
            format!(
                "ipc_protocol_mismatch:client={IPC_PROTOCOL_VERSION};server={}",
                response.protocol_version
            ),
        )));
    }
    if response.request_id != request_id {
        return Err(MuxCallError::Transport(BistreError::with_detail(
            DiagnosticKey::DaemonUnavailable,
            "ipc_reply_mismatch",
        )));
    }
    Ok(response)
}

#[cfg(test)]
#[path = "pool_tests.rs"]
mod tests;
