//! Persistent multiplexed local IPC connection pool and cancel-safe frame reader.
//!
//! Eliminates per-RPC Named Pipe / Unix Domain Socket reconnects by negotiating one persistent
//! bidirectional stream via `IPC_MUX_OPEN` and multiplexing concurrent requests by `request_id`.
//! Uses `parking_lot::Mutex` (non-poisonable) and strictly preserves `D5-6` non-replay semantics.

use std::collections::HashMap;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Duration;

use bistre_protocol::{
    BinaryIpcFrame, BistreError, BistreResult, DaemonRpcRequest, DaemonRpcResponse, DiagnosticKey,
    IPC_PROTOCOL_VERSION, encode_rpc_request_bin_parts, encode_rpc_request_parts,
};
use parking_lot::Mutex;
use tokio::sync::{mpsc, oneshot};

use crate::DaemonRelauncher;
use crate::client::{
    DaemonStream, IPC_FRAME_TIMEOUT, IPC_MUX_OPEN, MAX_IPC_FRAME_BYTES, open_daemon_stream,
    read_ipc_frame_within, write_ipc_frame, write_raw_ipc_frame,
};
pub use crate::pool_reader::PersistentFrameReader;
use crate::relaunch::RelaunchCoordinator;

const MUX_WRITE_QUEUE_CAP: usize = 64;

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

struct EncodedRequest {
    request_id: u64,
    payload: Vec<u8>,
}

