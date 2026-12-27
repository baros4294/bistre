//! Audited Windows `WinHTTP` FFI shim providing safe RAII handles and validated C API wrappers.

use std::ffi::c_void;
use std::net::IpAddr;
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};

use windows_sys::Win32::Foundation::GetLastError;
use windows_sys::Win32::Networking::WinHttp::{
    WINHTTP_ACCESS_TYPE_NAMED_PROXY, WINHTTP_ACCESS_TYPE_NO_PROXY, WINHTTP_ADDREQ_FLAG_ADD,
    WINHTTP_CALLBACK_STATUS_CONNECTED_TO_SERVER, WINHTTP_DISABLE_REDIRECTS, WINHTTP_FLAG_SECURE,
    WINHTTP_OPTION_DISABLE_FEATURE, WINHTTP_OPTION_PROXY, WINHTTP_OPTION_UPGRADE_TO_WEB_SOCKET,
    WINHTTP_PROXY_INFO, WINHTTP_QUERY_FLAG_NUMBER, WINHTTP_QUERY_RAW_HEADERS_CRLF,
    WINHTTP_QUERY_STATUS_CODE, WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE,
    WinHttpAddRequestHeaders, WinHttpCloseHandle, WinHttpConnect, WinHttpOpen, WinHttpOpenRequest,
    WinHttpQueryHeaders, WinHttpReadData, WinHttpReceiveResponse, WinHttpSendRequest,
    WinHttpSetOption, WinHttpSetStatusCallback, WinHttpSetTimeouts, WinHttpWebSocketClose,
    WinHttpWebSocketCompleteUpgrade, WinHttpWebSocketReceive, WinHttpWebSocketSend,
};
pub(super) use windows_sys::Win32::Networking::WinHttp::{
    WINHTTP_WEB_SOCKET_BINARY_FRAGMENT_BUFFER_TYPE, WINHTTP_WEB_SOCKET_BINARY_MESSAGE_BUFFER_TYPE,
    WINHTTP_WEB_SOCKET_CLOSE_BUFFER_TYPE, WINHTTP_WEB_SOCKET_UTF8_FRAGMENT_BUFFER_TYPE,
    WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE as WINHTTP_WS_UTF8_MESSAGE,
};

use super::client::HttpError;

const ERROR_WINHTTP_TIMEOUT: u32 = 12_002;
const WINHTTP_WS_NORMAL_CLOSE: u16 = 1000;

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

impl WinHttpHandle {
    fn from_raw(raw: *mut c_void) -> Result<Self, HttpError> {
        if raw.is_null() {
            return Err(winhttp_last_error("winhttp_handle_null"));
        }
        Ok(Self(raw))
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

#[expect(
    unsafe_code,
    reason = "GetLastError reads the thread-local Win32 error code."
)]
pub(super) fn winhttp_last_error(context: &str) -> HttpError {
    // SAFETY: `GetLastError` has no preconditions.
    let code = unsafe { GetLastError() };
    if code == ERROR_WINHTTP_TIMEOUT {
        return HttpError::timeout("winhttp_timeout");
    }
    HttpError::msg(format!("{context}:{code}"))
}

