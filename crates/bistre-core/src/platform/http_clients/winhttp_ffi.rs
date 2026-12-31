//! Audited Windows `WinHTTP` FFI shim providing safe RAII handles and validated C API wrappers.

use std::ffi::c_void;
use std::ptr;

use windows_sys::Win32::Foundation::GetLastError;
use windows_sys::Win32::Networking::WinHttp::{
    WINHTTP_ACCESS_TYPE_NAMED_PROXY, WINHTTP_ACCESS_TYPE_NO_PROXY, WINHTTP_ADDREQ_FLAG_ADD,
    WINHTTP_DISABLE_REDIRECTS, WINHTTP_FLAG_ASYNC, WINHTTP_FLAG_SECURE,
    WINHTTP_OPTION_DISABLE_FEATURE, WINHTTP_OPTION_PROXY, WINHTTP_OPTION_UPGRADE_TO_WEB_SOCKET,
    WINHTTP_PROXY_INFO, WINHTTP_QUERY_FLAG_NUMBER, WINHTTP_QUERY_RAW_HEADERS_CRLF,
    WINHTTP_QUERY_STATUS_CODE, WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE,
    WinHttpAddRequestHeaders, WinHttpCloseHandle, WinHttpConnect, WinHttpOpen, WinHttpOpenRequest,
    WinHttpQueryHeaders, WinHttpReceiveResponse, WinHttpSendRequest, WinHttpSetOption,
    WinHttpSetTimeouts, WinHttpWebSocketClose, WinHttpWebSocketCompleteUpgrade,
    WinHttpWebSocketReceive, WinHttpWebSocketSend,
};
pub(super) use windows_sys::Win32::Networking::WinHttp::{
    WINHTTP_WEB_SOCKET_BINARY_FRAGMENT_BUFFER_TYPE, WINHTTP_WEB_SOCKET_BINARY_MESSAGE_BUFFER_TYPE,
    WINHTTP_WEB_SOCKET_CLOSE_BUFFER_TYPE, WINHTTP_WEB_SOCKET_UTF8_FRAGMENT_BUFFER_TYPE,
    WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE as WINHTTP_WS_UTF8_MESSAGE,
};

use super::client::HttpError;

pub(super) const ERROR_WINHTTP_TIMEOUT: u32 = 12_002;
pub(super) const ERROR_WINHTTP_OPERATION_CANCELLED: u32 = 12_017;
const WINHTTP_WS_NORMAL_CLOSE: u16 = 1000;
const WS_MIN_RECV_TIMEOUT_MS: i32 = 1_000;
const WS_MAX_RECV_TIMEOUT_MS: i32 = 15_000;

fn to_wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

pub(super) struct WinHttpHandle(*mut c_void);

#[expect(
    unsafe_code,
    reason = "WinHTTP handles are safe to transfer across threads and closed once on Drop."
)]
// SAFETY: `WinHTTP` handles are safe to transfer across threads and closed once on Drop.
unsafe impl Send for WinHttpHandle {}

#[expect(
    unsafe_code,
    reason = "WinHTTP session handles support concurrent WinHttpConnect calls from multiple threads."
)]
// SAFETY: `WinHTTP` session handles support concurrent `WinHttpConnect` calls from multiple threads.
unsafe impl Sync for WinHttpHandle {}

#[derive(Clone, Copy)]
pub(super) struct RawWsHandle(*mut c_void);

#[expect(
    unsafe_code,
    reason = "Raw WinHTTP WebSocket handle passed between coordinated Send/Sync owner and worker."
)]
// SAFETY: Coordinated by `CloseableWsHandle` so closing unblocks in-flight receive calls once.
unsafe impl Send for RawWsHandle {}

#[expect(
    unsafe_code,
    reason = "Raw WinHTTP WebSocket handle passed between coordinated Send/Sync owner and worker."
)]
// SAFETY: Coordinated by `CloseableWsHandle` so closing unblocks in-flight receive calls once.
unsafe impl Sync for RawWsHandle {}

impl WinHttpHandle {
    fn from_raw(raw: *mut c_void) -> Result<Self, HttpError> {
        if raw.is_null() {
            return Err(winhttp_last_error("winhttp_handle_null"));
        }
        Ok(Self(raw))
    }

    pub(super) fn raw_ws_handle(&self) -> RawWsHandle {
        RawWsHandle(self.0)
    }

    pub(super) fn into_raw(mut self) -> *mut c_void {
        std::mem::replace(&mut self.0, ptr::null_mut())
    }
}

