//! Windows OS-native asynchronous `wss://` WebSocket transport backed by
//! `WINHTTP_FLAG_ASYNC` and `WinHttpWebSocketCompleteUpgrade`.

#[cfg(windows)]
use std::sync::Arc;
#[cfg(windows)]
use std::time::Duration;

use bistre_protocol::BistreResult;
#[cfg(windows)]
use bytes::Bytes;
use tokio::sync::mpsc;

#[cfg(windows)]
use super::winhttp_async::AsyncWinHttpRequest;
#[cfg(windows)]
use super::winhttp_ffi::{
    add_request_headers, connect, open_async_session, open_request, prepare_ws_upgrade,
};
#[cfg(windows)]
use super::winhttp_ws_async::{AsyncWinHttpWs, WsAsyncContext};
use super::winhttp_ws_state::{ERROR_WINHTTP_TIMEOUT, WsChunkAction, process_ws_chunk};

/// Inbound WebSocket frame event delivered from a platform reader task.
#[cfg(windows)]
pub type WsFrameEvent = BistreResult<Option<(u8, Vec<u8>)>>;
#[cfg(not(windows))]
type WsFrameEvent = BistreResult<Option<(u8, Vec<u8>)>>;

/// Active asynchronous `WinHTTP` WebSocket session for `wss://` live voice sessions on Windows.
#[cfg(windows)]
pub struct WinHttpWsSession {
    ws: AsyncWinHttpWs,
}

#[cfg(windows)]
impl std::fmt::Debug for WinHttpWsSession {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("WinHttpWsSession").finish_non_exhaustive()
    }
}

#[cfg(windows)]
impl WinHttpWsSession {
    pub async fn send_text(&self, text: String) -> BistreResult<()> {
        let payload = text.into_bytes();
        if u32::try_from(payload.len()).is_err() {
            return Err(bistre_runtime::errors::err_invalid("ws_frame_too_large"));
        }
        self.ws
            .send_utf8(payload)
            .await
            .map_err(|_| bistre_runtime::errors::err_provider("ws_write"))
    }

    pub async fn send_close(&self) -> BistreResult<()> {
        self.ws
            .send_close()
            .await
            .map_err(|_| bistre_runtime::errors::err_provider("ws_close"))
    }

    pub fn spawn_reader(
        &self,
        tx: mpsc::Sender<WsFrameEvent>,
        max_frame_bytes: usize,
    ) -> tokio::task::JoinHandle<()> {
        let ctx = self.ws.context();
        bistre_runtime::task_spawn::spawn_erased(run_winhttp_ws_reader(ctx, tx, max_frame_bytes))
    }
}

/// Opens a TLS-verified asynchronous `wss://` WebSocket connection using
/// `WINHTTP_FLAG_ASYNC` and `WinHttpWebSocketCompleteUpgrade`.
#[cfg(windows)]
pub async fn connect_winhttp_ws(
    host: &str,
    port: u16,
    path_and_query: &str,
    headers: &[(String, String)],
    timeout: Duration,
) -> BistreResult<WinHttpWsSession> {
    tokio::time::timeout(
        timeout,
        connect_winhttp_ws_async(host, port, path_and_query, headers, timeout),
    )
    .await
    .map_err(|_| bistre_runtime::errors::err_provider("ws_handshake_timeout"))?
}

