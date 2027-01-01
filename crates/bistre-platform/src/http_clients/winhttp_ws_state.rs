//! Pure-Rust asynchronous `WinHTTP` WebSocket state machine and frame reassembly.
//!
//! Tracks independent read and write/close slots so concurrent `WinHttpWebSocketReceive`
//! and `WinHttpWebSocketSend`/`WinHttpWebSocketClose` operations wake separate Tokio
//! futures cleanly and retain owned outbound payload buffers until completion or
//! `WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING`.

use std::task::{Poll, Waker};

pub(super) const WS_RECV_CHUNK: usize = 16 * 1024;
pub(super) const ERROR_WINHTTP_TIMEOUT: u32 = 12_002;
pub(super) const ERROR_WINHTTP_OPERATION_CANCELLED: u32 = 12_017;
pub(super) const ERROR_WINHTTP_INCORRECT_HANDLE_STATE: u32 = 12_019;

pub(super) const WINHTTP_WEB_SOCKET_BINARY_MESSAGE_BUFFER_TYPE: i32 = 0;
pub(super) const WINHTTP_WEB_SOCKET_BINARY_FRAGMENT_BUFFER_TYPE: i32 = 1;
pub(super) const WINHTTP_WS_UTF8_MESSAGE: i32 = 2;
pub(super) const WINHTTP_WEB_SOCKET_UTF8_FRAGMENT_BUFFER_TYPE: i32 = 3;
pub(super) const WINHTTP_WEB_SOCKET_CLOSE_BUFFER_TYPE: i32 = 4;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum WsReadEvent {
    Chunk { bytes_read: usize, buffer_type: i32 },
    Error(u32),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum WsWriteEvent {
    WriteComplete,
    CloseComplete,
    Error(u32),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum WsOperation {
    Send,
    Receive,
    Close,
    Shutdown,
    Unknown,
}

#[derive(Debug, PartialEq, Eq)]
pub(super) enum WsChunkAction {
    Continue,
    Frame { opcode: u8, payload: Vec<u8> },
    Close,
    FrameCapExceeded,
}

struct WsSlot<E> {
    pending: bool,
    event: Option<E>,
    waker: Option<Waker>,
}

impl<E> WsSlot<E> {
    const fn new() -> Self {
        Self {
            pending: false,
            event: None,
            waker: None,
        }
    }
}

/// Independent read and write/close state machine for an async `WinHTTP` WebSocket handle.
pub(super) struct WsAsyncStateCore {
    read: WsSlot<WsReadEvent>,
    write: WsSlot<WsWriteEvent>,
    active_send_buf: Option<Box<[u8]>>,
    closing: bool,
    closed: bool,
}

impl WsAsyncStateCore {
    pub(super) const fn new() -> Self {
        Self {
            read: WsSlot::new(),
            write: WsSlot::new(),
            active_send_buf: None,
            closing: false,
            closed: false,
        }
    }

    pub(super) const fn is_closed(&self) -> bool {
        self.closing || self.closed
    }

    #[cfg(test)]
    pub(super) const fn has_active_send_buf(&self) -> bool {
        self.active_send_buf.is_some()
    }

    #[cfg(test)]
    pub(super) const fn is_read_pending(&self) -> bool {
        self.read.pending
    }

    #[cfg(test)]
    pub(super) const fn is_write_pending(&self) -> bool {
        self.write.pending
    }

    pub(super) fn begin_read(&mut self) -> Result<(), u32> {
        if self.is_closed() {
            return Err(ERROR_WINHTTP_OPERATION_CANCELLED);
        }
        if self.read.pending {
            return Err(ERROR_WINHTTP_INCORRECT_HANDLE_STATE);
        }
        self.read.event = None;
        self.read.pending = true;
        Ok(())
    }

    pub(super) fn abort_read(&mut self) {
        self.read.pending = false;
        self.read.event = None;
    }

    pub(super) fn complete_read(&mut self, ev: WsReadEvent) -> Option<Waker> {
        self.read.pending = false;
        self.read.event = Some(ev);
        self.read.waker.take()
    }

    pub(super) fn poll_read(&mut self, waker: &Waker) -> Poll<Result<(usize, i32), u32>> {
        if let Some(ev) = self.read.event.take() {
            return Poll::Ready(match ev {
                WsReadEvent::Chunk {
                    bytes_read,
                    buffer_type,
                } => Ok((bytes_read, buffer_type)),
                WsReadEvent::Error(code) => Err(code),
            });
        }
        if self.is_closed() {
            return Poll::Ready(Err(ERROR_WINHTTP_OPERATION_CANCELLED));
        }
        self.read.waker = Some(waker.clone());
        Poll::Pending
    }

    pub(super) fn begin_send(&mut self, payload: Vec<u8>) -> Result<&[u8], u32> {
        if self.is_closed() {
            return Err(ERROR_WINHTTP_OPERATION_CANCELLED);
        }
        if self.write.pending {
            return Err(ERROR_WINHTTP_INCORRECT_HANDLE_STATE);
        }
        self.write.event = None;
        self.write.pending = true;
        let buf = self.active_send_buf.insert(payload.into_boxed_slice());
        Ok(buf)
    }

    pub(super) fn begin_close(&mut self) -> Result<(), u32> {
        if self.is_closed() {
            return Err(ERROR_WINHTTP_OPERATION_CANCELLED);
        }
        if self.write.pending {
            return Err(ERROR_WINHTTP_INCORRECT_HANDLE_STATE);
        }
        self.write.event = None;
        self.write.pending = true;
        Ok(())
    }

    pub(super) fn abort_write(&mut self) {
        self.write.pending = false;
        self.write.event = None;
        self.active_send_buf = None;
    }

    pub(super) fn complete_write(&mut self, ev: WsWriteEvent) -> Option<Waker> {
        self.write.pending = false;
        self.active_send_buf = None;
        self.write.event = Some(ev);
        self.write.waker.take()
    }

    pub(super) fn complete_error(
        &mut self,
        op: WsOperation,
        code: u32,
    ) -> (Option<Waker>, Option<Waker>) {
        match op {
            WsOperation::Receive => (self.complete_read(WsReadEvent::Error(code)), None),
            WsOperation::Send | WsOperation::Close | WsOperation::Shutdown => {
                (None, self.complete_write(WsWriteEvent::Error(code)))
            }
            WsOperation::Unknown => {
                let rw = self
                    .read
                    .pending
                    .then(|| self.complete_read(WsReadEvent::Error(code)))
                    .flatten();
                let ww = self
                    .write
                    .pending
                    .then(|| self.complete_write(WsWriteEvent::Error(code)))
                    .flatten();
                (rw, ww)
            }
        }
    }

    pub(super) fn poll_write(&mut self, waker: &Waker) -> Poll<Result<WsWriteEvent, u32>> {
        if let Some(ev) = self.write.event.take() {
            return Poll::Ready(match ev {
                WsWriteEvent::Error(code) => Err(code),
                other => Ok(other),
            });
        }
        if self.is_closed() {
            return Poll::Ready(Err(ERROR_WINHTTP_OPERATION_CANCELLED));
        }
        self.write.waker = Some(waker.clone());
        Poll::Pending
    }

    /// Marks the handle closing when `WinHttpCloseHandle` is initiated.
    ///
    /// Retains `active_send_buf` until write completion or `mark_closed` (`HANDLE_CLOSING`)
    /// so `WinHTTP` never reads freed memory while cancelling an in-flight write.
    pub(super) fn mark_closing(&mut self) -> (Option<Waker>, Option<Waker>) {
        self.closing = true;
        (self.read.waker.take(), self.write.waker.take())
    }

    /// Finalizes handle state on `WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING`.
    pub(super) fn mark_closed(&mut self) -> (Option<Waker>, Option<Waker>) {
        self.closing = true;
        self.closed = true;
        self.read.pending = false;
        self.write.pending = false;
        self.active_send_buf = None;
        (self.read.waker.take(), self.write.waker.take())
    }
}

/// Applies one completed `WinHTTP` WebSocket chunk to the reassembly buffer.
pub(super) fn process_ws_chunk(
    assembled: &mut Vec<u8>,
    chunk: &[u8],
    buf_type: i32,
    max_frame_bytes: usize,
) -> WsChunkAction {
    if buf_type == WINHTTP_WEB_SOCKET_CLOSE_BUFFER_TYPE {
        return WsChunkAction::Close;
    }
    if assembled.len().saturating_add(chunk.len()) > max_frame_bytes {
        return WsChunkAction::FrameCapExceeded;
    }
    assembled.extend_from_slice(chunk);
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
        let payload = std::mem::take(assembled);
        return WsChunkAction::Frame { opcode, payload };
    }
    if !is_fragment {
        assembled.clear();
    }
    WsChunkAction::Continue
}

#[cfg(test)]
mod tests {
    use std::future::poll_fn;
    use std::sync::{Arc, Mutex};
    use std::time::Duration;

    use bistre_protocol::lock_or_recover;

    use super::{
        ERROR_WINHTTP_INCORRECT_HANDLE_STATE, ERROR_WINHTTP_OPERATION_CANCELLED,
        WINHTTP_WEB_SOCKET_BINARY_FRAGMENT_BUFFER_TYPE,
        WINHTTP_WEB_SOCKET_BINARY_MESSAGE_BUFFER_TYPE, WINHTTP_WEB_SOCKET_CLOSE_BUFFER_TYPE,
        WINHTTP_WS_UTF8_MESSAGE, WS_RECV_CHUNK, WsAsyncStateCore, WsChunkAction, WsOperation,
        WsReadEvent, WsWriteEvent, process_ws_chunk,
    };

    #[tokio::test]
    async fn concurrent_read_and_write_wake_independent_futures() {
        let core = Arc::new(Mutex::new(WsAsyncStateCore::new()));
        {
            let mut state = lock_or_recover(&core, "ws_test");
            assert!(state.begin_read().is_ok());
            assert_eq!(
                state.begin_send(b"outbound".to_vec()),
                Ok(b"outbound".as_slice())
            );
            assert!(state.has_active_send_buf());
        }

        let read_core = Arc::clone(&core);
        let (read_tx, read_rx) = tokio::sync::oneshot::channel();
        let read_task = bistre_runtime::task_spawn::spawn_erased(async move {
            let res =
                poll_fn(|cx| lock_or_recover(&read_core, "ws_test").poll_read(cx.waker())).await;
            assert!(read_tx.send(res).is_ok());
        });

        let write_core = Arc::clone(&core);
        let (write_tx, write_rx) = tokio::sync::oneshot::channel();
        let write_task = bistre_runtime::task_spawn::spawn_erased(async move {
            let res =
                poll_fn(|cx| lock_or_recover(&write_core, "ws_test").poll_write(cx.waker())).await;
            assert!(write_tx.send(res).is_ok());
        });

        tokio::task::yield_now().await;

        // Complete write first; read future must stay pending.
        let write_waker =
            lock_or_recover(&core, "ws_test").complete_write(WsWriteEvent::WriteComplete);
        if let Some(w) = write_waker {
            w.wake();
        }
        let write_res = tokio::time::timeout(Duration::from_secs(1), write_rx).await;
        assert!(matches!(write_res, Ok(Ok(Ok(WsWriteEvent::WriteComplete)))));
        assert!(
            tokio::time::timeout(Duration::from_secs(1), write_task)
                .await
                .is_ok()
        );
        assert!(!lock_or_recover(&core, "ws_test").has_active_send_buf());
        assert!(!read_task.is_finished());

        // Complete read independently.
        let read_waker = lock_or_recover(&core, "ws_test").complete_read(WsReadEvent::Chunk {
            bytes_read: 5,
            buffer_type: WINHTTP_WS_UTF8_MESSAGE,
        });
        if let Some(w) = read_waker {
            w.wake();
        }
        let read_res = tokio::time::timeout(Duration::from_secs(1), read_rx).await;
        assert!(matches!(read_res, Ok(Ok(Ok((5, WINHTTP_WS_UTF8_MESSAGE))))));
        assert!(
            tokio::time::timeout(Duration::from_secs(1), read_task)
                .await
                .is_ok()
        );
    }

    #[tokio::test]
    async fn drop_during_pending_read_and_send_retains_buffers_until_handle_closing() {
        let core = Arc::new(Mutex::new(WsAsyncStateCore::new()));
        {
            let mut state = lock_or_recover(&core, "ws_test");
            assert!(state.begin_read().is_ok());
            assert!(state.begin_send(b"in-flight".to_vec()).is_ok());
        }

        // Simulate caller dropping the session and initiating WinHttpCloseHandle.
        let (rw, ww) = lock_or_recover(&core, "ws_test").mark_closing();
        if let Some(w) = rw {
            w.wake();
        }
        if let Some(w) = ww {
            w.wake();
        }
        {
            let state = lock_or_recover(&core, "ws_test");
            assert!(state.is_closed());
            // Active send buffer must stay alive until HANDLE_CLOSING or write completion.
            assert!(state.has_active_send_buf());
        }

        // Final HANDLE_CLOSING releases owned send buffer and clears pending flags.
        let (read_waker, write_waker) = lock_or_recover(&core, "ws_test").mark_closed();
        assert!(read_waker.is_none());
        assert!(write_waker.is_none());
        let state = lock_or_recover(&core, "ws_test");
        assert!(!state.has_active_send_buf());
        assert!(!state.is_read_pending());
        assert!(!state.is_write_pending());
    }

    #[tokio::test(start_paused = true)]
    async fn close_timeout_blocks_overlapping_write_until_handle_closing() {
        let core = Arc::new(Mutex::new(WsAsyncStateCore::new()));
        assert!(lock_or_recover(&core, "ws_test").begin_close().is_ok());

        let write_core = Arc::clone(&core);
        let close_fut =
            poll_fn(|cx| lock_or_recover(&write_core, "ws_test").poll_write(cx.waker()));
        let timed_out = tokio::time::timeout(Duration::from_secs(2), close_fut).await;
        assert!(timed_out.is_err(), "close future should time out");

        // Write slot remains occupied while close is still in flight in WinHTTP.
        assert_eq!(
            lock_or_recover(&core, "ws_test").begin_send(b"late".to_vec()),
            Err(ERROR_WINHTTP_INCORRECT_HANDLE_STATE)
        );
        assert!(lock_or_recover(&core, "ws_test").is_write_pending());

        // Closing the handle transitions to closed and rejects further operations.
        let (rw, ww) = lock_or_recover(&core, "ws_test").mark_closed();
        assert!(rw.is_none());
        assert!(ww.is_some());
        assert_eq!(
            lock_or_recover(&core, "ws_test").begin_send(b"after-close".to_vec()),
            Err(ERROR_WINHTTP_OPERATION_CANCELLED)
        );
    }

    #[test]
    fn closed_handle_rejects_read_send_and_close_and_routes_operation_errors() {
        let mut state = WsAsyncStateCore::new();
        assert!(state.begin_read().is_ok());
        assert!(state.begin_send(b"payload".to_vec()).is_ok());

        // Receive error only fails read slot; write slot stays pending with buffer intact.
        let (rw, ww) = state.complete_error(WsOperation::Receive, 12_030);
        assert!(rw.is_none());
        assert!(ww.is_none());
        assert!(!state.is_read_pending());
        assert!(state.is_write_pending());
        assert!(state.has_active_send_buf());

        // Send error fails write slot and drops send buffer.
        let (rw, ww) = state.complete_error(WsOperation::Send, 12_031);
        assert!(rw.is_none());
        assert!(ww.is_none());
        assert!(!state.is_write_pending());
        assert!(!state.has_active_send_buf());

        let (rw, ww) = state.mark_closed();
        assert!(rw.is_none());
        assert!(ww.is_none());
        assert_eq!(state.begin_read(), Err(ERROR_WINHTTP_OPERATION_CANCELLED));
        assert_eq!(
            state.begin_send(b"x".to_vec()),
            Err(ERROR_WINHTTP_OPERATION_CANCELLED)
        );
        assert_eq!(state.begin_close(), Err(ERROR_WINHTTP_OPERATION_CANCELLED));
    }

    #[test]
    fn process_ws_chunk_reassembles_fragments_and_enforces_frame_cap() {
        let mut assembled = Vec::new();
        assert_eq!(
            process_ws_chunk(
                &mut assembled,
                b"ab",
                WINHTTP_WEB_SOCKET_BINARY_FRAGMENT_BUFFER_TYPE,
                5
            ),
            WsChunkAction::Continue
        );
        assert_eq!(
            process_ws_chunk(
                &mut assembled,
                b"cde",
                WINHTTP_WEB_SOCKET_BINARY_MESSAGE_BUFFER_TYPE,
                5
            ),
            WsChunkAction::Frame {
                opcode: 0x2,
                payload: b"abcde".to_vec()
            }
        );
        assert_eq!(assembled, Vec::<u8>::new());
        assert_eq!(
            process_ws_chunk(&mut assembled, b"123456", WINHTTP_WS_UTF8_MESSAGE, 5),
            WsChunkAction::FrameCapExceeded
        );
        assert_eq!(
            process_ws_chunk(&mut assembled, b"", WINHTTP_WEB_SOCKET_CLOSE_BUFFER_TYPE, 5),
            WsChunkAction::Close
        );
        assert_eq!(WS_RECV_CHUNK, 16 * 1024);
    }

    #[tokio::test]
    async fn abort_and_close_complete_and_unknown_error_routing() {
        let mut state = WsAsyncStateCore::new();
        assert!(state.begin_read().is_ok());
        state.abort_read();
        assert!(!state.is_read_pending());

        assert!(state.begin_send(b"rollback".to_vec()).is_ok());
        assert!(state.has_active_send_buf());
        state.abort_write();
        assert!(!state.is_write_pending());
        assert!(!state.has_active_send_buf());

        assert!(state.begin_close().is_ok());
        let waker = state.complete_write(WsWriteEvent::CloseComplete);
        assert!(waker.is_none());
        let close_core = Arc::new(Mutex::new(state));
        let close_res =
            poll_fn(|cx| lock_or_recover(&close_core, "ws_test").poll_write(cx.waker())).await;
        assert_eq!(close_res, Ok(WsWriteEvent::CloseComplete));

        {
            let mut s = lock_or_recover(&close_core, "ws_test");
            assert!(s.begin_close().is_ok());
            assert!(matches!(
                s.complete_error(WsOperation::Close, 12_032),
                (None, None)
            ));
            assert!(!s.is_write_pending());

            assert!(s.begin_close().is_ok());
            assert!(matches!(
                s.complete_error(WsOperation::Shutdown, 12_033),
                (None, None)
            ));
            assert!(!s.is_write_pending());

            assert!(s.begin_read().is_ok());
            assert!(s.begin_send(b"both".to_vec()).is_ok());
            assert!(matches!(
                s.complete_error(WsOperation::Unknown, 12_034),
                (None, None)
            ));
            assert!(!s.is_read_pending());
            assert!(!s.is_write_pending());
            assert!(!s.has_active_send_buf());
        }
    }
}
