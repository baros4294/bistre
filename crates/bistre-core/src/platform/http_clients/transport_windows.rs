//! Windows OS-native HTTP/1.1 transport backed by `windows-sys` WinHTTP.

use std::ffi::c_void;
use std::net::IpAddr;
use std::ptr;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use bytes::Bytes;
use http::StatusCode;
use http::header::{HOST, HeaderMap, HeaderName, HeaderValue, PROXY_AUTHORIZATION};
use tokio::sync::{mpsc, oneshot};
use windows_sys::Win32::Networking::WinHttp::{
    WINHTTP_ACCESS_TYPE_NAMED_PROXY, WINHTTP_ACCESS_TYPE_NO_PROXY, WINHTTP_ADDREQ_FLAG_ADD,
    WINHTTP_CALLBACK_STATUS_CONNECTED_TO_SERVER, WINHTTP_DISABLE_REDIRECTS, WINHTTP_FLAG_SECURE,
    WINHTTP_OPTION_DISABLE_FEATURE, WINHTTP_OPTION_PROXY, WINHTTP_PROXY_INFO,
    WINHTTP_QUERY_FLAG_NUMBER, WINHTTP_QUERY_RAW_HEADERS_CRLF, WINHTTP_QUERY_STATUS_CODE,
    WinHttpAddRequestHeaders, WinHttpCloseHandle, WinHttpConnect, WinHttpOpen, WinHttpOpenRequest,
    WinHttpQueryHeaders, WinHttpReadData, WinHttpReceiveResponse, WinHttpSendRequest,
    WinHttpSetOption, WinHttpSetStatusCallback, WinHttpSetTimeouts,
};

use super::client::{HttpError, TransportConfig, TransportRequest, TransportResponse};
use super::winhttp_ws::{HINTERNET, WinHttpHandle, to_wide, winhttp_last_error};

const BODY_CHANNEL_CAP: usize = 32;
const READ_CHUNK_SIZE: usize = 16 * 1024;

#[derive(Clone)]
pub(super) struct PlatformTransport {
    session: Arc<WinHttpHandle>,
    cfg: TransportConfig,
}

impl PlatformTransport {
    #[expect(
        clippy::disallowed_methods,
        reason = "the single sanctioned builder for WinHTTP sessions"
    )]
    #[expect(
        unsafe_code,
        reason = "WinHttpOpen creates the OS-native WinHTTP session handle."
    )]
    pub(super) fn new(cfg: TransportConfig) -> Result<Self, HttpError> {
        let ua = to_wide(super::USER_AGENT);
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
        let session = Arc::new(WinHttpHandle::new(raw)?);
        Ok(Self { session, cfg })
    }

    pub(super) async fn send(&self, req: TransportRequest) -> Result<TransportResponse, HttpError> {
        let session = Arc::clone(&self.session);
        let cfg = self.cfg.clone();
        let (resp_tx, resp_rx) = oneshot::channel();
        tokio::task::spawn_blocking(move || {
            execute_winhttp_blocking(&session, &cfg, &req, resp_tx);
        });
        resp_rx
            .await
            .map_err(|_| HttpError::msg("winhttp_response_dropped"))?
    }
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
    handle: HINTERNET,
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

fn execute_winhttp_blocking(
    session: &WinHttpHandle,
    cfg: &TransportConfig,
    req: &TransportRequest,
    resp_tx: oneshot::Sender<Result<TransportResponse, HttpError>>,
) {
    let (body_tx, body_rx) = mpsc::channel(BODY_CHANNEL_CAP);
    match open_and_send_winhttp(session, cfg, req) {
        Ok((_conn, request, status, headers)) => {
            let resp = TransportResponse {
                status,
                headers,
                body: body_rx,
                unpause: None,
            };
            if resp_tx.send(Ok(resp)).is_err() {
                return;
            }
            stream_winhttp_body(&request, &body_tx);
        }
        Err(err) => {
            if resp_tx.send(Err(err)).is_err() {
                tracing::trace!("winhttp error dropped after receiver closed");
            }
        }
    }
}

