//! Windows OS-native `wss://` WebSocket transport backed by `WinHttpWebSocketCompleteUpgrade`.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
#[cfg(windows)]
use std::time::Duration;

use bistre_protocol::{BistreResult, lock_or_recover};
use tokio::sync::mpsc;

use crate::media::live_voice_ws::WsReaderMsg;
#[cfg(windows)]
use crate::voice::LiveTarget;
use crate::voice::MAX_WS_FRAME_BYTES;

#[cfg(windows)]
use super::winhttp_ffi::{
    ERROR_WINHTTP_OPERATION_CANCELLED, ERROR_WINHTTP_TIMEOUT, RawWsHandle,
    WINHTTP_WEB_SOCKET_BINARY_FRAGMENT_BUFFER_TYPE, WINHTTP_WEB_SOCKET_BINARY_MESSAGE_BUFFER_TYPE,
    WINHTTP_WEB_SOCKET_CLOSE_BUFFER_TYPE, WINHTTP_WEB_SOCKET_UTF8_FRAGMENT_BUFFER_TYPE,
    WINHTTP_WS_UTF8_MESSAGE, WinHttpHandle, add_request_headers, complete_ws_upgrade, connect,
    open_request, open_sync_session, prepare_ws_upgrade, query_status_code, send_and_receive_sync,
    ws_close_normal_raw, ws_receive_raw, ws_send_utf8_raw,
};

#[cfg(not(windows))]
const ERROR_WINHTTP_TIMEOUT: u32 = 12_002;
#[cfg(not(windows))]
const ERROR_WINHTTP_OPERATION_CANCELLED: u32 = 12_017;
#[cfg(not(windows))]
const WINHTTP_WEB_SOCKET_BINARY_MESSAGE_BUFFER_TYPE: i32 = 0;
#[cfg(not(windows))]
const WINHTTP_WEB_SOCKET_BINARY_FRAGMENT_BUFFER_TYPE: i32 = 1;
#[cfg(not(windows))]
const WINHTTP_WS_UTF8_MESSAGE: i32 = 2;
#[cfg(not(windows))]
const WINHTTP_WEB_SOCKET_UTF8_FRAGMENT_BUFFER_TYPE: i32 = 3;
#[cfg(not(windows))]
const WINHTTP_WEB_SOCKET_CLOSE_BUFFER_TYPE: i32 = 4;

const WS_RECV_CHUNK: usize = 16 * 1024;

/// Backend operations for a cancelable `WinHTTP` WebSocket handle.
pub(super) trait WsHandleBackend: Send + Sync + 'static {
    type Raw: Copy + Send + Sync;

    fn raw(&self) -> Self::Raw;
    fn receive_raw(raw: Self::Raw, buf: &mut [u8]) -> Result<(usize, i32), u32>;
    fn send_utf8_raw(raw: Self::Raw, payload: &[u8]) -> Result<(), u32>;
    fn close_normal_raw(raw: Self::Raw);
}

#[cfg(windows)]
impl WsHandleBackend for WinHttpHandle {
    type Raw = RawWsHandle;

    fn raw(&self) -> Self::Raw {
        self.raw_ws_handle()
    }

    fn receive_raw(raw: Self::Raw, buf: &mut [u8]) -> Result<(usize, i32), u32> {
        ws_receive_raw(raw, buf)
    }

    fn send_utf8_raw(raw: Self::Raw, payload: &[u8]) -> Result<(), u32> {
        ws_send_utf8_raw(raw, payload)
    }

    fn close_normal_raw(raw: Self::Raw) {
        ws_close_normal_raw(raw);
    }
}

/// Cancelable WebSocket handle wrapper that closes the underlying handle at most once.
pub(super) struct CloseableWsHandle<H: WsHandleBackend> {
    handle: Mutex<Option<H>>,
    closed: AtomicBool,
}

impl<H: WsHandleBackend> CloseableWsHandle<H> {
    pub(super) fn new(handle: H) -> Self {
        Self {
            handle: Mutex::new(Some(handle)),
            closed: AtomicBool::new(false),
        }
    }

    pub(super) fn is_closed(&self) -> bool {
        self.closed.load(Ordering::Acquire)
    }