impl Drop for WinHttpHandle {
    #[expect(
        unsafe_code,
        reason = "WinHttpCloseHandle releases the owned WinHTTP handle on drop."
    )]
    fn drop(&mut self) {
        if !self.0.is_null() {
            // SAFETY: `self.0` is a valid WinHTTP handle owned exclusively by this wrapper.
            unsafe {
                WinHttpCloseHandle(self.0);
            }
            self.0 = ptr::null_mut();
        }
    }
}

pub(super) fn error_from_win32(context: &str, code: u32) -> HttpError {
    if code == ERROR_WINHTTP_TIMEOUT {
        return HttpError::timeout("winhttp_timeout");
    }
    HttpError::msg(format!("{context}:{code}"))
}

#[expect(
    unsafe_code,
    reason = "GetLastError reads the thread-local Win32 error code."
)]
pub(super) fn winhttp_last_error(context: &str) -> HttpError {
    // SAFETY: `GetLastError` has no preconditions.
    error_from_win32(context, unsafe { GetLastError() })
}

#[expect(
    clippy::disallowed_methods,
    reason = "the single sanctioned builder for WinHTTP sessions"
)]
#[expect(
    unsafe_code,
    reason = "WinHttpOpen creates the OS-native WinHTTP session handle."
)]
fn open_session_with_flags(user_agent: &str, flags: u32) -> Result<WinHttpHandle, HttpError> {
    let ua = to_wide(user_agent);
    // SAFETY: `ua` is NUL-terminated UTF-16; null proxy strings are valid with NO_PROXY.
    let raw = unsafe {
        WinHttpOpen(
            ua.as_ptr(),
            WINHTTP_ACCESS_TYPE_NO_PROXY,
            ptr::null(),
            ptr::null(),
            flags,
        )
    };
    WinHttpHandle::from_raw(raw)
}

pub(super) fn open_sync_session(user_agent: &str) -> Result<WinHttpHandle, HttpError> {
    open_session_with_flags(user_agent, 0)
}

pub(super) fn open_async_session(user_agent: &str) -> Result<WinHttpHandle, HttpError> {
    open_session_with_flags(user_agent, WINHTTP_FLAG_ASYNC)
}

#[expect(
    unsafe_code,
    reason = "WinHttpConnect opens a connection handle on an initialized WinHTTP session."
)]
pub(super) fn connect(
    session: &WinHttpHandle,
    host: &str,
    port: u16,
) -> Result<WinHttpHandle, HttpError> {
    let host_w = to_wide(host);
    // SAFETY: `session.0` is valid and `host_w` is NUL-terminated UTF-16.
    WinHttpHandle::from_raw(unsafe { WinHttpConnect(session.0, host_w.as_ptr(), port, 0) })
}

#[expect(
    unsafe_code,
    reason = "WinHttpOpenRequest opens an HTTP/HTTPS request handle on an active connection."
)]
pub(super) fn open_request(
    conn: &WinHttpHandle,
    method: &str,
    path_and_query: &str,
    secure: bool,
) -> Result<WinHttpHandle, HttpError> {
    let method_w = to_wide(method);
    let path_w = to_wide(path_and_query);
    let flags = if secure { WINHTTP_FLAG_SECURE } else { 0 };
    // SAFETY: `conn.0` is valid; `method_w` and `path_w` are NUL-terminated UTF-16.
    WinHttpHandle::from_raw(unsafe {
        WinHttpOpenRequest(
            conn.0,
            method_w.as_ptr(),
            path_w.as_ptr(),
            ptr::null(),
            ptr::null(),
            ptr::null(),
            flags,
        )
    })
}

#[expect(
    unsafe_code,
    reason = "Configures WinHTTP disable-redirects and timeouts on a valid request handle."
)]
pub(super) fn configure_timeouts_and_no_redirects(
    request: &WinHttpHandle,
    connect_ms: i32,
    read_ms: i32,
) {
    let mut disable_redir: u32 = WINHTTP_DISABLE_REDIRECTS;
    // SAFETY: `request.0` is valid; option pointer matches WinHTTP expected size.
    unsafe {
        WinHttpSetOption(
            request.0,
            WINHTTP_OPTION_DISABLE_FEATURE,
            (&raw mut disable_redir).cast(),
            u32::try_from(size_of::<u32>()).unwrap_or(4),
        );
        WinHttpSetTimeouts(request.0, connect_ms, connect_ms, connect_ms, read_ms);
    }
}