#[expect(
    unsafe_code,
    reason = "Calls WinHTTP C APIs with NUL-terminated UTF-16 strings and RAII handles."
)]
fn open_and_send_winhttp(
    session: &WinHttpHandle,
    cfg: &TransportConfig,
    req: &TransportRequest,
) -> Result<(WinHttpHandle, WinHttpHandle, StatusCode, HeaderMap), HttpError> {
    let orig_host = req
        .url
        .host_str()
        .ok_or_else(|| HttpError::msg("missing_host"))?;
    let port = req.url.port_or_known_default().unwrap_or(80);
    let is_https = req.url.scheme().eq_ignore_ascii_case("https");
    let connect_host =
        if !is_https && let Some(first) = req.resolved_addrs.as_ref().and_then(|v| v.first()) {
            first.ip().to_string()
        } else {
            orig_host.trim_matches(['[', ']']).to_owned()
        };
    let host_w = to_wide(&connect_host);
    // SAFETY: `session` is valid and `host_w` is NUL-terminated UTF-16.
    let conn =
        WinHttpHandle::new(unsafe { WinHttpConnect(session.raw(), host_w.as_ptr(), port, 0) })?;
    let path_q = match req.url.query() {
        Some(q) => format!("{}?{q}", req.url.path()),
        None => req.url.path().to_owned(),
    };
    let method_w = to_wide(req.method.as_str());
    let path_w = to_wide(&path_q);
    let flags = if is_https { WINHTTP_FLAG_SECURE } else { 0 };
    // SAFETY: `conn` is valid; `method_w` and `path_w` are NUL-terminated UTF-16.
    let request = WinHttpHandle::new(unsafe {
        WinHttpOpenRequest(
            conn.raw(),
            method_w.as_ptr(),
            path_w.as_ptr(),
            ptr::null(),
            ptr::null(),
            ptr::null(),
            flags,
        )
    })?;
    configure_winhttp_request(&request, cfg, req, orig_host, connect_host != orig_host)?;
    send_and_receive_winhttp(&request, req, orig_host)?;
    let status = query_winhttp_status(&request)?;
    let headers = query_winhttp_headers(&request)?;
    Ok((conn, request, status, headers))
}