    /// Marks the handle closed and drops the owned handle outside the lock to wake readers.
    pub(super) fn close(&self) {
        if self.closed.swap(true, Ordering::AcqRel) {
            return;
        }
        let handle = lock_or_recover(&self.handle, "winhttp_ws_handle").take();
        drop(handle);
    }

    fn open_raw(&self) -> Option<H::Raw> {
        if self.is_closed() {
            return None;
        }
        let guard = lock_or_recover(&self.handle, "winhttp_ws_handle");
        guard.as_ref().map(H::raw)
    }

    fn receive(&self, buf: &mut [u8]) -> Result<(usize, i32), u32> {
        let Some(raw) = self.open_raw() else {
            return Err(ERROR_WINHTTP_OPERATION_CANCELLED);
        };
        H::receive_raw(raw, buf)
    }

    fn send_utf8(&self, payload: &[u8]) -> Result<(), u32> {
        let Some(raw) = self.open_raw() else {
            return Err(ERROR_WINHTTP_OPERATION_CANCELLED);
        };
        H::send_utf8_raw(raw, payload)
    }

    fn close_normal(&self) {
        if let Some(raw) = self.open_raw() {
            H::close_normal_raw(raw);
        }
    }
}

/// Active `WinHTTP` WebSocket session for `wss://` live voice sessions on Windows.
pub(super) struct WsSession<H: WsHandleBackend, C, S> {
    ws: Arc<CloseableWsHandle<H>>,
    _conn: C,
    _session: S,
}

#[cfg(windows)]
pub(crate) struct WinHttpWsSession(WsSession<WinHttpHandle, WinHttpHandle, WinHttpHandle>);

impl<H: WsHandleBackend, C, S> Drop for WsSession<H, C, S> {
    fn drop(&mut self) {
        self.ws.close();
    }
}

impl<H: WsHandleBackend, C, S> WsSession<H, C, S> {
    /// Sends a UTF-8 text WebSocket message via `WinHttpWebSocketSend`.
    pub(super) async fn send_text(&self, text: String) -> BistreResult<()> {
        let ws = Arc::clone(&self.ws);
        crate::task_spawn::spawn_blocking_erased(move || send_ws_message(&ws, text.as_bytes()))
            .await
            .map_err(|_| crate::tool_spill::err_provider("ws_write_join"))?
    }

    /// Sends a WebSocket close frame via `WinHttpWebSocketClose`.
    pub(super) async fn send_close(&self) -> BistreResult<()> {
        let ws = Arc::clone(&self.ws);
        crate::task_spawn::spawn_blocking_erased(move || ws.close_normal())
            .await
            .map_err(|_| crate::tool_spill::err_provider("ws_close_join"))
    }

    /// Spawns a blocking reader loop forwarding `WinHTTP` WebSocket frames to `tx`.
    pub(super) fn spawn_reader(
        &self,
        tx: mpsc::Sender<WsReaderMsg>,
    ) -> crate::task_spawn::ErasedJoinHandle<()> {
        let ws = Arc::clone(&self.ws);
        crate::task_spawn::spawn_blocking_erased(move || run_winhttp_ws_reader(&ws, &tx))
    }
}

impl<H: WsHandleBackend, C: Send + Sync + 'static, S: Send + Sync + 'static>
    crate::media::live_voice::LiveFrameTransport for WsSession<H, C, S>
{
    fn spawn_reader(&mut self, tx: mpsc::Sender<WsReaderMsg>) -> Option<tokio::task::AbortHandle> {
        Some(Self::spawn_reader(self, tx).abort_handle())
    }

    fn send_text(&mut self, text: String) -> crate::media::live_voice::TransportFut<'_> {
        Box::pin(Self::send_text(self, text))
    }

    /// `WinHTTP` answers WebSocket Ping frames natively inside `WinHttpWebSocketReceive`.
    fn send_pong(&mut self, _payload: Vec<u8>) -> crate::media::live_voice::TransportFut<'_> {
        Box::pin(std::future::ready(Ok(())))
    }

    fn send_close(&mut self) -> crate::media::live_voice::TransportFut<'_> {
        Box::pin(Self::send_close(self))
    }
}