#[cfg(windows)]
async fn connect_winhttp_ws_async(
    host: &str,
    port: u16,
    path_and_query: &str,
    headers: &[(String, String)],
    timeout: Duration,
) -> BistreResult<WinHttpWsSession> {
    let session = Arc::new(
        open_async_session(super::USER_AGENT)
            .map_err(|_| bistre_runtime::errors::err_internal("live_tls_config"))?,
    );
    let conn = Arc::new(
        connect(&session, host, port)
            .map_err(|_| bistre_runtime::errors::err_provider("live_tcp"))?,
    );
    let request = open_request(&conn, "GET", path_and_query, true)
        .map_err(|_| bistre_runtime::errors::err_provider("live_tls"))?;
    let timeout_ms = i32::try_from(timeout.as_millis()).unwrap_or(15_000);
    prepare_ws_upgrade(&request, timeout_ms)
        .map_err(|_| bistre_runtime::errors::err_provider("live_tls"))?;
    let mut hdrs = String::new();
    for (k, v) in headers {
        if k.is_empty()
            || k.bytes().any(|b| matches!(b, b'\r' | b'\n' | b'\0' | b':'))
            || v.bytes().any(|b| matches!(b, b'\r' | b'\n' | b'\0'))
        {
            return Err(bistre_runtime::errors::err_invalid("ws_invalid_header"));
        }
        hdrs.push_str(k);
        hdrs.push_str(": ");
        hdrs.push_str(v);
        hdrs.push_str("\r\n");
    }
    add_request_headers(&request, &hdrs)
        .map_err(|_| bistre_runtime::errors::err_provider("live_tls"))?;
    let async_req = AsyncWinHttpRequest::attach(session, conn, request, Bytes::new(), false)
        .map_err(|_| bistre_runtime::errors::err_provider("live_tls"))?;
    async_req
        .send_request()
        .await
        .map_err(|_| bistre_runtime::errors::err_provider("live_tls"))?;
    async_req
        .receive_response()
        .await
        .map_err(|_| bistre_runtime::errors::err_provider("live_tls"))?;
    let status = async_req
        .query_status_code()
        .map_err(|_| bistre_runtime::errors::err_provider("live_tls"))?;
    if status != 101 {
        return Err(bistre_runtime::errors::err_provider(format!(
            "ws_http_{status}"
        )));
    }
    let ws = AsyncWinHttpWs::complete_upgrade(async_req)
        .map_err(|_| bistre_runtime::errors::err_provider("ws_upgrade_failed"))?;
    Ok(WinHttpWsSession { ws })
}

#[cfg(windows)]
async fn run_winhttp_ws_reader(
    ctx: Arc<WsAsyncContext>,
    tx: mpsc::Sender<WsFrameEvent>,
    max_frame_bytes: usize,
) {
    drive_async_ws_reader(
        || ctx.is_closed(),
        || ctx.receive_chunk(),
        tx,
        max_frame_bytes,
    )
    .await;
}