#[expect(
    clippy::disallowed_methods,
    reason = "the single sanctioned builder for WinHTTP sessions"
)]
#[expect(
    unsafe_code,
    reason = "WinHttpOpen creates the OS-native WinHTTP session handle."
)]
pub(super) fn open_session(user_agent: &str) -> Result<WinHttpHandle, HttpError> {
    let ua = to_wide(user_agent);
    // SAFETY: `ua` is NUL-terminated UTF-16; null proxy strings are valid with NO_PROXY.
    let raw = unsafe {
        WinHttpOpen(
            ua.as_ptr(),
            WINHTTP_ACCESS_TYPE_NO_PROXY,
            ptr::null(),
            ptr::null(),
            0,
        )
    };
    WinHttpHandle::from_raw(raw)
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

struct SsrfCallbackCtx {
    require_public_ip: bool,
    blocked: AtomicBool,
}

#[expect(
    unsafe_code,
    reason = "WinHTTP status callback inspects connected peer IP before transmitting request bytes."
)]
unsafe extern "system" fn ssrf_status_callback(
    handle: *mut c_void,
    dw_context: usize,
    dw_internet_status: u32,
    lpv_status_information: *mut c_void,
    dw_status_information_length: u32,
) {
    let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if dw_internet_status != WINHTTP_CALLBACK_STATUS_CONNECTED_TO_SERVER || dw_context == 0 {
            return;
        }
        // SAFETY: `dw_context` points to `SsrfCallbackCtx` alive for the request lifetime.
        let ctx = unsafe { &*(dw_context as *const SsrfCallbackCtx) };
        if !ctx.require_public_ip {
            return;
        }
        let ip_ok = if lpv_status_information.is_null() || dw_status_information_length == 0 {
            false
        } else {
            let len = usize::try_from(dw_status_information_length).unwrap_or(0);
            // SAFETY: WinHTTP passes a UTF-16 IP string of `dw_status_information_length` units.
            let wide =
                unsafe { std::slice::from_raw_parts(lpv_status_information.cast::<u16>(), len) };
            let trimmed = wide.split(|&c| c == 0).next().unwrap_or(&[]);
            let ip_str = String::from_utf16_lossy(trimmed);
            ip_str
                .trim()
                .trim_matches(['[', ']'])
                .parse::<IpAddr>()
                .is_ok_and(crate::ssrf::is_public_ip)
        };
        if !ip_ok {
            ctx.blocked.store(true, Ordering::SeqCst);
            // SAFETY: Closing the handle fail-closed aborts transmission before request bytes are sent.
            unsafe {
                WinHttpCloseHandle(handle);
            }
        }
    }));
    if outcome.is_err() {
        tracing::error!("panic in WinHTTP SSRF status callback");
    }
}

#[expect(
    unsafe_code,
    reason = "Executes WinHttpSendRequest and WinHttpReceiveResponse with SSRF status callback."
)]
pub(super) fn send_and_receive(
    request: &WinHttpHandle,
    body: &[u8],
    require_public_ip: bool,
) -> Result<(), HttpError> {
    let ssrf_ctx = Box::new(SsrfCallbackCtx {
        require_public_ip,
        blocked: AtomicBool::new(false),
    });
    if require_public_ip {
        // SAFETY: `ssrf_ctx` stays alive until callback is cleared below.
        unsafe {
            WinHttpSetStatusCallback(
                request.0,
                Some(ssrf_status_callback),
                WINHTTP_CALLBACK_STATUS_CONNECTED_TO_SERVER,
                0,
            );
        }
    }
    let body_ptr = if body.is_empty() {
        ptr::null()
    } else {
        body.as_ptr().cast::<c_void>()
    };
    let body_len = u32::try_from(body.len()).map_err(|_| HttpError::msg("body_too_large"))?;
    let ctx_addr = if require_public_ip {
        (&raw const *ssrf_ctx) as usize
    } else {
        0
    };
    // SAFETY: `request.0` and `body_ptr` (for `body_len` bytes) are valid for the synchronous call.
    let sent = unsafe {
        WinHttpSendRequest(
            request.0,
            ptr::null(),
            0,
            body_ptr.cast_mut(),
            body_len,
            body_len,
            ctx_addr,
        )
    };
    if ssrf_ctx.blocked.load(Ordering::SeqCst) {
        return Err(HttpError::msg("ssrf_non_public_peer_blocked"));
    }
    if sent == 0 {
        return Err(winhttp_last_error("winhttp_send_failed"));
    }
    // SAFETY: `request.0` completed `WinHttpSendRequest`.
    let recv_ok = unsafe { WinHttpReceiveResponse(request.0, ptr::null_mut()) };
    if require_public_ip {
        // SAFETY: Clear callback before `ssrf_ctx` drops.
        unsafe {
            WinHttpSetStatusCallback(request.0, None, 0, 0);
        }
    }
    if ssrf_ctx.blocked.load(Ordering::SeqCst) {
        return Err(HttpError::msg("ssrf_non_public_peer_blocked"));
    }
    if recv_ok == 0 {
        return Err(winhttp_last_error("winhttp_receive_failed"));
    }
    Ok(())
}