#[expect(
    unsafe_code,
    reason = "Configures WinHTTP named proxy on a valid request handle."
)]
pub(super) fn set_named_proxy(request: &WinHttpHandle, proxy: &str) {
    let proxy_str = to_wide(proxy);
    let mut info = WINHTTP_PROXY_INFO {
        dwAccessType: WINHTTP_ACCESS_TYPE_NAMED_PROXY,
        lpszProxy: proxy_str.as_ptr().cast_mut(),
        lpszProxyBypass: ptr::null_mut(),
    };
    // SAFETY: `info` and `proxy_str` are valid for the synchronous `WinHttpSetOption` call.
    unsafe {
        WinHttpSetOption(
            request.0,
            WINHTTP_OPTION_PROXY,
            (&raw mut info).cast(),
            u32::try_from(size_of::<WINHTTP_PROXY_INFO>()).unwrap_or(24),
        );
    }
}

#[expect(
    unsafe_code,
    reason = "Adds NUL-terminated UTF-16 request headers to a valid WinHTTP request handle."
)]
pub(super) fn add_request_headers(
    request: &WinHttpHandle,
    hdr_block: &str,
) -> Result<(), HttpError> {
    if hdr_block.is_empty() {
        return Ok(());
    }
    let w = to_wide(hdr_block);
    // SAFETY: `w` is NUL-terminated UTF-16 and `request.0` is valid.
    let ok = unsafe {
        WinHttpAddRequestHeaders(request.0, w.as_ptr(), u32::MAX, WINHTTP_ADDREQ_FLAG_ADD)
    };
    if ok == 0 {
        return Err(winhttp_last_error("winhttp_add_headers_failed"));
    }
    Ok(())
}

#[expect(
    unsafe_code,
    reason = "Queries the numeric HTTP status code from a received WinHTTP response."
)]
pub(super) fn query_status_code_raw(raw_handle: *mut c_void) -> Result<u16, HttpError> {
    let mut code: u32 = 0;
    let mut size: u32 = u32::try_from(size_of::<u32>()).unwrap_or(4);
    // SAFETY: `code` is a valid u32 buffer matching `size`.
    let ok = unsafe {
        WinHttpQueryHeaders(
            raw_handle,
            WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
            ptr::null(),
            (&raw mut code).cast(),
            &raw mut size,
            ptr::null_mut(),
        )
    };
    if ok == 0 {
        return Err(winhttp_last_error("winhttp_query_status_failed"));
    }
    u16::try_from(code).map_err(|_| HttpError::msg("invalid_status_code"))
}

pub(super) fn query_status_code(request: &WinHttpHandle) -> Result<u16, HttpError> {
    query_status_code_raw(request.0)
}

#[expect(
    unsafe_code,
    reason = "Queries raw CRLF response headers from a received WinHTTP response."
)]
pub(super) fn query_raw_headers_raw(raw_handle: *mut c_void) -> Result<String, HttpError> {
    let mut byte_len: u32 = 0;
    // SAFETY: First call with null buffer queries required byte length.
    unsafe {
        WinHttpQueryHeaders(
            raw_handle,
            WINHTTP_QUERY_RAW_HEADERS_CRLF,
            ptr::null(),
            ptr::null_mut(),
            &raw mut byte_len,
            ptr::null_mut(),
        );
    }
    let raw_bytes = usize::try_from(byte_len).unwrap_or(0);
    if raw_bytes > super::winhttp_async_state::MAX_RESPONSE_HEADER_BYTES {
        return Err(HttpError::msg("winhttp_headers_too_large"));
    }
    let mut buf = vec![0_u16; raw_bytes / 2 + 1];
    // SAFETY: `buf` has space for `byte_len` bytes.
    let ok = unsafe {
        WinHttpQueryHeaders(
            raw_handle,
            WINHTTP_QUERY_RAW_HEADERS_CRLF,
            ptr::null(),
            buf.as_mut_ptr().cast(),
            &raw mut byte_len,
            ptr::null_mut(),
        )
    };
    if ok == 0 {
        return Err(winhttp_last_error("winhttp_query_headers_failed"));
    }
    let units = (usize::try_from(byte_len).unwrap_or(0) / 2).min(buf.len());
    Ok(String::from_utf16_lossy(buf.get(..units).unwrap_or(&[])))
}

