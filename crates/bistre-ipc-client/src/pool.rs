//! Persistent multiplexed local IPC connection pool and cancel-safe frame reader.
//!
//! Eliminates per-RPC Named Pipe / Unix Domain Socket reconnects by negotiating one persistent
//! bidirectional stream via `IPC_MUX_OPEN` and multiplexing concurrent requests by `request_id`.
//! Uses `parking_lot::Mutex` (non-poisonable) and strictly preserves `D5-6` non-replay semantics.

use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Duration;

use bistre_protocol::{
    BistreError, BistreResult, DaemonRpcRequest, DaemonRpcResponse, DiagnosticKey,
    IPC_PROTOCOL_VERSION,
};
use parking_lot::Mutex;
use tokio::sync::oneshot;

use crate::DaemonRelauncher;
use crate::client::{
    DaemonStream, IPC_FRAME_TIMEOUT, IPC_MUX_OPEN, open_daemon_stream, read_ipc_frame_within,
    write_ipc_frame,
};
use crate::pool_conn::{
    EncodedRequest, MuxConnection, OutboundFrame, PendingGuard, call_single_shot_on,
    encode_raw_bin_checked, encode_raw_json_checked, encode_rpc_request_checked, register_pending,
    sleep_retry_backoff, validate_response,
};
pub use crate::pool_reader::PersistentFrameReader;
use crate::relaunch::RelaunchCoordinator;

const MAX_MUX_CONNECT_ATTEMPTS: usize = 3;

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

enum EnqueueOutcome {
    Sent(oneshot::Receiver<BistreResult<()>>),
    Stale(EncodedRequest),
    TimedOut,
}

/// Persistent multiplexed client pool shared by `IpcRawClient` and `LocalIpcEngine`.
pub struct IpcMuxPool {
    endpoint: String,
    conn: tokio::sync::Mutex<Option<Arc<MuxConnection>>>,
    active_conn: Mutex<Option<Arc<MuxConnection>>>,
    mux_unsupported: AtomicBool,
    seen_generation: AtomicU64,
    close_epoch: AtomicU64,
}

impl std::fmt::Debug for IpcMuxPool {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("IpcMuxPool")
            .field("endpoint", &self.endpoint)
            .finish_non_exhaustive()
    }
}

impl Drop for IpcMuxPool {
    fn drop(&mut self) {
        self.close_now();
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
            close_epoch: AtomicU64::new(0),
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
            close_epoch: AtomicU64::new(0),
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
        self.call_encoded(
            encode_rpc_request_checked(request)?,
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
        self.call_encoded(
            encode_raw_json_checked(request_id, method, params_json)?,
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
        self.call_encoded(
            encode_raw_bin_checked(request_id, method, params_json, binary_body)?,
            limit,
            coordinator,
            data_dir,
            relaunch,
        )
        .await
    }

    async fn call_encoded(
        &self,
        mut encoded: EncodedRequest,
        limit: Duration,
        coordinator: &RelaunchCoordinator,
        data_dir: Option<&Path>,
        relaunch: Option<&DaemonRelauncher>,
    ) -> Result<DaemonRpcResponse, MuxCallError> {
        let deadline = tokio::time::Instant::now() + limit;
        let mut retried_after_upgrade = false;
        for attempt in 0..MAX_MUX_CONNECT_ATTEMPTS {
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
                    return call_single_shot_on(stream, encoded, limit).await;
                }
                ConnectOutcome::Mux(conn) => {
                    let Some((resp_rx, guard)) = register_pending(&conn, encoded.request_id) else {
                        self.evict_if_same(&conn).await;
                        sleep_retry_backoff(attempt, deadline).await;
                        continue;
                    };
                    let request_id = encoded.request_id;
                    match self.enqueue_frame(&conn, encoded, deadline).await {
                        EnqueueOutcome::Sent(written_rx) => {
                            return self
                                .await_written_and_reply(
                                    conn, request_id, written_rx, resp_rx, guard, deadline,
                                )
                                .await;
                        }
                        EnqueueOutcome::Stale(unsent) => {
                            drop(guard);
                            self.evict_if_same(&conn).await;
                            encoded = unsent;
                            sleep_retry_backoff(attempt, deadline).await;
                        }
                        EnqueueOutcome::TimedOut => {
                            drop(guard);
                            self.evict_if_same(&conn).await;
                            return Err(MuxCallError::NotSent(BistreError::with_detail(
                                DiagnosticKey::DaemonUnavailable,
                                "ipc_timeout",
                            )));
                        }
                    }
                }
            }
        }
        Err(MuxCallError::NotSent(BistreError::with_detail(
            DiagnosticKey::DaemonUnavailable,
            "ipc_mux_connect_exhausted",
        )))
    }