async fn drive_async_ws_reader<FClosed, FRecv, Fut>(
    is_closed: FClosed,
    mut recv_chunk: FRecv,
    tx: mpsc::Sender<WsFrameEvent>,
    max_frame_bytes: usize,
) where
    FClosed: Fn() -> bool,
    FRecv: FnMut() -> Fut,
    Fut: Future<Output = Result<(Vec<u8>, i32), u32>>,
{
    let mut assembled = Vec::new();
    loop {
        if is_closed() || tx.is_closed() {
            return;
        }
        let (chunk, buf_type) = match recv_chunk().await {
            Ok(pair) => pair,
            Err(ERROR_WINHTTP_TIMEOUT) => {
                if is_closed() || tx.is_closed() {
                    return;
                }
                continue;
            }
            Err(_) => {
                if !is_closed()
                    && tx
                        .send(Err(bistre_runtime::errors::err_provider("ws_read")))
                        .await
                        .is_err()
                {
                    tracing::trace!("winhttp ws reader error send dropped");
                }
                return;
            }
        };
        match process_ws_chunk(&mut assembled, &chunk, buf_type, max_frame_bytes) {
            WsChunkAction::Continue => {}
            WsChunkAction::Close => {
                if tx.send(Ok(None)).await.is_err() {
                    tracing::trace!("winhttp ws reader close send dropped");
                }
                return;
            }
            WsChunkAction::FrameCapExceeded => {
                if tx
                    .send(Err(bistre_runtime::errors::err_provider("ws_frame_cap")))
                    .await
                    .is_err()
                {
                    tracing::trace!("winhttp ws reader cap send dropped");
                }
                return;
            }
            WsChunkAction::Frame { opcode, payload } => {
                if tx.send(Ok(Some((opcode, payload)))).await.is_err() {
                    return;
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use std::future::poll_fn;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::{Arc, Mutex};
    use std::time::Duration;

    use bistre_protocol::lock_or_recover;
    use tokio::sync::mpsc;

    use super::drive_async_ws_reader;
    use crate::http_clients::winhttp_ws_state::{
        ERROR_WINHTTP_OPERATION_CANCELLED, ERROR_WINHTTP_TIMEOUT, WINHTTP_WS_UTF8_MESSAGE,
        WsAsyncStateCore, WsReadEvent, WsWriteEvent,
    };

    /// Deterministic in-memory driver mirroring `WsAsyncContext` + `HANDLE_CLOSING` reclamation.
    struct TestAsyncWsContext {
        state: Mutex<WsAsyncStateCore>,
        recv_buf: Mutex<Vec<u8>>,
        close_calls: AtomicUsize,
        handle_closed_reclaims: AtomicUsize,
    }

    impl TestAsyncWsContext {
        fn new() -> Self {
            Self {
                state: Mutex::new(WsAsyncStateCore::new()),
                recv_buf: Mutex::new(Vec::new()),
                close_calls: AtomicUsize::new(0),
                handle_closed_reclaims: AtomicUsize::new(0),
            }
        }

        fn is_closed(&self) -> bool {
            lock_or_recover(&self.state, "test_ws_state").is_closed()
        }

        fn close_handle(&self) {
            if self.close_calls.fetch_add(1, Ordering::AcqRel) > 0 {
                return;
            }
            let (rw, ww) = lock_or_recover(&self.state, "test_ws_state").mark_closing();
            if let Some(w) = rw {
                w.wake();
            }
            if let Some(w) = ww {
                w.wake();
            }
        }

        fn deliver_handle_closing(&self) {
            let (rw, ww) = lock_or_recover(&self.state, "test_ws_state").mark_closed();
            if let Some(w) = rw {
                w.wake();
            }
            if let Some(w) = ww {
                w.wake();
            }
            self.handle_closed_reclaims.fetch_add(1, Ordering::AcqRel);
        }

        fn deliver_read_chunk(&self, data: &[u8], buffer_type: i32) {
            {
                let mut buf = lock_or_recover(&self.recv_buf, "test_ws_buf");
                buf.clear();
                buf.extend_from_slice(data);
            }
            let waker =
                lock_or_recover(&self.state, "test_ws_state").complete_read(WsReadEvent::Chunk {
                    bytes_read: data.len(),
                    buffer_type,
                });
            if let Some(w) = waker {
                w.wake();
            }
        }

        fn deliver_read_error(&self, code: u32) {
            let waker = lock_or_recover(&self.state, "test_ws_state")
                .complete_read(WsReadEvent::Error(code));
            if let Some(w) = waker {
                w.wake();
            }
        }

        fn deliver_write_complete(&self) {
            let waker = lock_or_recover(&self.state, "test_ws_state")
                .complete_write(WsWriteEvent::WriteComplete);
            if let Some(w) = waker {
                w.wake();
            }
        }

        async fn receive_chunk(&self) -> Result<(Vec<u8>, i32), u32> {
            lock_or_recover(&self.state, "test_ws_state").begin_read()?;
            let (n, buf_type) =
                poll_fn(|cx| lock_or_recover(&self.state, "test_ws_state").poll_read(cx.waker()))
                    .await?;
            let guard = lock_or_recover(&self.recv_buf, "test_ws_buf");
            let actual = n.min(guard.len());
            Ok((guard.get(..actual).unwrap_or(&[]).to_vec(), buf_type))
        }

        async fn send_utf8(&self, payload: Vec<u8>) -> Result<(), u32> {
            {
                let mut state = lock_or_recover(&self.state, "test_ws_state");
                let _slice = state.begin_send(payload)?;
            }
            match poll_fn(|cx| lock_or_recover(&self.state, "test_ws_state").poll_write(cx.waker()))
                .await?
            {
                WsWriteEvent::WriteComplete => Ok(()),
                WsWriteEvent::CloseComplete | WsWriteEvent::Error(_) => {
                    Err(ERROR_WINHTTP_OPERATION_CANCELLED)
                }
            }
        }

        async fn send_close(&self) -> Result<(), u32> {
            lock_or_recover(&self.state, "test_ws_state").begin_close()?;
            match poll_fn(|cx| lock_or_recover(&self.state, "test_ws_state").poll_write(cx.waker()))
                .await?
            {
                WsWriteEvent::CloseComplete => Ok(()),
                WsWriteEvent::WriteComplete | WsWriteEvent::Error(_) => {
                    Err(ERROR_WINHTTP_OPERATION_CANCELLED)
                }
            }
        }
    }

    struct TestSession {
        ctx: Arc<TestAsyncWsContext>,
    }

    impl Drop for TestSession {
        fn drop(&mut self) {
            self.ctx.close_handle();
        }
    }

    #[tokio::test]
    async fn dropping_sess_pend_read_exits() {
        let ctx = Arc::new(TestAsyncWsContext::new());
        let session = TestSession {
            ctx: Arc::clone(&ctx),
        };
        let (tx, mut rx) = mpsc::channel(4);
        let reader_ctx = Arc::clone(&ctx);
        let reader = bistre_runtime::task_spawn::spawn_erased(async move {
            drive_async_ws_reader(
                || reader_ctx.is_closed(),
                || reader_ctx.receive_chunk(),
                tx,
                8 * 1024 * 1024,
            )
            .await;
        });

        tokio::task::yield_now().await;
        assert!(lock_or_recover(&ctx.state, "test_ws_state").is_read_pending());
        assert_eq!(ctx.close_calls.load(Ordering::Acquire), 0);

        drop(session);
        assert_eq!(ctx.close_calls.load(Ordering::Acquire), 1);

        let joined = tokio::time::timeout(Duration::from_secs(1), reader).await;
        assert!(
            joined.is_ok(),
            "async reader must exit promptly on session drop"
        );
        assert!(
            rx.try_recv().is_err(),
            "teardown must not emit spurious ws_read error"
        );

        ctx.deliver_handle_closing();
        assert_eq!(ctx.handle_closed_reclaims.load(Ordering::Acquire), 1);
    }

    #[tokio::test]
    async fn parallel_read_write_done() {
        let ctx = Arc::new(TestAsyncWsContext::new());
        let session = TestSession {
            ctx: Arc::clone(&ctx),
        };
        let (tx, mut rx) = mpsc::channel(4);
        let reader_ctx = Arc::clone(&ctx);
        let reader = bistre_runtime::task_spawn::spawn_erased(async move {
            drive_async_ws_reader(
                || reader_ctx.is_closed(),
                || reader_ctx.receive_chunk(),
                tx,
                8 * 1024 * 1024,
            )
            .await;
        });

        tokio::task::yield_now().await;
        assert!(lock_or_recover(&ctx.state, "test_ws_state").is_read_pending());

        // Start a write concurrently while the reader is waiting on receive.
        let write_ctx = Arc::clone(&ctx);
        let (write_tx, write_rx) = tokio::sync::oneshot::channel();
        let write_task = bistre_runtime::task_spawn::spawn_erased(async move {
            let res = write_ctx.send_utf8(b"audio-chunk".to_vec()).await;
            assert!(write_tx.send(res).is_ok());
        });
        tokio::task::yield_now().await;
        assert!(lock_or_recover(&ctx.state, "test_ws_state").is_write_pending());

        // Deliver a receive timeout; reader must loop without failing or disturbing the write.
        ctx.deliver_read_error(ERROR_WINHTTP_TIMEOUT);
        tokio::task::yield_now().await;
        assert!(lock_or_recover(&ctx.state, "test_ws_state").is_write_pending());

        // Complete the write while receive is still active.
        ctx.deliver_write_complete();
        let write_res = tokio::time::timeout(Duration::from_secs(1), write_rx).await;
        assert!(matches!(write_res, Ok(Ok(Ok(())))));
        assert!(
            tokio::time::timeout(Duration::from_secs(1), write_task)
                .await
                .is_ok()
        );

        // Deliver an inbound UTF-8 frame.
        ctx.deliver_read_chunk(b"hello", WINHTTP_WS_UTF8_MESSAGE);
        let msg = tokio::time::timeout(Duration::from_secs(1), rx.recv()).await;
        assert!(matches!(msg, Ok(Some(Ok(Some((0x1, ref data))))) if data == b"hello"));

        drop(session);
        let joined = tokio::time::timeout(Duration::from_secs(1), reader).await;
        assert!(joined.is_ok());
    }

    #[tokio::test(start_paused = true)]
    async fn close_tmo_subsequent_drop_reject() {
        let ctx = Arc::new(TestAsyncWsContext::new());
        let session = TestSession {
            ctx: Arc::clone(&ctx),
        };

        let timed_out = tokio::time::timeout(Duration::from_secs(2), ctx.send_close()).await;
        assert!(timed_out.is_err());

        drop(session);
        ctx.deliver_handle_closing();

        assert_eq!(
            ctx.send_utf8(b"after-close".to_vec()).await,
            Err(ERROR_WINHTTP_OPERATION_CANCELLED)
        );
        assert_eq!(
            ctx.receive_chunk().await,
            Err(ERROR_WINHTTP_OPERATION_CANCELLED)
        );
        assert_eq!(
            ctx.send_close().await,
            Err(ERROR_WINHTTP_OPERATION_CANCELLED)
        );
    }
}
