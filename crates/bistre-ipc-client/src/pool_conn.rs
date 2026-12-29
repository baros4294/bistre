//! Multiplexed IPC connection lifecycle, reader/writer task coordination, and cancellation guard.

use std::collections::HashMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use bistre_protocol::{
    BinaryIpcFrame, BistreError, BistreResult, DaemonRpcRequest, DaemonRpcResponse, DiagnosticKey,
    IPC_PROTOCOL_VERSION, encode_rpc_request_bin_parts, encode_rpc_request_parts,
};
use parking_lot::Mutex;
use tokio::sync::{Notify, mpsc, oneshot};

use crate::client::{
    DaemonStream, MAX_IPC_FRAME_BYTES, read_ipc_frame_within, write_raw_ipc_frame,
};
use crate::pool::MuxCallError;
use crate::pool_reader::PersistentFrameReader;

const MUX_WRITE_QUEUE_CAP: usize = 64;
const MUX_RETRY_BACKOFFS_MS: [u64; 2] = [10, 25];
/// Baseline capacity retained by the multiplexed `pending` map after a concurrent burst drains.
const PENDING_MAP_BASELINE_CAP: usize = 16;

pub(crate) struct EncodedRequest {
    pub(crate) request_id: u64,
    pub(crate) payload: Vec<u8>,
}

pub(crate) struct OutboundFrame {
    pub(crate) payload: Vec<u8>,
    pub(crate) written_tx: oneshot::Sender<BistreResult<()>>,
}

pub(crate) type PendingMap =
    Arc<Mutex<HashMap<u64, oneshot::Sender<BistreResult<DaemonRpcResponse>>>>>;

/// RAII guard that removes an in-flight `request_id` from `pending` if the caller future is
/// cancelled (dropped) before receiving a reply.
pub(crate) struct PendingGuard {
    pending: PendingMap,
    request_id: u64,
    active: bool,
}

impl PendingGuard {
    pub(crate) fn new(pending: PendingMap, request_id: u64) -> Self {
        Self {
            pending,
            request_id,
            active: true,
        }
    }

    pub(crate) fn disarm(&mut self) {
        self.active = false;
    }
}

impl Drop for PendingGuard {
    fn drop(&mut self) {
        if self.active {
            let mut map = self.pending.lock();
            map.remove(&self.request_id);
            shrink_pending_if_idle(&mut map);
        }
    }
}

pub(crate) struct MuxConnection {
    pub(crate) outbound_tx: mpsc::Sender<OutboundFrame>,
    pub(crate) pending: PendingMap,
    pub(crate) alive: Arc<AtomicBool>,
    pub(crate) shutdown: Arc<Notify>,
    pub(crate) reader_task: Mutex<Option<tokio::task::JoinHandle<()>>>,
    pub(crate) writer_task: Mutex<Option<tokio::task::JoinHandle<()>>>,
}

