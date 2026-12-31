//! Asynchronous `WinHTTP` request state machine with immediate drop cancellation,
//! SSRF connected-peer validation, and incremental `WinHttpQueryDataAvailable` reads.

use std::ffi::c_void;
use std::future::poll_fn;
use std::ptr;
use std::sync::{Arc, Mutex};
use std::task::Poll;

use bistre_protocol::lock_or_recover;
use bytes::Bytes;
use windows_sys::Win32::Networking::WinHttp::{
    WINHTTP_ASYNC_RESULT, WINHTTP_CALLBACK_FLAG_ALL_NOTIFICATIONS,
    WINHTTP_CALLBACK_STATUS_CLOSE_COMPLETE, WINHTTP_CALLBACK_STATUS_CONNECTED_TO_SERVER,
    WINHTTP_CALLBACK_STATUS_DATA_AVAILABLE, WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING,
    WINHTTP_CALLBACK_STATUS_HEADERS_AVAILABLE, WINHTTP_CALLBACK_STATUS_READ_COMPLETE,
    WINHTTP_CALLBACK_STATUS_REQUEST_ERROR, WINHTTP_CALLBACK_STATUS_SENDREQUEST_COMPLETE,
    WINHTTP_CALLBACK_STATUS_WRITE_COMPLETE, WINHTTP_OPTION_CONTEXT_VALUE, WINHTTP_STATUS_CALLBACK,
    WINHTTP_WEB_SOCKET_ASYNC_RESULT, WINHTTP_WEB_SOCKET_CLOSE_OPERATION,
    WINHTTP_WEB_SOCKET_RECEIVE_OPERATION, WINHTTP_WEB_SOCKET_SEND_OPERATION,
    WINHTTP_WEB_SOCKET_SHUTDOWN_OPERATION, WINHTTP_WEB_SOCKET_STATUS,
    WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE, WinHttpCloseHandle, WinHttpQueryDataAvailable,
    WinHttpReadData, WinHttpReceiveResponse, WinHttpSendRequest, WinHttpSetOption,
    WinHttpSetStatusCallback, WinHttpWebSocketClose, WinHttpWebSocketCompleteUpgrade,
    WinHttpWebSocketReceive, WinHttpWebSocketSend,
};

use super::client::HttpError;
use super::winhttp_async_state::{
    AsyncEvent, AsyncStateCore, READ_BUF_CAP, bound_read_len, is_public_peer_utf16,
};
use super::winhttp_ffi::{
    WinHttpHandle, error_from_win32, query_raw_headers_raw, query_status_code_raw,
    winhttp_last_error,
};
use super::winhttp_ws_state::{
    ERROR_WINHTTP_OPERATION_CANCELLED, WS_RECV_CHUNK, WsAsyncStateCore, WsOperation, WsReadEvent,
    WsWriteEvent,
};

const WINHTTP_WS_NORMAL_CLOSE: u16 = 1000;

struct AsyncOpState {
    handle: *mut c_void,
    core: AsyncStateCore,
}

#[expect(
    unsafe_code,
    reason = "AsyncOpState protects a WinHTTP handle accessed strictly under its Mutex."
)]
// SAFETY: `handle` is only accessed while holding `AsyncOpContext::state` and closed at most once.
unsafe impl Send for AsyncOpState {}

struct AsyncOpContext {
    body: Bytes,
    read_buf: Mutex<Vec<u8>>,
    require_public_ip: bool,
    state: Mutex<AsyncOpState>,
}