#[cfg(windows)]
impl crate::media::live_voice::LiveFrameTransport for WinHttpWsSession {
    fn spawn_reader(&mut self, tx: mpsc::Sender<WsReaderMsg>) -> Option<tokio::task::AbortHandle> {
        Some(self.0.spawn_reader(tx).abort_handle())
    }

    fn send_text(&mut self, text: String) -> crate::media::live_voice::TransportFut<'_> {
        Box::pin(self.0.send_text(text))
    }

    /// `WinHTTP` answers WebSocket Ping frames natively inside `WinHttpWebSocketReceive`.
    fn send_pong(&mut self, _payload: Vec<u8>) -> crate::media::live_voice::TransportFut<'_> {
        Box::pin(std::future::ready(Ok(())))
    }

    fn send_close(&mut self) -> crate::media::live_voice::TransportFut<'_> {
        Box::pin(self.0.send_close())
    }
}

/// Opens a TLS-verified `wss://` WebSocket connection using `WinHttpWebSocketCompleteUpgrade`.
#[cfg(windows)]
pub(crate) async fn connect_winhttp_ws(
    target: &LiveTarget,
    timeout: Duration,
) -> BistreResult<WinHttpWsSession> {
    let host = target.host.clone();
    let port = target.port;
    let path = target.path_and_query.clone();
    let headers = target.headers.clone();
    tokio::time::timeout(
        timeout,
        crate::task_spawn::spawn_blocking_erased(move || {
            connect_winhttp_ws_blocking(&host, port, &path, &headers, timeout)
        }),
    )
    .await
    .map_err(|_| crate::tool_spill::err_provider("ws_handshake_timeout"))?
    .map_err(|_| crate::tool_spill::err_provider("live_tls"))?
}

#[cfg(windows)]
fn connect_winhttp_ws_blocking(
    host: &str,
    port: u16,
    path_and_query: &str,
    headers: &[(String, String)],
    timeout: Duration,
) -> BistreResult<WinHttpWsSession> {
    let session = open_sync_session(super::USER_AGENT)
        .map_err(|_| crate::tool_spill::err_internal("live_tls_config"))?;
    let conn =
        connect(&session, host, port).map_err(|_| crate::tool_spill::err_provider("live_tcp"))?;
    let request = open_request(&conn, "GET", path_and_query, true)
        .map_err(|_| crate::tool_spill::err_provider("live_tls"))?;
    let ws = upgrade_ws_request(&request, headers, timeout)?;
    Ok(WinHttpWsSession(WsSession {
        ws: Arc::new(CloseableWsHandle::new(ws)),
        _conn: conn,
        _session: session,
    }))
}

#[cfg(windows)]
fn upgrade_ws_request(
    request: &WinHttpHandle,
    headers: &[(String, String)],
    timeout: Duration,
) -> BistreResult<WinHttpHandle> {
    let ms = i32::try_from(timeout.as_millis()).unwrap_or(15_000);
    prepare_ws_upgrade(request, ms);
    let mut hdrs = String::new();
    for (k, v) in headers {
        hdrs.push_str(k);
        hdrs.push_str(": ");
        hdrs.push_str(v);
        hdrs.push_str("\r\n");
    }
    add_request_headers(request, &hdrs).map_err(|_| crate::tool_spill::err_provider("live_tls"))?;
    send_and_receive_sync(request).map_err(|_| crate::tool_spill::err_provider("live_tls"))?;
    let status =
        query_status_code(request).map_err(|_| crate::tool_spill::err_provider("live_tls"))?;
    if status != 101 {
        return Err(crate::tool_spill::err_provider(format!("ws_http_{status}")));
    }
    complete_ws_upgrade(request).map_err(|_| crate::tool_spill::err_provider("ws_upgrade_failed"))
}

fn send_ws_message<H: WsHandleBackend>(
    ws: &CloseableWsHandle<H>,
    payload: &[u8],
) -> BistreResult<()> {
    if u32::try_from(payload.len()).is_err() {
        return Err(crate::tool_spill::err_invalid("ws_frame_too_large"));
    }
    ws.send_utf8(payload)
        .map_err(|_| crate::tool_spill::err_provider("ws_write"))
}