impl MuxConnection {
    pub(crate) fn spawn(stream: DaemonStream) -> Arc<Self> {
        let (mut reader, mut writer) = tokio::io::split(stream);
        let (outbound_tx, mut outbound_rx) = mpsc::channel::<OutboundFrame>(MUX_WRITE_QUEUE_CAP);
        let pending: PendingMap = Arc::new(Mutex::new(HashMap::new()));
        let alive = Arc::new(AtomicBool::new(true));
        let shutdown = Arc::new(Notify::new());

        let writer_pending = Arc::clone(&pending);
        let writer_alive = Arc::clone(&alive);
        let writer_shutdown = Arc::clone(&shutdown);
        let writer_task = crate::task_spawn::spawn_erased(async move {
            loop {
                let maybe_frame = tokio::select! {
                    biased;
                    () = writer_shutdown.notified() => None,
                    frame = outbound_rx.recv() => frame,
                };
                let Some(frame) = maybe_frame else {
                    break;
                };
                let OutboundFrame {
                    payload,
                    written_tx,
                } = frame;
                let res = write_raw_ipc_frame(&mut writer, &payload).await;
                drop(payload);
                let failed = res.is_err();
                if written_tx.send(res).is_err() {
                    tracing::debug!("IPC caller dropped before write completion");
                }
                if failed {
                    break;
                }
            }
            close_mux_half(&writer_alive, &writer_shutdown, &writer_pending);
        });

        let reader_pending = Arc::clone(&pending);
        let reader_alive = Arc::clone(&alive);
        let reader_shutdown = Arc::clone(&shutdown);
        let reader_task = crate::task_spawn::spawn_erased(async move {
            let mut frame_reader = PersistentFrameReader::default();
            loop {
                let read_res = tokio::select! {
                    biased;
                    () = reader_shutdown.notified() => break,
                    res = frame_reader.read_next::<_, DaemonRpcResponse>(&mut reader) => res,
                };
                let Ok(Some(resp)) = read_res else {
                    break;
                };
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
                    let waiter = map.remove(&resp.request_id);
                    let idle = map.is_empty();
                    if idle {
                        shrink_pending_if_idle(&mut map);
                    }
                    (waiter, idle)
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
            close_mux_half(&reader_alive, &reader_shutdown, &reader_pending);
        });

        Arc::new(Self {
            outbound_tx,
            pending,
            alive,
            shutdown,
            reader_task: Mutex::new(Some(reader_task)),
            writer_task: Mutex::new(Some(writer_task)),
        })
    }

    pub(crate) fn is_alive(&self) -> bool {
        self.alive.load(Ordering::Acquire) && !self.outbound_tx.is_closed()
    }

    pub(crate) fn shrink_idle(&self) {
        let mut map = self.pending.lock();
        shrink_pending_if_idle(&mut map);
    }

    pub(crate) fn close(&self) {
        self.alive.store(false, Ordering::Release);
        self.shutdown.notify_waiters();
        if let Some(task) = self.reader_task.lock().take() {
            task.abort();
        }
        if let Some(task) = self.writer_task.lock().take() {
            task.abort();
        }
        fail_all_pending(&self.pending, DiagnosticKey::DaemonUnavailable);
    }

    #[cfg(all(test, unix))]
    pub(crate) fn tasks_finished(&self) -> bool {
        let reader_done = self
            .reader_task
            .lock()
            .as_ref()
            .is_none_or(tokio::task::JoinHandle::is_finished);
        let writer_done = self
            .writer_task
            .lock()
            .as_ref()
            .is_none_or(tokio::task::JoinHandle::is_finished);
        reader_done && writer_done
    }
}

impl Drop for MuxConnection {
    fn drop(&mut self) {
        self.close();
    }
}

fn close_mux_half(alive: &AtomicBool, shutdown: &Notify, pending: &PendingMap) {
    alive.store(false, Ordering::Release);
    shutdown.notify_waiters();
    fail_all_pending(pending, DiagnosticKey::DaemonUnavailable);
}

fn shrink_pending_if_idle(
    map: &mut HashMap<u64, oneshot::Sender<BistreResult<DaemonRpcResponse>>>,
) {
    if map.is_empty() && map.capacity() > PENDING_MAP_BASELINE_CAP {
        map.shrink_to(PENDING_MAP_BASELINE_CAP);
    }
}

fn fail_all_pending(pending: &PendingMap, key: DiagnosticKey) {
    let waiters: Vec<_> = {
        let mut map = pending.lock();
        let drained: Vec<_> = map.drain().map(|(_, tx)| tx).collect();
        map.shrink_to_fit();
        drained
    };
    for tx in waiters {
        if tx.send(Err(BistreError::new(key))).is_err() {
            tracing::debug!("IPC waiter already dropped during disconnect");
        }
    }
}

pub(crate) fn encode_rpc_request_checked(
    request: DaemonRpcRequest,
) -> Result<EncodedRequest, MuxCallError> {
    let request_id = request.request_id;
    let mut payload = Vec::new();
    request
        .encode_binary(&mut payload)
        .map_err(MuxCallError::NotSent)?;
    drop(request);
    encode_checked(request_id, payload)
}

pub(crate) fn encode_raw_json_checked(
    request_id: u64,
    method: &str,
    params_json: &str,
) -> Result<EncodedRequest, MuxCallError> {
    let params: &serde_json::value::RawValue = serde_json::from_str(params_json).map_err(|_| {
        MuxCallError::NotSent(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "rpc_params",
        ))
    })?;
    let params_str = params.get();
    let mut payload = Vec::with_capacity(24 + method.len() + params_str.len());
    encode_rpc_request_parts(
        &mut payload,
        IPC_PROTOCOL_VERSION,
        request_id,
        method,
        params_str,
    )
    .map_err(MuxCallError::NotSent)?;
    encode_checked(request_id, payload)
}