impl AsyncOpContext {
    #[expect(
        unsafe_code,
        reason = "WinHttpCloseHandle cancels pending async I/O and triggers HANDLE_CLOSING."
    )]
    fn close_handle(&self) {
        let raw = {
            let mut state = lock_or_recover(&self.state, "winhttp_async_state");
            std::mem::replace(&mut state.handle, ptr::null_mut())
        };
        if !raw.is_null() {
            // SAFETY: `raw` is a valid WinHTTP request handle closed at most once.
            unsafe {
                WinHttpCloseHandle(raw);
            }
        }
    }

    fn prepare_op(&self) -> Result<*mut c_void, HttpError> {
        let mut state = lock_or_recover(&self.state, "winhttp_async_state");
        let handle_null = state.handle.is_null();
        state.core.prepare_op(handle_null)?;
        Ok(state.handle)
    }

    fn take_ready(
        state: &mut AsyncOpState,
        context: &'static str,
    ) -> Option<Result<AsyncEvent, HttpError>> {
        state.core.take_ready(context, error_from_win32)
    }

    async fn wait_event_raw(&self, context: &'static str) -> Result<AsyncEvent, HttpError> {
        poll_fn(|cx| {
            let mut state = lock_or_recover(&self.state, "winhttp_async_state");
            if let Some(res) = Self::take_ready(&mut state, context) {
                return Poll::Ready(res);
            }
            state.core.waker = Some(cx.waker().clone());
            Poll::Pending
        })
        .await
    }

    #[cfg(not(test))]
    async fn wait_event(&self, context: &'static str) -> Result<AsyncEvent, HttpError> {
        self.wait_event_raw(context).await
    }

    #[cfg(test)]
    #[expect(
        clippy::disallowed_methods,
        reason = "Test-only real-time grace wait so start_paused virtual clock does not outrun WinHTTP OS callbacks."
    )]
    async fn wait_event(&self, context: &'static str) -> Result<AsyncEvent, HttpError> {
        let grace_start = std::time::Instant::now();
        for i in 0_u32.. {
            let ready = {
                let mut state = lock_or_recover(&self.state, "winhttp_async_state");
                Self::take_ready(&mut state, context)
            };
            if let Some(res) = ready {
                return res;
            }
            if i >= 16 {
                if grace_start.elapsed() >= std::time::Duration::from_millis(150) {
                    break;
                }
                std::thread::sleep(std::time::Duration::from_millis(1));
            }
            tokio::task::yield_now().await;
        }
        loop {
            let real_start = std::time::Instant::now();
            tokio::select! {
                biased;
                res = self.wait_event_raw(context) => return res,
                () = tokio::time::sleep(std::time::Duration::from_secs(2)) => {
                    if real_start.elapsed() < std::time::Duration::from_millis(200) {
                        std::thread::sleep(std::time::Duration::from_millis(1));
                        tokio::task::yield_now().await;
                    }
                }
            }
        }
    }
}

#[expect(
    unsafe_code,
    reason = "WinHTTP passes a UTF-16 peer IP string of `info_len` code units."
)]
fn check_connected_peer_is_public(info: *mut c_void, info_len: u32) -> bool {
    if info.is_null() || info_len == 0 {
        return false;
    }
    let len = usize::try_from(info_len).unwrap_or(0);
    // SAFETY: WinHTTP passes a valid UTF-16 buffer of `info_len` `u16` units for CONNECTED_TO_SERVER.
    let wide = unsafe { std::slice::from_raw_parts(info.cast::<u16>(), len) };
    is_public_peer_utf16(wide)
}

#[expect(
    unsafe_code,
    reason = "Reads typed WinHTTP status info pointers supplied by the OS callback."
)]
fn decode_callback_event(status: u32, info: *mut c_void, info_len: u32) -> Option<AsyncEvent> {
    let info_bytes = usize::try_from(info_len).unwrap_or(0);
    match status {
        WINHTTP_CALLBACK_STATUS_SENDREQUEST_COMPLETE => Some(AsyncEvent::SendComplete),
        WINHTTP_CALLBACK_STATUS_HEADERS_AVAILABLE => Some(AsyncEvent::HeadersAvailable),
        WINHTTP_CALLBACK_STATUS_DATA_AVAILABLE => {
            let avail = if info.is_null() || info_bytes < size_of::<u32>() {
                0
            } else {
                // SAFETY: WinHTTP passes a valid pointer to `u32` available byte count.
                unsafe { *info.cast::<u32>() }
            };
            Some(AsyncEvent::DataAvailable(avail))
        }
        WINHTTP_CALLBACK_STATUS_READ_COMPLETE => Some(AsyncEvent::ReadComplete(info_bytes)),
        WINHTTP_CALLBACK_STATUS_REQUEST_ERROR => {
            let code = if info.is_null() || info_bytes < size_of::<WINHTTP_ASYNC_RESULT>() {
                0
            } else {
                // SAFETY: WinHTTP passes a valid pointer to `WINHTTP_ASYNC_RESULT`.
                unsafe { (*info.cast::<WINHTTP_ASYNC_RESULT>()).dwError }
            };
            Some(AsyncEvent::Error(code))
        }
        _ => None,
    }
}