    async fn enqueue_frame(
        &self,
        conn: &Arc<MuxConnection>,
        encoded: EncodedRequest,
        deadline: tokio::time::Instant,
    ) -> EnqueueOutcome {
        let EncodedRequest {
            request_id,
            payload,
        } = encoded;
        let (written_tx, written_rx) = oneshot::channel();
        let frame = OutboundFrame {
            payload,
            written_tx,
        };
        match tokio::time::timeout_at(deadline, conn.outbound_tx.send(frame)).await {
            Ok(Ok(())) => EnqueueOutcome::Sent(written_rx),
            Ok(Err(send_err)) => EnqueueOutcome::Stale(EncodedRequest {
                request_id,
                payload: send_err.0.payload,
            }),
            Err(_) => EnqueueOutcome::TimedOut,
        }
    }

    async fn await_written_and_reply(
        &self,
        conn: Arc<MuxConnection>,
        request_id: u64,
        written_rx: oneshot::Receiver<BistreResult<()>>,
        resp_rx: oneshot::Receiver<BistreResult<DaemonRpcResponse>>,
        mut guard: PendingGuard,
        deadline: tokio::time::Instant,
    ) -> Result<DaemonRpcResponse, MuxCallError> {
        let unavailable = || BistreError::new(DiagnosticKey::DaemonUnavailable);
        let timeout_err =
            || BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_timeout");
        match tokio::time::timeout_at(deadline, written_rx).await {
            Ok(Ok(Ok(()))) => {}
            Ok(Ok(Err(err))) => {
                self.evict_if_same(&conn).await;
                return Err(MuxCallError::Transport(err));
            }
            Ok(Err(_)) => {
                self.evict_if_same(&conn).await;
                return Err(MuxCallError::Transport(unavailable()));
            }
            Err(_) => {
                self.evict_if_same(&conn).await;
                return Err(MuxCallError::Transport(timeout_err()));
            }
        }
        let response = match tokio::time::timeout_at(deadline, resp_rx).await {
            Ok(Ok(Ok(resp))) => {
                guard.disarm();
                resp
            }
            Ok(Ok(Err(err))) => {
                guard.disarm();
                self.evict_if_same(&conn).await;
                return Err(MuxCallError::Transport(err));
            }
            Ok(Err(_)) => {
                guard.disarm();
                self.evict_if_same(&conn).await;
                return Err(MuxCallError::Transport(unavailable()));
            }
            Err(_) => {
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
        let close_epoch = self.close_epoch.load(Ordering::Acquire);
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
        if self.close_epoch.load(Ordering::Acquire) != close_epoch {
            return Err(MuxCallError::NotSent(BistreError::new(
                DiagnosticKey::DaemonUnavailable,
            )));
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

    /// Releases excess capacity retained by idle pool structures without dropping the connection.
    pub fn shrink_idle(&self) {
        if let Some(conn) = self.active_conn.lock().as_ref() {
            conn.shrink_idle();
        }
    }

    /// Closes any open persistent connection cleanly on engine shutdown or drop,
    /// even if `self.conn` is contended by an in-flight connect.
    pub fn close_now(&self) {
        self.close_epoch.fetch_add(1, Ordering::AcqRel);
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

#[cfg(test)]
#[path = "pool_tests.rs"]
mod tests;