fn run_winhttp_ws_reader<H: WsHandleBackend>(
    ws: &CloseableWsHandle<H>,
    tx: &mpsc::Sender<WsReaderMsg>,
) {
    let mut chunk = vec![0_u8; WS_RECV_CHUNK];
    let mut assembled = Vec::new();
    loop {
        if ws.is_closed() || tx.is_closed() {
            return;
        }
        let (n, buf_type) = match ws.receive(&mut chunk) {
            Ok(pair) => pair,
            Err(ERROR_WINHTTP_TIMEOUT) => {
                if ws.is_closed() || tx.is_closed() {
                    return;
                }
                continue;
            }
            Err(_) => {
                if !ws.is_closed()
                    && tx
                        .blocking_send(Err(crate::tool_spill::err_provider("ws_read")))
                        .is_err()
                {
                    tracing::trace!("winhttp ws reader error send dropped");
                }
                return;
            }
        };
        if buf_type == WINHTTP_WEB_SOCKET_CLOSE_BUFFER_TYPE {
            if tx.blocking_send(Ok(None)).is_err() {
                tracing::trace!("winhttp ws reader close send dropped");
            }
            return;
        }
        if assembled.len().saturating_add(n) > MAX_WS_FRAME_BYTES {
            if tx
                .blocking_send(Err(crate::tool_spill::err_provider("ws_frame_cap")))
                .is_err()
            {
                tracing::trace!("winhttp ws reader cap send dropped");
            }
            return;
        }
        assembled.extend_from_slice(chunk.get(..n).unwrap_or(&[]));
        let is_complete = buf_type == WINHTTP_WS_UTF8_MESSAGE
            || buf_type == WINHTTP_WEB_SOCKET_BINARY_MESSAGE_BUFFER_TYPE;
        let is_fragment = buf_type == WINHTTP_WEB_SOCKET_UTF8_FRAGMENT_BUFFER_TYPE
            || buf_type == WINHTTP_WEB_SOCKET_BINARY_FRAGMENT_BUFFER_TYPE;
        if is_complete {
            let opcode: u8 = if buf_type == WINHTTP_WS_UTF8_MESSAGE {
                0x1
            } else {
                0x2
            };
            let msg = Ok(Some((opcode, std::mem::take(&mut assembled))));
            assembled.clear();
            if tx.blocking_send(msg).is_err() {
                return;
            }
        } else if !is_fragment {
            assembled.clear();
        }
    }
}

#[cfg(test)]
mod tests {
    use std::collections::VecDeque;
    use std::sync::atomic::AtomicUsize;
    use std::sync::{Condvar, LazyLock};
    use std::time::Duration;

    use super::*;

    type MockRecvItem = Result<(Vec<u8>, i32), u32>;

    struct MockWsState {
        closed: Mutex<bool>,
        cv: Condvar,
        entered_receive: AtomicBool,
        close_calls: AtomicUsize,
        receive_queue: Mutex<VecDeque<MockRecvItem>>,
    }

    impl MockWsState {
        fn new() -> Self {
            Self {
                closed: Mutex::new(false),
                cv: Condvar::new(),
                entered_receive: AtomicBool::new(false),
                close_calls: AtomicUsize::new(0),
                receive_queue: Mutex::new(VecDeque::new()),
            }
        }

        fn wait_for_receive_entry(&self) {
            let guard = lock_or_recover(&self.closed, "mock_ws_wait");
            let (_guard, timeout) =
                match self
                    .cv
                    .wait_timeout_while(guard, Duration::from_secs(2), |_| {
                        !self.entered_receive.load(Ordering::Acquire)
                    }) {
                    Ok(pair) => pair,
                    Err(poisoned) => poisoned.into_inner(),
                };
            assert!(!timeout.timed_out(), "reader did not enter receive in time");
        }
    }

    static MOCK_REGISTRY: LazyLock<Mutex<Vec<Arc<MockWsState>>>> =
        LazyLock::new(|| Mutex::new(Vec::new()));

    struct MockWsHandle {
        id: usize,
        state: Arc<MockWsState>,
    }

    impl MockWsHandle {
        fn new(state: Arc<MockWsState>) -> Self {
            let mut reg = lock_or_recover(&MOCK_REGISTRY, "mock_ws_reg");
            let id = reg.len();
            reg.push(Arc::clone(&state));
            Self { id, state }
        }
    }