#[expect(
    unsafe_code,
    reason = "Fail-closed abort closes the WinHTTP handle if a non-public peer is connected."
)]
fn handle_connected_status(ctx: &AsyncOpContext, info: *mut c_void, info_len: u32) {
    if !ctx.require_public_ip || check_connected_peer_is_public(info, info_len) {
        return;
    }
    let (raw, waker) = {
        let mut state = lock_or_recover(&ctx.state, "winhttp_async_state");
        let waker = state.core.mark_ssrf_blocked();
        (std::mem::replace(&mut state.handle, ptr::null_mut()), waker)
    };
    if !raw.is_null() {
        // SAFETY: Fail-closed abort before request bytes are transmitted.
        unsafe {
            WinHttpCloseHandle(raw);
        }
    }
    if let Some(w) = waker {
        w.wake();
    }
}

#[expect(
    unsafe_code,
    reason = "WinHTTP async status callback receives completion events and reclaims Arc on HANDLE_CLOSING."
)]
unsafe extern "system" fn async_status_callback(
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
        let ctx = unsafe { &*(dw_context as *const AsyncOpContext) };
        if dw_internet_status == WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING {
            let waker = {
                let mut state = lock_or_recover(&ctx.state, "winhttp_async_state");
                state.handle = ptr::null_mut();
                state.core.mark_closed()
            };
            if let Some(w) = waker {
                w.wake();
            }
            // SAFETY: `HANDLE_CLOSING` fires exactly once as the final callback for this handle.
            drop(unsafe { Arc::from_raw(dw_context as *const AsyncOpContext) });
            return;
        }
        if dw_internet_status == WINHTTP_CALLBACK_STATUS_CONNECTED_TO_SERVER {
            handle_connected_status(ctx, lpv_status_information, dw_status_information_length);
            return;
        }
        if let Some(ev) = decode_callback_event(
            dw_internet_status,
            lpv_status_information,
            dw_status_information_length,
        ) {
            let waker = {
                let mut state = lock_or_recover(&ctx.state, "winhttp_async_state");
                state.core.push_event(ev)
            };
            if let Some(w) = waker {
                w.wake();
            }
        }
    }));
    if outcome.is_err() {
        tracing::error!("panic in WinHTTP async status callback");
    }
}

/// Async `WinHTTP` request wrapper that cancels in-flight I/O immediately on `Drop`.
///
/// `conn` and `session` live on this struct (not inside `AsyncOpContext`) so `Drop` closes
/// the request handle first and releases parent handles on the caller thread, never inside
/// `WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING` (which would deadlock `WinHttpCloseHandle`).
pub(super) struct AsyncWinHttpRequest {
    ctx: Arc<AsyncOpContext>,
    conn: Option<WinHttpHandle>,
    session: Option<Arc<WinHttpHandle>>,
}

impl Drop for AsyncWinHttpRequest {
    fn drop(&mut self) {
        self.ctx.close_handle();
    }
}