#[expect(
    unsafe_code,
    reason = "Queries the numeric HTTP status code from a received WinHTTP response."
)]
pub(super) fn query_status_code(request: &WinHttpHandle) -> Result<u16, HttpError> {
    let mut code: u32 = 0;
    let mut size: u32 = u32::try_from(size_of::<u32>()).unwrap_or(4);
    // SAFETY: `code` is a valid u32 buffer matching `size`.
    let ok = unsafe {
        WinHttpQueryHeaders(
            request.0,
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

#[expect(
    unsafe_code,
    reason = "Queries raw CRLF response headers from a received WinHTTP response."
)]
pub(super) fn query_raw_headers(request: &WinHttpHandle) -> Result<String, HttpError> {
    let mut byte_len: u32 = 0;
    // SAFETY: First call with null buffer queries required byte length.
    unsafe {
        WinHttpQueryHeaders(
            request.0,
            WINHTTP_QUERY_RAW_HEADERS_CRLF,
            ptr::null(),
            ptr::null_mut(),
            &raw mut byte_len,
            ptr::null_mut(),
        );
    }
    let mut buf = vec![0_u16; usize::try_from(byte_len).unwrap_or(0) / 2 + 1];
    // SAFETY: `buf` has space for `byte_len` bytes.
    let ok = unsafe {
        WinHttpQueryHeaders(
            request.0,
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
    reason = "Reads response body chunks via WinHttpReadData into a bounded buffer."
)]
pub(super) fn read_data(request: &WinHttpHandle, buf: &mut [u8]) -> Result<usize, HttpError> {
    let mut read: u32 = 0;
    let cap = u32::try_from(buf.len()).unwrap_or(16_384);
    // SAFETY: `buf` is writable for `cap` bytes and `request.0` is valid.
    let ok = unsafe { WinHttpReadData(request.0, buf.as_mut_ptr().cast(), cap, &raw mut read) };
    if ok == 0 {
        return Err(winhttp_last_error("winhttp_read_failed"));
    }
    Ok(usize::try_from(read).unwrap_or(0).min(buf.len()))
}

#[expect(
    unsafe_code,
    reason = "Configures WinHTTP WebSocket upgrade option and timeouts on a valid request handle."
)]
pub(super) fn prepare_ws_upgrade(request: &WinHttpHandle, timeout_ms: i32) {
    // SAFETY: `request.0` is valid; `WINHTTP_OPTION_UPGRADE_TO_WEB_SOCKET` takes null/0.
    unsafe {
        WinHttpSetTimeouts(request.0, timeout_ms, timeout_ms, timeout_ms, 0);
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
    reason = "Calls WinHttpWebSocketSend with a valid UTF-8 byte slice."
)]
pub(super) fn ws_send_utf8(ws: &WinHttpHandle, payload: &[u8]) -> Result<(), u32> {
    let len = u32::try_from(payload.len()).map_err(|_| u32::MAX)?;
    // SAFETY: `payload` is readable for `len` bytes and `ws.0` is a valid WebSocket handle.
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
pub(super) fn ws_receive(ws: &WinHttpHandle, buf: &mut [u8]) -> Result<(usize, i32), u32> {
    let mut bytes_read: u32 = 0;
    let mut buf_type: i32 = 0;
    let cap = u32::try_from(buf.len()).unwrap_or(16_384);
    // SAFETY: `buf` is writable for `cap` bytes and `ws.0` is valid.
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
    reason = "WinHttpWebSocketClose sends a normal close frame on the owned handle."
)]
pub(super) fn ws_close_normal(ws: &WinHttpHandle) {
    // SAFETY: `ws.0` is a valid WinHTTP WebSocket handle.
    let _rc = unsafe { WinHttpWebSocketClose(ws.0, WINHTTP_WS_NORMAL_CLOSE, ptr::null_mut(), 0) };
}
