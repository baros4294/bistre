//! Asynchronous `WinHTTP` WebSocket FFI shim with `HANDLE_CLOSING` context reclamation,
//! serialized handle access (`io_lock`), and independent read/write state slots.

use std::ffi::c_void;
use std::future::poll_fn;
use std::ptr;
use std::sync::{Arc, Mutex};

use bistre_protocol::lock_or_recover;
use windows_sys::Win32::Networking::WinHttp::{
    WINHTTP_ASYNC_RESULT, WINHTTP_CALLBACK_FLAG_ALL_NOTIFICATIONS,
    WINHTTP_CALLBACK_STATUS_CLOSE_COMPLETE, WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING,
    WINHTTP_CALLBACK_STATUS_READ_COMPLETE, WINHTTP_CALLBACK_STATUS_REQUEST_ERROR,
    WINHTTP_CALLBACK_STATUS_WRITE_COMPLETE, WINHTTP_OPTION_CONTEXT_VALUE, WINHTTP_STATUS_CALLBACK,
    WINHTTP_WEB_SOCKET_ASYNC_RESULT, WINHTTP_WEB_SOCKET_CLOSE_OPERATION,
    WINHTTP_WEB_SOCKET_RECEIVE_OPERATION, WINHTTP_WEB_SOCKET_SEND_OPERATION,
    WINHTTP_WEB_SOCKET_SHUTDOWN_OPERATION, WINHTTP_WEB_SOCKET_STATUS,
    WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE, WinHttpCloseHandle, WinHttpSetOption,
    WinHttpSetStatusCallback, WinHttpWebSocketClose, WinHttpWebSocketCompleteUpgrade,
    WinHttpWebSocketReceive, WinHttpWebSocketSend,
};

use super::client::HttpError;
use super::winhttp_async::AsyncWinHttpRequest;
use super::winhttp_ffi::{WinHttpHandle, winhttp_last_error};
use super::winhttp_ws_state::{
    ERROR_WINHTTP_OPERATION_CANCELLED, WS_RECV_CHUNK, WsAsyncStateCore, WsOperation, WsReadEvent,
    WsWriteEvent,
};

const WINHTTP_WS_NORMAL_CLOSE: u16 = 1000;

fn is_invalid_status_callback(cb: WINHTTP_STATUS_CALLBACK) -> bool {
    cb.is_some_and(|f| (f as *const ()).addr() == usize::MAX)
}

struct WsHandleSlot(*mut c_void);

#[expect(
    unsafe_code,
    reason = "WsHandleSlot protects a WinHTTP WebSocket handle accessed strictly under io_lock."
)]
// SAFETY: `handle` is only accessed while holding `WsAsyncContext::io_lock` and closed at most once.
unsafe impl Send for WsHandleSlot {}

/// Shared async context for a `WinHTTP` WebSocket handle reclaimed strictly on `HANDLE_CLOSING`.
///
/// Lock order is strictly `io_lock` -> `state` (with `state` released before every `WinHTTP` FFI call).
/// `ws_status_callback` only acquires `state` and never `io_lock`, preventing synchronous reentrancy deadlocks.
pub(super) struct WsAsyncContext {
    io_lock: Mutex<WsHandleSlot>,
    recv_buf: Mutex<Vec<u8>>,
    state: Mutex<WsAsyncStateCore>,
}

impl WsAsyncContext {
    fn new(raw: *mut c_void) -> Self {
        Self {
            io_lock: Mutex::new(WsHandleSlot(raw)),
            recv_buf: Mutex::new(vec![0_u8; WS_RECV_CHUNK]),
            state: Mutex::new(WsAsyncStateCore::new()),
        }
    }

    pub(super) fn is_closed(&self) -> bool {
        lock_or_recover(&self.state, "winhttp_ws_state").is_closed()
    }