impl AsyncWinHttpRequest {
    #[expect(
        unsafe_code,
        reason = "Binds AsyncOpContext and registers WinHttpSetStatusCallback on the request handle."
    )]
    pub(super) fn attach(
        session: Arc<WinHttpHandle>,
        conn: WinHttpHandle,
        request: WinHttpHandle,
        body: Bytes,
        require_public_ip: bool,
    ) -> Result<Self, HttpError> {
        let raw_handle = request.into_raw();
        let ctx = Arc::new(AsyncOpContext {
            body,
            read_buf: Mutex::new(vec![0_u8; READ_BUF_CAP]),
            require_public_ip,
            state: Mutex::new(AsyncOpState {
                handle: raw_handle,
                core: AsyncStateCore::new(),
            }),
        });
        let ctx_ptr = Arc::into_raw(Arc::clone(&ctx)) as usize;
        // SAFETY: `raw_handle` is valid; `ctx_ptr` stays alive until `HANDLE_CLOSING` or rollback below.
        let opt_ok = unsafe {
            WinHttpSetOption(
                raw_handle,
                WINHTTP_OPTION_CONTEXT_VALUE,
                (&raw const ctx_ptr).cast(),
                u32::try_from(size_of::<usize>()).unwrap_or(8),
            )
        };
        if opt_ok == 0 {
            // SAFETY: Callback was not registered, so reclaim the raw Arc and close the handle.
            unsafe {
                drop(Arc::from_raw(ctx_ptr as *const AsyncOpContext));
                WinHttpCloseHandle(raw_handle);
            }
            return Err(winhttp_last_error("winhttp_set_context_failed"));
        }
        // SAFETY: `async_status_callback` is valid and `ctx_ptr` is installed on `raw_handle`.
        let prev = unsafe {
            WinHttpSetStatusCallback(
                raw_handle,
                Some(async_status_callback),
                WINHTTP_CALLBACK_FLAG_ALL_NOTIFICATIONS,
                0,
            )
        };
        if prev.is_some() {
            // SAFETY: Callback registration failed on a fresh handle; reclaim Arc and close handle.
            unsafe {
                drop(Arc::from_raw(ctx_ptr as *const AsyncOpContext));
                WinHttpCloseHandle(raw_handle);
            }
            return Err(winhttp_last_error("winhttp_set_callback_failed"));
        }
        Ok(Self {
            ctx,
            conn: Some(conn),
            session: Some(session),
        })
    }

    #[expect(
        unsafe_code,
        reason = "Upgrades HTTP 101 request handle to an async WebSocket handle bound to Arc<WsAsyncContext>."
    )]
    pub(super) fn complete_ws_upgrade(mut self) -> Result<AsyncWinHttpWs, HttpError> {
        let req_handle = self.active_handle()?;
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
        self.ctx.close_handle();
        let (Some(conn), Some(session)) = (self.conn.take(), self.session.take()) else {
            ws_ctx.close_handle();
            return Err(HttpError::msg("winhttp_ws_missing_parent_handles"));
        };
        Ok(AsyncWinHttpWs {
            ctx: ws_ctx,
            _conn: conn,
            _session: session,
        })
    }

    #[expect(
        unsafe_code,
        reason = "Calls asynchronous WinHttpSendRequest with body kept alive in AsyncOpContext."
    )]
    pub(super) async fn send_request(&self) -> Result<(), HttpError> {
        let handle = self.ctx.prepare_op()?;
        let body_len =
            u32::try_from(self.ctx.body.len()).map_err(|_| HttpError::msg("body_too_large"))?;
        let body_ptr = if self.ctx.body.is_empty() {
            ptr::null()
        } else {
            self.ctx.body.as_ptr().cast::<c_void>()
        };
        let ctx_addr = Arc::as_ptr(&self.ctx) as usize;
        // SAFETY: `self.ctx.body` stays pinned in `AsyncOpContext` until `HANDLE_CLOSING`.
        let ok = unsafe {
            WinHttpSendRequest(
                handle,
                ptr::null(),
                0,
                body_ptr,
                body_len,
                body_len,
                ctx_addr,
            )
        };
        if ok == 0 {
            if lock_or_recover(&self.ctx.state, "winhttp_async_state")
                .core
                .ssrf_blocked
            {
                return Err(HttpError::msg("ssrf_non_public_peer_blocked"));
            }
            return Err(winhttp_last_error("winhttp_send_failed"));
        }
        match self.ctx.wait_event("winhttp_send_failed").await? {
            AsyncEvent::SendComplete => Ok(()),
            _ => Err(HttpError::msg("winhttp_unexpected_send_event")),
        }
    }

    #[expect(
        unsafe_code,
        reason = "Calls asynchronous WinHttpReceiveResponse on the active request handle."
    )]
    pub(super) async fn receive_response(&self) -> Result<(), HttpError> {
        let handle = self.ctx.prepare_op()?;
        // SAFETY: `handle` completed `WinHttpSendRequest`.
        let ok = unsafe { WinHttpReceiveResponse(handle, ptr::null_mut()) };
        if ok == 0 {
            return Err(winhttp_last_error("winhttp_receive_failed"));
        }
        match self.ctx.wait_event("winhttp_receive_failed").await? {
            AsyncEvent::HeadersAvailable => Ok(()),
            _ => Err(HttpError::msg("winhttp_unexpected_headers_event")),
        }
    }

    fn active_handle(&self) -> Result<*mut c_void, HttpError> {
        let state = lock_or_recover(&self.ctx.state, "winhttp_async_state");
        state.core.check_open(state.handle.is_null())?;
        Ok(state.handle)
    }

    pub(super) fn query_status_code(&self) -> Result<u16, HttpError> {
        query_status_code_raw(self.active_handle()?)
    }

    pub(super) fn query_raw_headers(&self) -> Result<String, HttpError> {
        query_raw_headers_raw(self.active_handle()?)
    }

    #[expect(
        unsafe_code,
        reason = "Calls asynchronous WinHttpQueryDataAvailable with null output pointer."
    )]
    pub(super) async fn query_data_available(&self) -> Result<u32, HttpError> {
        let handle = self.ctx.prepare_op()?;
        // SAFETY: In async mode, `lpdwNumberOfBytesAvailable` MUST be null.
        let ok = unsafe { WinHttpQueryDataAvailable(handle, ptr::null_mut()) };
        if ok == 0 {
            return Err(winhttp_last_error("winhttp_query_data_failed"));
        }
        match self.ctx.wait_event("winhttp_query_data_failed").await? {
            AsyncEvent::DataAvailable(avail) => Ok(avail),
            _ => Err(HttpError::msg("winhttp_unexpected_data_event")),
        }
    }

    #[expect(
        unsafe_code,
        reason = "Calls asynchronous WinHttpReadData into the fixed buffer owned by AsyncOpContext."
    )]
    pub(super) async fn read_data(&self, max_len: usize) -> Result<Bytes, HttpError> {
        let handle = self.ctx.prepare_op()?;
        let cap = max_len.min(READ_BUF_CAP);
        if cap == 0 {
            return Ok(Bytes::new());
        }
        let buf_ptr = {
            lock_or_recover(&self.ctx.read_buf, "winhttp_read_buf")
                .as_mut_ptr()
                .cast::<c_void>()
        };
        let cap_u32 = u32::try_from(cap).unwrap_or(16_384);
        // SAFETY: `read_buf` is fixed-capacity inside `AsyncOpContext` (alive until `HANDLE_CLOSING`),
        // not accessed while read is in flight, and `lpdwNumberOfBytesRead` MUST be null in async mode.
        let ok = unsafe { WinHttpReadData(handle, buf_ptr, cap_u32, ptr::null_mut()) };
        if ok == 0 {
            return Err(winhttp_last_error("winhttp_read_failed"));
        }
        match self.ctx.wait_event("winhttp_read_failed").await? {
            AsyncEvent::ReadComplete(n) => {
                let guard = lock_or_recover(&self.ctx.read_buf, "winhttp_read_buf");
                let actual = bound_read_len(cap, n, guard.len());
                Ok(Bytes::copy_from_slice(guard.get(..actual).unwrap_or(&[])))
            }
            _ => Err(HttpError::msg("winhttp_unexpected_read_event")),
        }
    }
}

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
        match dw_internet_status {
            WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING => {
                let (rw, ww) = lock_or_recover(&ctx.state, "winhttp_ws_state").mark_closed();
                if let Some(w) = rw {
                    w.wake();
                }
                if let Some(w) = ww {
                    w.wake();
                }
                // SAFETY: `HANDLE_CLOSING` fires exactly once as the final callback for this handle.
                drop(unsafe { Arc::from_raw(dw_context as *const WsAsyncContext) });
            }
            WINHTTP_CALLBACK_STATUS_READ_COMPLETE => {
                let info_bytes = usize::try_from(dw_status_information_length).unwrap_or(0);
                let ev = if !lpv_status_information.is_null()
                    && info_bytes >= size_of::<WINHTTP_WEB_SOCKET_STATUS>()
                {
                    // SAFETY: WinHTTP passes a valid `WINHTTP_WEB_SOCKET_STATUS` on read completion.
                    let status =
                        unsafe { *lpv_status_information.cast::<WINHTTP_WEB_SOCKET_STATUS>() };
                    WsReadEvent::Chunk {
                        bytes_read: usize::try_from(status.dwBytesTransferred).unwrap_or(0),
                        buffer_type: status.eBufferType,
                    }
                } else {
                    WsReadEvent::Error(ERROR_WINHTTP_OPERATION_CANCELLED)
                };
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
                let (op, code) =
                    decode_ws_error(lpv_status_information, dw_status_information_length);
                let (rw, ww) =
                    lock_or_recover(&ctx.state, "winhttp_ws_state").complete_error(op, code);
                if let Some(w) = rw {
                    w.wake();
                }
                if let Some(w) = ww {
                    w.wake();
                }
            }
            _ => {}
        }
    }));
    if outcome.is_err() {
        tracing::error!("panic in WinHTTP async WebSocket callback");
    }
}

/// Active async `WinHTTP` WebSocket handle whose `Drop` closes the WebSocket handle first and
/// drops parent connection and session handles on the caller thread outside any callback.
pub(super) struct AsyncWinHttpWs {
    ctx: Arc<WsAsyncContext>,
    _conn: WinHttpHandle,
    _session: Arc<WinHttpHandle>,
}

impl Drop for AsyncWinHttpWs {
    fn drop(&mut self) {
        self.ctx.close_handle();
    }
}

impl AsyncWinHttpWs {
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
