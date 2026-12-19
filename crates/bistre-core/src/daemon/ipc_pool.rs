//! Persistent multiplexed local IPC connection pool and cancel-safe frame reader for `LocalIpcEngine`.
//!
//! Eliminates per-RPC Named Pipe / Unix Domain Socket reconnects (`2.7-5.6 ms` per call)
//! by negotiating one persistent bidirectional stream via `IPC_MUX_OPEN` and multiplexing
//! concurrent requests by `request_id`. Falls back automatically to single-shot RPCs for legacy
//! endpoints and strictly preserves `D5-6` non-replay semantics for mutating RPCs.

use std::collections::HashMap;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use bistre_protocol::{
    BistreError, BistreResult, DaemonRpcRequest, DaemonRpcResponse, DiagnosticKey,
    IPC_PROTOCOL_VERSION, lock_or_recover,
};
use serde::de::DeserializeOwned;
use tokio::io::{AsyncRead, AsyncReadExt};
use tokio::sync::{mpsc, oneshot};

use crate::engine_rpc::DaemonRelauncher;
use crate::ipc_client::{
    IPC_FRAME_TIMEOUT, IPC_MUX_OPEN, MAX_IPC_FRAME_BYTES, open_daemon_stream,
    read_ipc_frame_within, write_ipc_frame,
};
use crate::ipc_relaunch::RelaunchCoordinator;

const MUX_WRITE_QUEUE_CAP: usize = 64;

/// Cancel-safe length-prefixed JSON frame reader safe for direct use inside `tokio::select!`.
#[derive(Default)]
pub(crate) struct PersistentFrameReader {
    len_buf: [u8; 4],
    len_read: usize,
    expected_len: usize,
    body: Vec<u8>,
}

impl PersistentFrameReader {
    /// Reads the next complete frame without losing buffered bytes if cancelled mid-poll.
    /// Returns `Ok(None)` on clean EOF between frames.
    pub(crate) async fn read_next<R, T>(&mut self, reader: &mut R) -> BistreResult<Option<T>>
    where
        R: AsyncRead + Unpin,
        T: DeserializeOwned,
    {
        let unavail = || BistreError::new(DiagnosticKey::DaemonUnavailable);
        while self.len_read < 4 {
            let n = reader
                .read(self.len_buf.get_mut(self.len_read..4).unwrap_or(&mut []))
                .await
                .map_err(|_| unavail())?;
            if n == 0 {
                return if self.len_read == 0 {
                    Ok(None)
                } else {
                    Err(unavail())
                };
            }
            self.len_read += n;
        }
        if self.expected_len == 0 {
            let len = usize::try_from(u32::from_be_bytes(self.len_buf)).map_err(|_| {
                BistreError::with_detail(DiagnosticKey::InternalError, "ipc_len_cast")
            })?;
            if len == 0 || len > MAX_IPC_FRAME_BYTES {
                return Err(BistreError::with_detail(
                    DiagnosticKey::InvalidInput,
                    "ipc_invalid_frame_len",
                ));
            }
            self.expected_len = len;
            self.body.clear();
        }
        let mut scratch = [0_u8; 8 * 1024];
        while self.body.len() < self.expected_len {
            let want = (self.expected_len - self.body.len()).min(scratch.len());
            let n = reader
                .read(scratch.get_mut(..want).unwrap_or(&mut []))
                .await
                .map_err(|_| unavail())?;
            if n == 0 {
                return Err(BistreError::with_detail(
                    DiagnosticKey::DaemonUnavailable,
                    "ipc_short_frame",
                ));
            }
            self.body.extend_from_slice(scratch.get(..n).unwrap_or(&[]));
        }
        let decoded = serde_json::from_slice::<T>(&self.body)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ipc_decode"))?;
        (self.len_read, self.expected_len) = (0, 0);
        self.body.clear();
        Ok(Some(decoded))
    }
}

