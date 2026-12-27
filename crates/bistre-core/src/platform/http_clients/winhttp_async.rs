//! Asynchronous `WinHTTP` request state machine with immediate drop cancellation,
//! SSRF connected-peer validation, and incremental `WinHttpQueryDataAvailable` reads.

use std::ffi::c_void;
use std::future::poll_fn;
use std::net::IpAddr;
use std::ptr;
use std::sync::{Arc, Mutex};
use std::task::{Poll, Waker};

use bistre_protocol::lock_or_recover;
use bytes::Bytes;
use windows_sys::Win32::Networking::WinHttp::{
    WINHTTP_ASYNC_RESULT, WINHTTP_CALLBACK_FLAG_ALL_NOTIFICATIONS,
    WINHTTP_CALLBACK_STATUS_CONNECTED_TO_SERVER, WINHTTP_CALLBACK_STATUS_DATA_AVAILABLE,
    WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING, WINHTTP_CALLBACK_STATUS_HEADERS_AVAILABLE,
    WINHTTP_CALLBACK_STATUS_READ_COMPLETE, WINHTTP_CALLBACK_STATUS_REQUEST_ERROR,
    WINHTTP_CALLBACK_STATUS_SENDREQUEST_COMPLETE, WINHTTP_OPTION_CONTEXT_VALUE, WinHttpCloseHandle,
    WinHttpQueryDataAvailable, WinHttpReadData, WinHttpReceiveResponse, WinHttpSendRequest,
    WinHttpSetOption, WinHttpSetStatusCallback,
};

use super::client::HttpError;
use super::winhttp_ffi::{
    WinHttpHandle, error_from_win32, query_raw_headers_raw, query_status_code_raw,
    winhttp_last_error,
};

const READ_BUF_CAP: usize = 16 * 1024;

#[derive(Debug, Clone, Copy)]
enum AsyncEvent {
    SendComplete,
    HeadersAvailable,
    DataAvailable(u32),
    ReadComplete(usize),
    Error(u32),
}

struct AsyncOpState {
    handle: *mut c_void,
    event: Option<AsyncEvent>,
    waker: Option<Waker>,
    ssrf_blocked: bool,
    closed: bool,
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
        if state.ssrf_blocked {
            return Err(HttpError::msg("ssrf_non_public_peer_blocked"));
        }
        if state.handle.is_null() || state.closed {
            return Err(HttpError::msg("winhttp_handle_closed"));
        }
        state.event = None;
        Ok(state.handle)
    }

    fn take_ready(
        state: &mut AsyncOpState,
        context: &'static str,
    ) -> Option<Result<AsyncEvent, HttpError>> {
        if state.ssrf_blocked {
            return Some(Err(HttpError::msg("ssrf_non_public_peer_blocked")));
        }
        if let Some(ev) = state.event.take() {
            return Some(match ev {
                AsyncEvent::Error(code) => Err(error_from_win32(context, code)),
                other => Ok(other),
            });
        }
        state
            .closed
            .then(|| Err(HttpError::msg("winhttp_handle_closed")))
    }

    async fn wait_event_raw(&self, context: &'static str) -> Result<AsyncEvent, HttpError> {
        poll_fn(|cx| {
            let mut state = lock_or_recover(&self.state, "winhttp_async_state");
            if let Some(res) = Self::take_ready(&mut state, context) {
                return Poll::Ready(res);
            }
            state.waker = Some(cx.waker().clone());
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
    let trimmed = wide.split(|&c| c == 0).next().unwrap_or(&[]);
    let ip_str = String::from_utf16_lossy(trimmed);
    ip_str
        .trim()
        .trim_matches(['[', ']'])
        .parse::<IpAddr>()
        .is_ok_and(crate::ssrf::is_public_ip)
}

#[expect(
    unsafe_code,
    reason = "Reads typed WinHTTP status info pointers supplied by the OS callback."
)]
fn decode_callback_event(status: u32, info: *mut c_void, info_len: u32) -> Option<AsyncEvent> {
    match status {
        WINHTTP_CALLBACK_STATUS_SENDREQUEST_COMPLETE => Some(AsyncEvent::SendComplete),
        WINHTTP_CALLBACK_STATUS_HEADERS_AVAILABLE => Some(AsyncEvent::HeadersAvailable),
        WINHTTP_CALLBACK_STATUS_DATA_AVAILABLE => {
            let avail = if info.is_null() {
                0
            } else {
                // SAFETY: WinHTTP passes a valid pointer to `u32` available byte count.
                unsafe { *info.cast::<u32>() }
            };
            Some(AsyncEvent::DataAvailable(avail))
        }
        WINHTTP_CALLBACK_STATUS_READ_COMPLETE => Some(AsyncEvent::ReadComplete(
            usize::try_from(info_len).unwrap_or(0),
        )),
        WINHTTP_CALLBACK_STATUS_REQUEST_ERROR => {
            let code = if info.is_null() {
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
        state.ssrf_blocked = true;
        (
            std::mem::replace(&mut state.handle, ptr::null_mut()),
            state.waker.take(),
        )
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
                state.closed = true;
                state.handle = ptr::null_mut();
                state.waker.take()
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
                state.event = Some(ev);
                state.waker.take()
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
/// `_conn` and `_session` live on this struct (not inside `AsyncOpContext`) so `Drop` closes
/// the request handle first and releases parent handles on the caller thread, never inside
/// `WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING` (which would deadlock `WinHttpCloseHandle`).
pub(super) struct AsyncWinHttpRequest {
    ctx: Arc<AsyncOpContext>,
    _conn: WinHttpHandle,
    _session: Arc<WinHttpHandle>,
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
                event: None,
                waker: None,
                ssrf_blocked: false,
                closed: false,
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
            if lock_or_recover(&self.ctx.state, "winhttp_async_state").ssrf_blocked {
                return Err(HttpError::msg("ssrf_non_public_peer_blocked"));
            }
            return Err(winhttp_last_error("winhttp_send_failed"));
        }
        self.ctx.wait_event("winhttp_send_failed").await?;
        Ok(())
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
        self.ctx.wait_event("winhttp_receive_failed").await?;
        Ok(())
    }

    pub(super) fn query_status_code(&self) -> Result<u16, HttpError> {
        let handle = lock_or_recover(&self.ctx.state, "winhttp_async_state").handle;
        if handle.is_null() {
            return Err(HttpError::msg("winhttp_handle_closed"));
        }
        query_status_code_raw(handle)
    }

    pub(super) fn query_raw_headers(&self) -> Result<String, HttpError> {
        let handle = lock_or_recover(&self.ctx.state, "winhttp_async_state").handle;
        if handle.is_null() {
            return Err(HttpError::msg("winhttp_handle_closed"));
        }
        query_raw_headers_raw(handle)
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
                let actual = n.min(cap).min(guard.len());
                Ok(Bytes::copy_from_slice(guard.get(..actual).unwrap_or(&[])))
            }
            _ => Err(HttpError::msg("winhttp_unexpected_read_event")),
        }
    }
}