struct OutboundFrame {
    payload: Vec<u8>,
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
        let writer_task = crate::task_spawn::spawn_erased(async move {
            while let Some(frame) = outbound_rx.recv().await {
                let res = write_raw_ipc_frame(&mut writer, &frame.payload).await;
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
        let reader_task = crate::task_spawn::spawn_erased(async move {
            let mut frame_reader = PersistentFrameReader::default();
            while let Ok(Some(resp)) = frame_reader
                .read_next::<_, DaemonRpcResponse>(&mut reader)
                .await
            {
                if resp
                    .error
                    .as_ref()
                    .is_some_and(|e| e.key == DiagnosticKey::Unknown)
                {
                    tracing::debug!(
                        request_id = resp.request_id,
                        "received forward-version unknown diagnostic key on multiplexed IPC stream"
                    );
                }
                let (waiter, idle) = {
                    let mut map = reader_pending.lock();
                    (map.remove(&resp.request_id), map.is_empty())
                };
                if idle {
                    frame_reader.shrink_idle();
                }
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
    seen_generation: AtomicU64,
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
            seen_generation: AtomicU64::new(0),
        }
    }

    /// Creates a multiplexed IPC pool by promoting an already-negotiated stream (e.g. from
    /// `ipc_mux_boot`) directly into the live connection slot with zero extra handshakes.
    pub(crate) fn from_connected(endpoint: String, stream: DaemonStream) -> Self {
        let mux = MuxConnection::spawn(stream);
        Self {
            endpoint,
            conn: tokio::sync::Mutex::new(Some(Arc::clone(&mux))),
            active_conn: Mutex::new(Some(mux)),
            mux_unsupported: AtomicBool::new(false),
            seen_generation: AtomicU64::new(0),
        }
    }

    fn sync_coordinator_generation(&self, coordinator: &RelaunchCoordinator) {
        let generation = coordinator.daemon_generation();
        if self.seen_generation.swap(generation, Ordering::AcqRel) != generation {
            self.mux_unsupported.store(false, Ordering::Release);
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
        let request_id = request.request_id;
        let mut payload = Vec::new();
        request
            .encode_binary(&mut payload)
            .map_err(MuxCallError::NotSent)?;
        drop(request);
        self.call_encoded(
            encode_checked(request_id, payload)?,
            limit,
            coordinator,
            data_dir,
            relaunch,
        )
        .await
    }

    /// Sends one pre-serialized JSON RPC over binary IPC framing without building intermediate
    /// `serde_json::Value` DOM trees or JSON envelopes.
    pub async fn call_raw_json(
        &self,
        request_id: u64,
        method: &str,
        params_json: &str,
        limit: Duration,
        coordinator: &RelaunchCoordinator,
        data_dir: Option<&Path>,
        relaunch: Option<&DaemonRelauncher>,
    ) -> Result<DaemonRpcResponse, MuxCallError> {
        let params: &serde_json::value::RawValue =
            serde_json::from_str(params_json).map_err(|_| {
                MuxCallError::NotSent(BistreError::with_detail(
                    DiagnosticKey::InvalidInput,
                    "rpc_params",
                ))
            })?;
        let mut payload = Vec::new();
        encode_rpc_request_parts(
            &mut payload,
            IPC_PROTOCOL_VERSION,
            request_id,
            method,
            params.get(),
        )
        .map_err(MuxCallError::NotSent)?;
        self.call_encoded(
            encode_checked(request_id, payload)?,
            limit,
            coordinator,
            data_dir,
            relaunch,
        )
        .await
    }

    /// Sends one pre-serialized JSON RPC carrying a raw binary body over binary IPC framing
    /// (`FrameKind::RpcRequestBin`) without base64 or JSON encoding of `binary_body`.
    #[expect(
        clippy::too_many_arguments,
        reason = "mirrors call_raw_json with one borrowed binary_body slice"
    )]
    pub async fn call_raw_bin(
        &self,
        request_id: u64,
        method: &str,
        params_json: &str,
        binary_body: &[u8],
        limit: Duration,
        coordinator: &RelaunchCoordinator,
        data_dir: Option<&Path>,
        relaunch: Option<&DaemonRelauncher>,
    ) -> Result<DaemonRpcResponse, MuxCallError> {
        let params: &serde_json::value::RawValue =
            serde_json::from_str(params_json).map_err(|_| {
                MuxCallError::NotSent(BistreError::with_detail(
                    DiagnosticKey::InvalidInput,
                    "rpc_params",
                ))
            })?;
        let mut payload = Vec::new();
        encode_rpc_request_bin_parts(
            &mut payload,
            IPC_PROTOCOL_VERSION,
            request_id,
            method,
            params.get(),
            binary_body,
        )
        .map_err(MuxCallError::NotSent)?;
        self.call_encoded(
            encode_checked(request_id, payload)?,
            limit,
            coordinator,
            data_dir,
            relaunch,
        )
        .await
    }

    async fn call_encoded(
        &self,
        encoded: EncodedRequest,
        limit: Duration,
        coordinator: &RelaunchCoordinator,
        data_dir: Option<&Path>,
        relaunch: Option<&DaemonRelauncher>,
    ) -> Result<DaemonRpcResponse, MuxCallError> {
        let mut retried_after_upgrade = false;
        let (conn, resp_rx) = loop {
            match self.get_or_connect(coordinator, data_dir, relaunch).await? {
                ConnectOutcome::SingleShot => {
                    let before_gen = coordinator.daemon_generation();
                    let stream = self
                        .open_stream_or_relaunch(coordinator, data_dir, relaunch)
                        .await?;
                    if !retried_after_upgrade && coordinator.daemon_generation() != before_gen {
                        retried_after_upgrade = true;
                        drop(stream);
                        continue;
                    }
                    return self.call_single_shot_on(stream, encoded, limit).await;
                }
                ConnectOutcome::Mux(c) => {
                    // re-check `alive` under `pending.lock()` before inserting so a waiter
                    // is never parked on a connection whose reader/writer already drained `pending`.
                    let mut pending = c.pending.lock();
                    if c.is_alive() {
                        let (resp_tx, resp_rx) = oneshot::channel();
                        pending.insert(encoded.request_id, resp_tx);
                        drop(pending);
                        break (c, resp_rx);
                    }
                    drop(pending);
                    self.evict_if_same(&c).await;
                }
            }
        };
        self.write_await(conn, encoded, resp_rx, limit).await
    }

    async fn call_single_shot_on(
        &self,
        mut stream: DaemonStream,
        encoded: EncodedRequest,
        limit: Duration,
    ) -> Result<DaemonRpcResponse, MuxCallError> {
        let EncodedRequest {
            request_id,
            payload,
        } = encoded;
        write_raw_ipc_frame(&mut stream, &payload)
            .await
            .map_err(MuxCallError::Transport)?;
        drop(payload);
        let response: DaemonRpcResponse = read_ipc_frame_within(&mut stream, limit)
            .await
            .map_err(MuxCallError::Transport)?;
        validate_response(response, request_id)
    }

    async fn write_await(
        &self,
        conn: Arc<MuxConnection>,
        encoded: EncodedRequest,
        resp_rx: oneshot::Receiver<BistreResult<DaemonRpcResponse>>,
        limit: Duration,
    ) -> Result<DaemonRpcResponse, MuxCallError> {
        let EncodedRequest {
            request_id,
            payload,
        } = encoded;
        let deadline = tokio::time::Instant::now() + limit;
        let unavailable = || BistreError::new(DiagnosticKey::DaemonUnavailable);
        let timeout_err =
            || BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_timeout");
        let (written_tx, written_rx) = oneshot::channel();
        let frame = OutboundFrame {
            payload,
            written_tx,
        };
        // wrap both channel enqueue and frame write completion inside `deadline` so a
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
                    Ok(true) => {
                        self.sync_coordinator_generation(coordinator);
                        open_daemon_stream(&self.endpoint)
                            .await
                            .map_err(MuxCallError::NotSent)
                    }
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
        self.sync_coordinator_generation(coordinator);
        if self.mux_unsupported.load(Ordering::Acquire) {
            return Ok(ConnectOutcome::SingleShot);
        }
        let mut slot = self.conn.lock().await;
        if let Some(existing) = slot.as_ref()
            && existing.is_alive()
        {
            return Ok(ConnectOutcome::Mux(Arc::clone(existing)));
        }
        if let Some(dead) = slot.take() {
            dead.close();
            let mut active = self.active_conn.lock();
            if active.as_ref().is_some_and(|cur| Arc::ptr_eq(cur, &dead)) {
                *active = None;
            }
        }
        let mut stream = self
            .open_stream_or_relaunch(coordinator, data_dir, relaunch)
            .await?;
        let open_req = DaemonRpcRequest {
            protocol_version: IPC_PROTOCOL_VERSION,
            request_id: 0,
            method: IPC_MUX_OPEN.to_owned(),
            params: Box::default(),
            binary_body: None,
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
    /// even if `self.conn` is contended by an in-flight connect.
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

fn encode_checked(request_id: u64, payload: Vec<u8>) -> Result<EncodedRequest, MuxCallError> {
    if payload.len() > MAX_IPC_FRAME_BYTES {
        return Err(MuxCallError::NotSent(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "ipc_frame_too_large",
        )));
    }
    Ok(EncodedRequest {
        request_id,
        payload,
    })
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