pub(crate) fn encode_raw_bin_checked(
    request_id: u64,
    method: &str,
    params_json: &str,
    binary_body: &[u8],
) -> Result<EncodedRequest, MuxCallError> {
    let params: &serde_json::value::RawValue = serde_json::from_str(params_json).map_err(|_| {
        MuxCallError::NotSent(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "rpc_params",
        ))
    })?;
    let params_str = params.get();
    let mut payload = Vec::with_capacity(32 + method.len() + params_str.len() + binary_body.len());
    encode_rpc_request_bin_parts(
        &mut payload,
        IPC_PROTOCOL_VERSION,
        request_id,
        method,
        params_str,
        binary_body,
    )
    .map_err(MuxCallError::NotSent)?;
    encode_checked(request_id, payload)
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

pub(crate) fn validate_response(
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

pub(crate) async fn call_single_shot_on(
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

pub(crate) fn register_pending(
    conn: &Arc<MuxConnection>,
    request_id: u64,
) -> Option<(
    oneshot::Receiver<BistreResult<DaemonRpcResponse>>,
    PendingGuard,
)> {
    // Re-check `alive` under `pending.lock()` before inserting so a waiter
    // is never parked on a connection whose reader/writer already drained `pending`.
    let mut pending = conn.pending.lock();
    if !conn.is_alive() {
        return None;
    }
    let (resp_tx, resp_rx) = oneshot::channel();
    pending.insert(request_id, resp_tx);
    drop(pending);
    Some((
        resp_rx,
        PendingGuard::new(Arc::clone(&conn.pending), request_id),
    ))
}

pub(crate) async fn sleep_retry_backoff(attempt: usize, deadline: tokio::time::Instant) {
    let Some(&delay_ms) = MUX_RETRY_BACKOFFS_MS.get(attempt) else {
        return;
    };
    let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
    let sleep_for = Duration::from_millis(delay_ms).min(remaining);
    if !sleep_for.is_zero() {
        tokio::time::sleep(sleep_for).await;
    }
}

#[cfg(test)]
mod unit_tests {
    use super::*;

    #[test]
    fn pending_map_shrinks_to_baseline_after_burst_drains() {
        let pending: PendingMap = Arc::new(Mutex::new(HashMap::new()));
        let mut guards = Vec::with_capacity(128);
        for id in 0..128_u64 {
            let (tx, _rx) = oneshot::channel();
            pending.lock().insert(id, tx);
            guards.push(PendingGuard::new(Arc::clone(&pending), id));
        }
        assert!(pending.lock().capacity() >= 128);
        drop(guards);
        let guard = pending.lock();
        assert!(guard.is_empty());
        assert!(
            guard.capacity() <= PENDING_MAP_BASELINE_CAP * 2,
            "pending map capacity {} must shrink near baseline {}",
            guard.capacity(),
            PENDING_MAP_BASELINE_CAP
        );
    }
}