#[expect(
    unsafe_code,
    reason = "Executes WinHttpSendRequest/WinHttpReceiveResponse with SSRF status callback."
)]
fn send_and_receive_winhttp(
    request: &WinHttpHandle,
    req: &TransportRequest,
    orig_host: &str,
) -> Result<(), HttpError> {
    let ssrf_ctx = Box::new(SsrfCallbackCtx {
        require_public_ip: req.require_public_ip && !is_loopback_literal(orig_host),
        blocked: AtomicBool::new(false),
    });
    if ssrf_ctx.require_public_ip {
        // SAFETY: `ssrf_ctx` stays alive until callback is cleared below.
        unsafe {
            WinHttpSetStatusCallback(
                request.raw(),
                Some(ssrf_status_callback),
                WINHTTP_CALLBACK_STATUS_CONNECTED_TO_SERVER,
                0,
            );
        }
    }
    let body_ptr = if req.body.is_empty() {
        ptr::null()
    } else {
        req.body.as_ptr().cast::<c_void>()
    };
    let body_len = u32::try_from(req.body.len()).map_err(|_| HttpError::msg("body_too_large"))?;
    let ctx_addr = if ssrf_ctx.require_public_ip {
        (&raw const *ssrf_ctx) as usize
    } else {
        0
    };
    // SAFETY: `request` and `body_ptr` (for `body_len` bytes) are valid for the synchronous call.
    let sent = unsafe {
        WinHttpSendRequest(
            request.raw(),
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
    // SAFETY: `request` completed `WinHttpSendRequest`.
    let recv_ok = unsafe { WinHttpReceiveResponse(request.raw(), ptr::null_mut()) };
    if ssrf_ctx.require_public_ip {
        // SAFETY: Clear callback before `ssrf_ctx` drops.
        unsafe {
            WinHttpSetStatusCallback(request.raw(), None, 0, 0);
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

fn is_loopback_literal(host: &str) -> bool {
    host.trim_matches(['[', ']'])
        .parse::<IpAddr>()
        .is_ok_and(|ip| ip.is_loopback())
}

#[expect(
    unsafe_code,
    reason = "Configures WinHTTP disable-redirects, timeouts, proxy, and request headers."
)]
fn configure_winhttp_request(
    request: &WinHttpHandle,
    cfg: &TransportConfig,
    req: &TransportRequest,
    orig_host: &str,
    override_host_header: bool,
) -> Result<(), HttpError> {
    let mut disable_redir: u32 = WINHTTP_DISABLE_REDIRECTS;
    let connect_ms = i32::try_from(cfg.connect_timeout.as_millis()).unwrap_or(15_000);
    let read_ms = req
        .read_timeout
        .map_or(0, |d| i32::try_from(d.as_millis()).unwrap_or(60_000));
    // SAFETY: `request` is valid; option pointers match WinHTTP expected sizes.
    unsafe {
        WinHttpSetOption(
            request.raw(),
            WINHTTP_OPTION_DISABLE_FEATURE,
            (&raw mut disable_redir).cast(),
            u32::try_from(size_of::<u32>()).unwrap_or(4),
        );
        WinHttpSetTimeouts(request.raw(), connect_ms, connect_ms, connect_ms, read_ms);
    }
    if let Some(proxy) = &req.proxy {
        let proxy_str = to_wide(&format!("{}:{}", proxy.host, proxy.port));
        let mut info = WINHTTP_PROXY_INFO {
            dwAccessType: WINHTTP_ACCESS_TYPE_NAMED_PROXY,
            lpszProxy: proxy_str.as_ptr().cast_mut(),
            lpszProxyBypass: ptr::null_mut(),
        };
        // SAFETY: `info` and `proxy_str` are valid for the synchronous `WinHttpSetOption` call.
        unsafe {
            WinHttpSetOption(
                request.raw(),
                WINHTTP_OPTION_PROXY,
                (&raw mut info).cast(),
                u32::try_from(size_of::<WINHTTP_PROXY_INFO>()).unwrap_or(24),
            );
        }
    }
    let mut hdr_block = String::new();
    if override_host_header && !req.headers.contains_key(HOST) {
        hdr_block.push_str(&format!("Host: {orig_host}\r\n"));
    }
    if let Some(auth) = req.proxy.as_ref().and_then(|p| p.basic_auth.as_deref())
        && !req.headers.contains_key(PROXY_AUTHORIZATION)
    {
        hdr_block.push_str(&format!("Proxy-Authorization: {auth}\r\n"));
    }
    for (name, val) in &req.headers {
        let v = val
            .to_str()
            .map_err(|_| HttpError::msg("invalid_header_val"))?;
        hdr_block.push_str(&format!("{name}: {v}\r\n"));
    }
    if !hdr_block.is_empty() {
        let w = to_wide(&hdr_block);
        // SAFETY: `w` is NUL-terminated UTF-16 and `request` is valid.
        let ok = unsafe {
            WinHttpAddRequestHeaders(request.raw(), w.as_ptr(), u32::MAX, WINHTTP_ADDREQ_FLAG_ADD)
        };
        if ok == 0 {
            return Err(winhttp_last_error("winhttp_add_headers_failed"));
        }
    }
    Ok(())
}

#[expect(
    unsafe_code,
    reason = "Queries the numeric HTTP status code from a received WinHTTP response."
)]
fn query_winhttp_status(request: &WinHttpHandle) -> Result<StatusCode, HttpError> {
    let mut code: u32 = 0;
    let mut size: u32 = u32::try_from(size_of::<u32>()).unwrap_or(4);
    // SAFETY: `code` is a valid u32 buffer matching `size`.
    let ok = unsafe {
        WinHttpQueryHeaders(
            request.raw(),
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
    let u16_code = u16::try_from(code).map_err(|_| HttpError::msg("invalid_status_code"))?;
    StatusCode::from_u16(u16_code).map_err(|_| HttpError::msg("invalid_status_code"))
}

#[expect(
    unsafe_code,
    reason = "Queries raw CRLF response headers from a received WinHTTP response."
)]
fn query_winhttp_headers(request: &WinHttpHandle) -> Result<HeaderMap, HttpError> {
    let mut byte_len: u32 = 0;
    // SAFETY: First call with null buffer queries required byte length.
    unsafe {
        WinHttpQueryHeaders(
            request.raw(),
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
            request.raw(),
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
    let raw = String::from_utf16_lossy(buf.get(..units).unwrap_or(&[]));
    let mut map = HeaderMap::new();
    for line in raw.split("\r\n").skip(1) {
        if let Some((k, v)) = line.split_once(':')
            && let Ok(name) = HeaderName::from_bytes(k.trim().as_bytes())
            && let Ok(val) = HeaderValue::from_str(v.trim())
        {
            map.append(name, val);
        }
    }
    Ok(map)
}

#[expect(
    unsafe_code,
    reason = "Streams response body chunks via WinHttpReadData into a bounded buffer."
)]
fn stream_winhttp_body(request: &WinHttpHandle, body_tx: &mpsc::Sender<Result<Bytes, HttpError>>) {
    let mut buf = vec![0_u8; READ_CHUNK_SIZE];
    loop {
        let mut read: u32 = 0;
        let cap = u32::try_from(buf.len()).unwrap_or(16_384);
        // SAFETY: `buf` is writable for `cap` bytes and `request` is valid.
        let ok =
            unsafe { WinHttpReadData(request.raw(), buf.as_mut_ptr().cast(), cap, &raw mut read) };
        if ok == 0 {
            if body_tx
                .blocking_send(Err(winhttp_last_error("winhttp_read_failed")))
                .is_err()
            {
                tracing::trace!("winhttp read error dropped after receiver closed");
            }
            return;
        }
        if read == 0 {
            return;
        }
        let n = usize::try_from(read).unwrap_or(0).min(buf.len());
        let chunk = Bytes::copy_from_slice(buf.get(..n).unwrap_or(&[]));
        if body_tx.blocking_send(Ok(chunk)).is_err() {
            return;
        }
    }
}