#[expect(
    unsafe_code,
    reason = "Synchronous WinHttpSendRequest and WinHttpReceiveResponse for WebSocket upgrade."
)]
pub(super) fn send_and_receive_sync(request: &WinHttpHandle) -> Result<(), HttpError> {
    // SAFETY: `request.0` is a valid synchronous WinHTTP request handle.
    let sent = unsafe { WinHttpSendRequest(request.0, ptr::null(), 0, ptr::null(), 0, 0, 0) };
    if sent == 0 {
        return Err(winhttp_last_error("winhttp_send_failed"));
    }
    // SAFETY: `request.0` completed `WinHttpSendRequest`.
    let recv_ok = unsafe { WinHttpReceiveResponse(request.0, ptr::null_mut()) };
    if recv_ok == 0 {
        return Err(winhttp_last_error("winhttp_receive_failed"));
    }
    Ok(())
}

#[expect(
    unsafe_code,
    reason = "Configures WinHTTP WebSocket upgrade option and bounded timeouts on a valid request handle."
)]
pub(super) fn prepare_ws_upgrade(request: &WinHttpHandle, timeout_ms: i32) {
    let recv_timeout_ms = timeout_ms.clamp(WS_MIN_RECV_TIMEOUT_MS, WS_MAX_RECV_TIMEOUT_MS);
    // SAFETY: `request.0` is valid; `WINHTTP_OPTION_UPGRADE_TO_WEB_SOCKET` takes null/0.
    unsafe {
        WinHttpSetTimeouts(
            request.0,
            timeout_ms,
            timeout_ms,
            timeout_ms,
            recv_timeout_ms,
        );
        WinHttpSetOption(
            request.0,
            WINHTTP_OPTION_UPGRADE_TO_WEB_SOCKET,
            ptr::null(),
            0,
        );
    }
}

#[expect(
    unsafe_code,
    reason = "Upgrades an HTTP 101 WinHTTP request handle into a WebSocket handle."
)]
pub(super) fn complete_ws_upgrade(request: &WinHttpHandle) -> Result<WinHttpHandle, HttpError> {
    // SAFETY: Upgrades the HTTP 101 request handle into a WinHTTP WebSocket handle.
    WinHttpHandle::from_raw(unsafe { WinHttpWebSocketCompleteUpgrade(request.0, 0) })
}

#[expect(
    unsafe_code,
    reason = "Calls WinHttpWebSocketSend with a valid UTF-8 byte slice on a coordinated WS handle."
)]
pub(super) fn ws_send_utf8_raw(ws: RawWsHandle, payload: &[u8]) -> Result<(), u32> {
    let len = u32::try_from(payload.len()).map_err(|_| u32::MAX)?;
    // SAFETY: `payload` is readable for `len` bytes and `ws.0` is coordinated by `CloseableWsHandle`.
    let rc = unsafe {
        WinHttpWebSocketSend(
            ws.0,
            WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE,
            payload.as_ptr().cast::<c_void>().cast_mut(),
            len,
        )
    };
    if rc == 0 { Ok(()) } else { Err(rc) }
}

#[expect(
    unsafe_code,
    reason = "Reads WebSocket frames via WinHttpWebSocketReceive into a bounded buffer."
)]
pub(super) fn ws_receive_raw(ws: RawWsHandle, buf: &mut [u8]) -> Result<(usize, i32), u32> {
    let mut bytes_read: u32 = 0;
    let mut buf_type: i32 = 0;
    let cap = u32::try_from(buf.len()).unwrap_or(16_384);
    // SAFETY: `buf` is writable for `cap` bytes and `ws.0` is coordinated by `CloseableWsHandle`.
    let rc = unsafe {
        WinHttpWebSocketReceive(
            ws.0,
            buf.as_mut_ptr().cast(),
            cap,
            &raw mut bytes_read,
            &raw mut buf_type,
        )
    };
    if rc != 0 {
        return Err(rc);
    }
    let n = usize::try_from(bytes_read).unwrap_or(0).min(buf.len());
    Ok((n, buf_type))
}

#[expect(
    unsafe_code,
    reason = "WinHttpWebSocketClose sends a normal close frame on the coordinated handle."
)]
pub(super) fn ws_close_normal_raw(ws: RawWsHandle) {
    // SAFETY: `ws.0` is coordinated by `CloseableWsHandle`.
    let _rc = unsafe { WinHttpWebSocketClose(ws.0, WINHTTP_WS_NORMAL_CLOSE, ptr::null_mut(), 0) };
}