    #[expect(
        unsafe_code,
        reason = "WinHttpCloseHandle cancels pending async WebSocket I/O under io_lock and triggers HANDLE_CLOSING."
    )]
    pub(super) fn close_handle(&self) {
        let (rw, ww) = {
            let mut io = lock_or_recover(&self.io_lock, "winhttp_ws_io");
            let raw = std::mem::replace(&mut io.0, ptr::null_mut());
            if raw.is_null() {
                return;
            }
            let wakers = lock_or_recover(&self.state, "winhttp_ws_state").mark_closing();
            // SAFETY: `raw` is a valid WebSocket handle serialized by `io_lock` and closed at most once.
            unsafe {
                WinHttpCloseHandle(raw);
            }
            wakers
        };
        if let Some(w) = rw {
            w.wake();
        }
        if let Some(w) = ww {
            w.wake();
        }
    }

    #[expect(
        unsafe_code,
        reason = "Calls asynchronous WinHttpWebSocketReceive under io_lock into recv_buf owned by WsAsyncContext."
    )]
    pub(super) async fn receive_chunk(&self) -> Result<(Vec<u8>, i32), u32> {
        {
            let io = lock_or_recover(&self.io_lock, "winhttp_ws_io");
            if io.0.is_null() {
                return Err(ERROR_WINHTTP_OPERATION_CANCELLED);
            }
            lock_or_recover(&self.state, "winhttp_ws_state").begin_read()?;
            let (buf_ptr, cap) = {
                let mut guard = lock_or_recover(&self.recv_buf, "winhttp_ws_recv_buf");
                (
                    guard.as_mut_ptr().cast::<c_void>(),
                    u32::try_from(guard.len()).unwrap_or(16_384),
                )
            };
            // SAFETY: `io.0` is open and serialized by `io_lock`; `recv_buf` stays alive in `Arc<WsAsyncContext>`
            // until `HANDLE_CLOSING`, and async mode requires null `pdwBytesRead` and `peBufferType`.
            let rc = unsafe {
                WinHttpWebSocketReceive(io.0, buf_ptr, cap, ptr::null_mut(), ptr::null_mut())
            };
            if rc != 0 {
                lock_or_recover(&self.state, "winhttp_ws_state").abort_read();
                return Err(rc);
            }
        }
        let (bytes_read, buf_type) =
            poll_fn(|cx| lock_or_recover(&self.state, "winhttp_ws_state").poll_read(cx.waker()))
                .await?;
        let guard = lock_or_recover(&self.recv_buf, "winhttp_ws_recv_buf");
        let actual = bytes_read.min(guard.len());
        Ok((guard.get(..actual).unwrap_or(&[]).to_vec(), buf_type))
    }

    #[expect(
        unsafe_code,
        reason = "Calls asynchronous WinHttpWebSocketSend under io_lock with payload owned by WsAsyncContext."
    )]
    pub(super) async fn send_utf8(&self, payload: Vec<u8>) -> Result<(), u32> {
        let len = u32::try_from(payload.len()).map_err(|_| u32::MAX)?;
        {
            let io = lock_or_recover(&self.io_lock, "winhttp_ws_io");
            if io.0.is_null() {
                return Err(ERROR_WINHTTP_OPERATION_CANCELLED);
            }
            let ptr = {
                let mut state = lock_or_recover(&self.state, "winhttp_ws_state");
                let slice = state.begin_send(payload)?;
                if slice.is_empty() {
                    ptr::null()
                } else {
                    slice.as_ptr().cast::<c_void>()
                }
            };
            // SAFETY: `io.0` is open and serialized by `io_lock`; `ptr` points into `active_send_buf`
            // kept alive inside `Arc<WsAsyncContext>` until `WRITE_COMPLETE`, error, or `HANDLE_CLOSING`.
            let rc = unsafe {
                WinHttpWebSocketSend(io.0, WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE, ptr, len)
            };
            if rc != 0 {
                lock_or_recover(&self.state, "winhttp_ws_state").abort_write();
                return Err(rc);
            }
        }
        match poll_fn(|cx| lock_or_recover(&self.state, "winhttp_ws_state").poll_write(cx.waker()))
            .await?
        {
            WsWriteEvent::WriteComplete => Ok(()),
            WsWriteEvent::CloseComplete | WsWriteEvent::Error(_) => {
                Err(ERROR_WINHTTP_OPERATION_CANCELLED)
            }
        }
    }

    #[expect(
        unsafe_code,
        reason = "Calls asynchronous WinHttpWebSocketClose under io_lock on the active WebSocket handle."
    )]
    pub(super) async fn send_close(&self) -> Result<(), u32> {
        {
            let io = lock_or_recover(&self.io_lock, "winhttp_ws_io");
            if io.0.is_null() {
                return Err(ERROR_WINHTTP_OPERATION_CANCELLED);
            }
            lock_or_recover(&self.state, "winhttp_ws_state").begin_close()?;
            // SAFETY: `io.0` is open and serialized by `io_lock`; close reason is empty (null/0).
            let rc =
                unsafe { WinHttpWebSocketClose(io.0, WINHTTP_WS_NORMAL_CLOSE, ptr::null(), 0) };
            if rc != 0 {
                lock_or_recover(&self.state, "winhttp_ws_state").abort_write();
                return Err(rc);
            }
        }
        match poll_fn(|cx| lock_or_recover(&self.state, "winhttp_ws_state").poll_write(cx.waker()))
            .await?
        {
            WsWriteEvent::CloseComplete => Ok(()),
            WsWriteEvent::WriteComplete | WsWriteEvent::Error(_) => {
                Err(ERROR_WINHTTP_OPERATION_CANCELLED)
            }
        }
    }
}