/// Transport-layer error split preserving `D5-6` non-replay semantics for mutating RPCs.
pub(crate) enum MuxCallError {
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
    fn spawn(stream: crate::ipc_client::DaemonStream) -> Arc<Self> {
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
                let waiter =
                    lock_or_recover(&reader_pending, "ipc_mux_pending").remove(&resp.request_id);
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
        if let Some(task) = lock_or_recover(&self.reader_task, "ipc_mux_reader").take() {
            task.abort();
        }
        if let Some(task) = lock_or_recover(&self.writer_task, "ipc_mux_writer").take() {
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
        let mut map = lock_or_recover(pending, "ipc_mux_pending");
        map.drain().map(|(_, tx)| tx).collect()
    };
    for tx in waiters {
        if tx.send(Err(BistreError::new(key))).is_err() {
            tracing::debug!("IPC waiter already dropped during disconnect");
        }
    }
}

/// Persistent multiplexed client pool owned by [`crate::engine_rpc::LocalIpcEngine`].
pub(crate) struct IpcMuxPool {
    endpoint: String,
    conn: tokio::sync::Mutex<Option<Arc<MuxConnection>>>,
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
    pub(crate) fn new(endpoint: String) -> Self {
        Self {
            endpoint,
            conn: tokio::sync::Mutex::new(None),
            mux_unsupported: AtomicBool::new(false),
        }
    }

    /// Sends one RPC over the persistent multiplexed connection, lazily opening or reconnecting
    /// if no live connection exists, and waits up to `limit` for the matching `request_id`.
    pub(crate) async fn call(
        &self,
        request: DaemonRpcRequest,
        limit: Duration,
        coordinator: &RelaunchCoordinator,
        data_dir: Option<&Path>,
        relaunch: Option<&DaemonRelauncher>,
    ) -> Result<DaemonRpcResponse, MuxCallError> {
        let conn = loop {
            match self.get_or_connect(coordinator, data_dir, relaunch).await? {
                ConnectOutcome::SingleShot => {
                    return self
                        .call_single_shot(request, limit, coordinator, data_dir, relaunch)
                        .await;
                }
                ConnectOutcome::Mux(c) if c.is_alive() => break c,
                ConnectOutcome::Mux(c) => self.evict_if_same(&c).await,
            }
        };
        let (resp_tx, resp_rx) = oneshot::channel();
        lock_or_recover(&conn.pending, "ipc_mux_pending").insert(request.request_id, resp_tx);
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
        let unavailable = || BistreError::new(DiagnosticKey::DaemonUnavailable);
        let (written_tx, written_rx) = oneshot::channel();
        let frame = OutboundFrame {
            request,
            written_tx,
        };
        if conn.outbound_tx.send(frame).await.is_err() {
            lock_or_recover(&conn.pending, "ipc_mux_pending").remove(&request_id);
            self.evict_if_same(&conn).await;
            return Err(MuxCallError::NotSent(unavailable()));
        }
        if let Err(err) = written_rx.await.unwrap_or_else(|_| Err(unavailable())) {
            lock_or_recover(&conn.pending, "ipc_mux_pending").remove(&request_id);
            self.evict_if_same(&conn).await;
            return Err(MuxCallError::Transport(err));
        }
        let response = match tokio::time::timeout(limit, resp_rx).await {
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
                lock_or_recover(&conn.pending, "ipc_mux_pending").remove(&request_id);
                return Err(MuxCallError::Transport(BistreError::with_detail(
                    DiagnosticKey::DaemonUnavailable,
                    "ipc_timeout",
                )));
            }
        };
        validate_response(response, request_id)
    }

    async fn open_stream_or_relaunch(
        &self,
        coordinator: &RelaunchCoordinator,
        data_dir: Option<&Path>,
        relaunch: Option<&DaemonRelauncher>,
    ) -> Result<crate::ipc_client::DaemonStream, MuxCallError> {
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
        Ok(ConnectOutcome::Mux(mux))
    }

    async fn evict_if_same(&self, dead: &Arc<MuxConnection>) {
        let mut slot = self.conn.lock().await;
        if slot.as_ref().is_some_and(|cur| Arc::ptr_eq(cur, dead))
            && let Some(old) = slot.take()
        {
            old.close();
        }
    }

    /// Closes any open persistent connection cleanly on engine shutdown or drop.
    pub(crate) fn close_now(&self) {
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