    impl Drop for MockWsHandle {
        fn drop(&mut self) {
            self.state.close_calls.fetch_add(1, Ordering::AcqRel);
            *lock_or_recover(&self.state.closed, "mock_ws_close") = true;
            self.state.cv.notify_all();
        }
    }

    impl WsHandleBackend for MockWsHandle {
        type Raw = usize;

        fn raw(&self) -> Self::Raw {
            self.id
        }

        fn receive_raw(raw: Self::Raw, buf: &mut [u8]) -> Result<(usize, i32), u32> {
            let Some(state) = lock_or_recover(&MOCK_REGISTRY, "mock_ws_reg")
                .get(raw)
                .map(Arc::clone)
            else {
                return Err(ERROR_WINHTTP_OPERATION_CANCELLED);
            };
            if let Some(next) = lock_or_recover(&state.receive_queue, "mock_ws_q").pop_front() {
                return match next {
                    Ok((data, kind)) => {
                        let n = data.len().min(buf.len());
                        if let (Some(dst), Some(src)) = (buf.get_mut(..n), data.get(..n)) {
                            dst.copy_from_slice(src);
                        }
                        Ok((n, kind))
                    }
                    Err(code) => Err(code),
                };
            }
            let mut closed = lock_or_recover(&state.closed, "mock_ws_recv");
            state.entered_receive.store(true, Ordering::Release);
            state.cv.notify_all();
            while !*closed {
                closed = match state.cv.wait(closed) {
                    Ok(g) => g,
                    Err(p) => p.into_inner(),
                };
            }
            Err(ERROR_WINHTTP_OPERATION_CANCELLED)
        }

        fn send_utf8_raw(_raw: Self::Raw, _payload: &[u8]) -> Result<(), u32> {
            Ok(())
        }

        fn close_normal_raw(_raw: Self::Raw) {}
    }

    #[tokio::test]
    async fn dropping_session_closes_handle_once_and_unblocks_reader() {
        let state = Arc::new(MockWsState::new());
        let session = WsSession {
            ws: Arc::new(CloseableWsHandle::new(MockWsHandle::new(Arc::clone(
                &state,
            )))),
            _conn: (),
            _session: (),
        };
        let ws_clone = Arc::clone(&session.ws);
        let (tx, mut rx) = mpsc::channel(4);
        let reader = session.spawn_reader(tx);

        state.wait_for_receive_entry();
        assert!(state.entered_receive.load(Ordering::Acquire));
        assert_eq!(state.close_calls.load(Ordering::Acquire), 0);

        drop(session);
        // Closing again after drop must be a no-op.
        ws_clone.close();
        assert_eq!(state.close_calls.load(Ordering::Acquire), 1);

        let joined = tokio::time::timeout(Duration::from_secs(2), reader).await;
        assert!(
            joined.is_ok(),
            "blocking reader must exit promptly on session drop"
        );
        assert!(
            rx.try_recv().is_err(),
            "teardown must not emit spurious ws_read error"
        );
    }

    #[tokio::test]
    async fn receive_timeout_loops_while_open_and_stops_when_closed() {
        let state = Arc::new(MockWsState::new());
        {
            let mut q = lock_or_recover(&state.receive_queue, "mock_ws_q");
            q.push_back(Err(ERROR_WINHTTP_TIMEOUT));
            q.push_back(Ok((b"hello".to_vec(), WINHTTP_WS_UTF8_MESSAGE)));
            q.push_back(Err(ERROR_WINHTTP_TIMEOUT));
        }
        let session = WsSession {
            ws: Arc::new(CloseableWsHandle::new(MockWsHandle::new(Arc::clone(
                &state,
            )))),
            _conn: (),
            _session: (),
        };
        let (tx, mut rx) = mpsc::channel(4);
        let reader = session.spawn_reader(tx);

        let msg = tokio::time::timeout(Duration::from_secs(2), rx.recv()).await;
        assert!(matches!(msg, Ok(Some(Ok(Some((0x1, ref data))))) if data == b"hello"));

        state.wait_for_receive_entry();
        drop(session);
        let joined = tokio::time::timeout(Duration::from_secs(2), reader).await;
        assert!(joined.is_ok());
        assert_eq!(state.close_calls.load(Ordering::Acquire), 1);
    }
}