#[expect(
    unsafe_code,
    reason = "Reads typed WinHTTP WebSocket status info pointers supplied by the OS callback."
)]
fn decode_ws_error(info: *mut c_void, info_len: u32) -> (WsOperation, u32) {
    let info_bytes = usize::try_from(info_len).unwrap_or(0);
    if !info.is_null() && info_bytes >= size_of::<WINHTTP_WEB_SOCKET_ASYNC_RESULT>() {
        // SAFETY: WinHTTP passes a valid `WINHTTP_WEB_SOCKET_ASYNC_RESULT` for WebSocket errors.
        let res = unsafe { *info.cast::<WINHTTP_WEB_SOCKET_ASYNC_RESULT>() };
        let op = match res.Operation {
            WINHTTP_WEB_SOCKET_SEND_OPERATION => WsOperation::Send,
            WINHTTP_WEB_SOCKET_RECEIVE_OPERATION => WsOperation::Receive,
            WINHTTP_WEB_SOCKET_CLOSE_OPERATION => WsOperation::Close,
            WINHTTP_WEB_SOCKET_SHUTDOWN_OPERATION => WsOperation::Shutdown,
            _ => WsOperation::Unknown,
        };
        return (op, res.AsyncResult.dwError);
    }
    if !info.is_null() && info_bytes >= size_of::<WINHTTP_ASYNC_RESULT>() {
        // SAFETY: WinHTTP passes a valid `WINHTTP_ASYNC_RESULT`.
        let code = unsafe { (*info.cast::<WINHTTP_ASYNC_RESULT>()).dwError };
        return (WsOperation::Unknown, code);
    }
    (WsOperation::Unknown, ERROR_WINHTTP_OPERATION_CANCELLED)
}

#[expect(
    unsafe_code,
    reason = "Reads WINHTTP_WEB_SOCKET_STATUS payload supplied by the WinHTTP read completion callback."
)]
fn decode_ws_read_event(info: *mut c_void, info_len: u32) -> WsReadEvent {
    let info_bytes = usize::try_from(info_len).unwrap_or(0);
    if !info.is_null() && info_bytes >= size_of::<WINHTTP_WEB_SOCKET_STATUS>() {
        // SAFETY: WinHTTP passes a valid `WINHTTP_WEB_SOCKET_STATUS` on read completion.
        let status = unsafe { *info.cast::<WINHTTP_WEB_SOCKET_STATUS>() };
        WsReadEvent::Chunk {
            bytes_read: usize::try_from(status.dwBytesTransferred).unwrap_or(0),
            buffer_type: status.eBufferType,
        }
    } else {
        WsReadEvent::Error(ERROR_WINHTTP_OPERATION_CANCELLED)
    }
}

fn dispatch_ws_status(ctx: &WsAsyncContext, status: u32, info: *mut c_void, info_len: u32) {
    match status {
        WINHTTP_CALLBACK_STATUS_READ_COMPLETE => {
            let ev = decode_ws_read_event(info, info_len);
            let waker = lock_or_recover(&ctx.state, "winhttp_ws_state").complete_read(ev);
            if let Some(w) = waker {
                w.wake();
            }
        }
        WINHTTP_CALLBACK_STATUS_WRITE_COMPLETE => {
            let waker = lock_or_recover(&ctx.state, "winhttp_ws_state")
                .complete_write(WsWriteEvent::WriteComplete);
            if let Some(w) = waker {
                w.wake();
            }
        }
        WINHTTP_CALLBACK_STATUS_CLOSE_COMPLETE => {
            let waker = lock_or_recover(&ctx.state, "winhttp_ws_state")
                .complete_write(WsWriteEvent::CloseComplete);
            if let Some(w) = waker {
                w.wake();
            }
        }
        WINHTTP_CALLBACK_STATUS_REQUEST_ERROR => {
            let (op, code) = decode_ws_error(info, info_len);
            let (rw, ww) = lock_or_recover(&ctx.state, "winhttp_ws_state").complete_error(op, code);
            if let Some(w) = rw {
                w.wake();
            }
            if let Some(w) = ww {
                w.wake();
            }
        }
        _ => {}
    }
}

#[expect(
    unsafe_code,
    reason = "WinHTTP async WebSocket callback delivers completion events and reclaims Arc on HANDLE_CLOSING."
)]
unsafe extern "system" fn ws_status_callback(
    _handle: *mut c_void,
    dw_context: usize,
    dw_internet_status: u32,
    lpv_status_information: *mut c_void,
    dw_status_information_length: u32,
) {
    let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if dw_context == 0 {
            return;
        }
        // SAFETY: `dw_context` holds an `Arc::into_raw` reference valid until `HANDLE_CLOSING`.
        let ctx = unsafe { &*(dw_context as *const WsAsyncContext) };
        if dw_internet_status == WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING {
            let (rw, ww) = lock_or_recover(&ctx.state, "winhttp_ws_state").mark_closed();
            if let Some(w) = rw {
                w.wake();
            }
            if let Some(w) = ww {
                w.wake();
            }
            // SAFETY: `HANDLE_CLOSING` fires exactly once as the final callback for this handle.
            drop(unsafe { Arc::from_raw(dw_context as *const WsAsyncContext) });
            return;
        }
        dispatch_ws_status(
            ctx,
            dw_internet_status,
            lpv_status_information,
            dw_status_information_length,
        );
    }));
    if outcome.is_err() {
        tracing::error!("panic in WinHTTP async WebSocket callback");
    }
}

/// Active async `WinHTTP` WebSocket handle whose `Drop` closes the WebSocket handle first and
/// drops parent connection and session handles on the caller thread outside any callback.
pub(super) struct AsyncWinHttpWs {
    ctx: Arc<WsAsyncContext>,
    _conn: Arc<WinHttpHandle>,
    _session: Arc<WinHttpHandle>,
}

impl Drop for AsyncWinHttpWs {
    fn drop(&mut self) {
        self.ctx.close_handle();
    }
}

impl AsyncWinHttpWs {
    #[expect(
        unsafe_code,
        reason = "Upgrades HTTP 101 request handle to an async WebSocket handle bound to Arc<WsAsyncContext>."
    )]
    pub(super) fn complete_upgrade(mut req: AsyncWinHttpRequest) -> Result<Self, HttpError> {
        let req_handle = req.active_handle()?;
        // SAFETY: `req_handle` completed an HTTP 101 WebSocket upgrade response and stays open here.
        let ws_raw = unsafe { WinHttpWebSocketCompleteUpgrade(req_handle, 0) };
        if ws_raw.is_null() {
            return Err(winhttp_last_error("winhttp_ws_upgrade_failed"));
        }
        // SAFETY: Install WebSocket callback before binding `WsAsyncContext` so inherited HTTP callbacks
        // never observe a `WsAsyncContext` pointer.
        let prev = unsafe {
            WinHttpSetStatusCallback(
                ws_raw,
                Some(ws_status_callback),
                WINHTTP_CALLBACK_FLAG_ALL_NOTIFICATIONS,
                0,
            )
        };
        if is_invalid_status_callback(prev) {
            // SAFETY: Context is still 0; closing triggers no Arc reclamation.
            unsafe {
                WinHttpCloseHandle(ws_raw);
            }
            return Err(winhttp_last_error("winhttp_ws_set_callback_failed"));
        }
        let ws_ctx = Arc::new(WsAsyncContext::new(ws_raw));
        let ctx_ptr = Arc::into_raw(Arc::clone(&ws_ctx)) as usize;
        // SAFETY: `ws_raw` is valid and `ws_status_callback` reclaims `ctx_ptr` on `HANDLE_CLOSING`.
        let opt_ok = unsafe {
            WinHttpSetOption(
                ws_raw,
                WINHTTP_OPTION_CONTEXT_VALUE,
                (&raw const ctx_ptr).cast(),
                u32::try_from(size_of::<usize>()).unwrap_or(8),
            )
        };
        if opt_ok == 0 {
            // SAFETY: Context option failed so `HANDLE_CLOSING` sees context 0; reclaim Arc and close.
            unsafe {
                drop(Arc::from_raw(ctx_ptr as *const WsAsyncContext));
                WinHttpCloseHandle(ws_raw);
            }
            return Err(winhttp_last_error("winhttp_ws_set_context_failed"));
        }
        // Close the upgraded HTTP request handle before transferring parent handles to `AsyncWinHttpWs`.
        let Some((conn, session)) = req.close_take_parents() else {
            ws_ctx.close_handle();
            return Err(HttpError::msg("winhttp_ws_missing_parent_handles"));
        };
        Ok(Self {
            ctx: ws_ctx,
            _conn: conn,
            _session: session,
        })
    }

    pub(super) fn context(&self) -> Arc<WsAsyncContext> {
        Arc::clone(&self.ctx)
    }

    pub(super) async fn send_utf8(&self, payload: Vec<u8>) -> Result<(), u32> {
        self.ctx.send_utf8(payload).await
    }

    pub(super) async fn send_close(&self) -> Result<(), u32> {
        self.ctx.send_close().await
    }
}
