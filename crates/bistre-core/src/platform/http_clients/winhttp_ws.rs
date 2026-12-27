//! Windows OS-native `wss://` WebSocket transport backed by `WinHttpWebSocketCompleteUpgrade`.

use std::ffi::c_void;
use std::ptr;
use std::sync::Arc;
use std::time::Duration;

use bistre_protocol::BistreResult;
use tokio::sync::mpsc;
use windows_sys::Win32::Foundation::GetLastError;
use windows_sys::Win32::Networking::WinHttp::{
    WINHTTP_ACCESS_TYPE_NO_PROXY, WINHTTP_ADDREQ_FLAG_ADD, WINHTTP_FLAG_SECURE,
    WINHTTP_OPTION_UPGRADE_TO_WEB_SOCKET, WINHTTP_QUERY_FLAG_NUMBER, WINHTTP_QUERY_STATUS_CODE,
    WINHTTP_WEB_SOCKET_BINARY_FRAGMENT_BUFFER_TYPE, WINHTTP_WEB_SOCKET_BINARY_MESSAGE_BUFFER_TYPE,
    WINHTTP_WEB_SOCKET_CLOSE_BUFFER_TYPE, WINHTTP_WEB_SOCKET_UTF8_FRAGMENT_BUFFER_TYPE,
    WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE, WinHttpAddRequestHeaders, WinHttpCloseHandle,
    WinHttpConnect, WinHttpOpen, WinHttpOpenRequest, WinHttpQueryHeaders, WinHttpReceiveResponse,
    WinHttpSendRequest, WinHttpSetOption, WinHttpSetTimeouts, WinHttpWebSocketClose,
    WinHttpWebSocketCompleteUpgrade, WinHttpWebSocketReceive, WinHttpWebSocketSend,
};

use crate::media::live_voice_ws::WsReaderMsg;
use crate::voice::{LiveTarget, MAX_WS_FRAME_BYTES};

use super::client::HttpError;

pub(super) type HINTERNET = *mut c_void;
const WS_RECV_CHUNK: usize = 16 * 1024;
const ERROR_WINHTTP_TIMEOUT: u32 = 12_002;
const WINHTTP_WS_NORMAL_CLOSE: u16 = 1000;

pub(super) fn to_wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

pub(super) struct WinHttpHandle(HINTERNET);

#[expect(
    unsafe_code,
    reason = "WinHTTP session handles are thread-safe for concurrent WinHttpConnect calls."
)]
// SAFETY: WinHTTP handles are safe to transfer across threads and closed once on Drop.
unsafe impl Send for WinHttpHandle {}
#[expect(
    unsafe_code,
    reason = "WinHTTP session handles are thread-safe for concurrent WinHttpConnect calls."
)]
// SAFETY: WinHTTP session handles support concurrent WinHttpConnect calls from multiple threads.
unsafe impl Sync for WinHttpHandle {}

impl WinHttpHandle {
    pub(super) fn new(raw: HINTERNET) -> Result<Self, HttpError> {
        if raw.is_null() {
            return Err(winhttp_last_error("winhttp_handle_null"));
        }
        Ok(Self(raw))
    }

    pub(super) const fn raw(&self) -> HINTERNET {
        self.0
    }
}

impl Drop for WinHttpHandle {
    fn drop(&mut self) {
        if !self.0.is_null() {
            #[expect(
                unsafe_code,
                reason = "WinHttpCloseHandle releases the owned WinHTTP handle on drop."
            )]
            // SAFETY: `self.0` is a valid WinHTTP handle owned exclusively by this wrapper.
            unsafe {
                WinHttpCloseHandle(self.0);
            }
            self.0 = ptr::null_mut();
        }
    }
}

pub(super) fn winhttp_last_error(context: &str) -> HttpError {
    #[expect(
        unsafe_code,
        reason = "GetLastError reads the thread-local Win32 error code."
    )]
    // SAFETY: `GetLastError` has no preconditions.
    let code = unsafe { GetLastError() };
    if code == ERROR_WINHTTP_TIMEOUT {
        return HttpError::timeout("winhttp_timeout");
    }
    HttpError::msg(format!("{context}:{code}"))
}

/// Active WinHTTP WebSocket handle for `wss://` live voice sessions on Windows.
pub(crate) struct WinHttpWsSession {
    _session: WinHttpHandle,
    _conn: WinHttpHandle,
    ws: Arc<WinHttpHandle>,
}

impl WinHttpWsSession {
    /// Sends a UTF-8 text WebSocket message via `WinHttpWebSocketSend`.
    pub(crate) async fn send_text(&self, text: String) -> BistreResult<()> {
        let ws = Arc::clone(&self.ws);
        tokio::task::spawn_blocking(move || send_ws_message(&ws, text.as_bytes()))
            .await
            .map_err(|_| crate::tool_spill::err_provider("ws_write_join"))?
    }

    /// Sends a WebSocket close frame via `WinHttpWebSocketClose`.
    pub(crate) async fn send_close(&self) -> BistreResult<()> {
        let ws = Arc::clone(&self.ws);
        tokio::task::spawn_blocking(move || {
            #[expect(
                unsafe_code,
                reason = "WinHttpWebSocketClose sends a normal close frame on the owned handle."
            )]
            // SAFETY: `ws` is a valid WinHTTP WebSocket handle.
            let _rc = unsafe {
                WinHttpWebSocketClose(ws.raw(), WINHTTP_WS_NORMAL_CLOSE, ptr::null_mut(), 0)
            };
        })
        .await
        .map_err(|_| crate::tool_spill::err_provider("ws_close_join"))
    }

    /// Spawns a blocking reader loop forwarding WinHTTP WebSocket frames to `tx`.
    pub(crate) fn spawn_reader(
        &self,
        tx: mpsc::Sender<WsReaderMsg>,
    ) -> tokio::task::JoinHandle<()> {
        let ws = Arc::clone(&self.ws);
        tokio::task::spawn_blocking(move || run_winhttp_ws_reader(&ws, &tx))
    }
}

/// Opens a TLS-verified `wss://` WebSocket connection using `WinHttpWebSocketCompleteUpgrade`.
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
        tokio::task::spawn_blocking(move || {
            connect_winhttp_ws_blocking(&host, port, &path, &headers, timeout)
        }),
    )
    .await
    .map_err(|_| crate::tool_spill::err_provider("ws_handshake_timeout"))?
    .map_err(|_| crate::tool_spill::err_provider("live_tls"))?
}

#[expect(
    clippy::disallowed_methods,
    reason = "the single sanctioned WinHTTP WebSocket session builder"
)]
#[expect(
    unsafe_code,
    reason = "Performs WinHTTP TLS handshake and WebSocket HTTP/1.1 upgrade."
)]
fn connect_winhttp_ws_blocking(
    host: &str,
    port: u16,
    path_and_query: &str,
    headers: &[(String, String)],
    timeout: Duration,
) -> BistreResult<WinHttpWsSession> {
    let ua = to_wide(super::USER_AGENT);
    // SAFETY: `ua` is NUL-terminated UTF-16.
    let session = WinHttpHandle::new(unsafe {
        WinHttpOpen(
            ua.as_ptr(),
            WINHTTP_ACCESS_TYPE_NO_PROXY,
            ptr::null(),
            ptr::null(),
            0,
        )
    })
    .map_err(|_| crate::tool_spill::err_internal("live_tls_config"))?;
    let host_w = to_wide(host);
    // SAFETY: `session` is valid and `host_w` is NUL-terminated UTF-16.
    let conn =
        WinHttpHandle::new(unsafe { WinHttpConnect(session.raw(), host_w.as_ptr(), port, 0) })
            .map_err(|_| crate::tool_spill::err_provider("live_tcp"))?;
    let get_w = to_wide("GET");
    let path_w = to_wide(path_and_query);
    // SAFETY: `conn` is valid and wide strings are NUL-terminated.
    let request = WinHttpHandle::new(unsafe {
        WinHttpOpenRequest(
            conn.raw(),
            get_w.as_ptr(),
            path_w.as_ptr(),
            ptr::null(),
            ptr::null(),
            ptr::null(),
            WINHTTP_FLAG_SECURE,
        )
    })
    .map_err(|_| crate::tool_spill::err_provider("live_tls"))?;
    let ws = complete_ws_upgrade(&request, headers, timeout)?;
    Ok(WinHttpWsSession {
        _session: session,
        _conn: conn,
        ws: Arc::new(ws),
    })
}

#[expect(
    unsafe_code,
    reason = "Configures WebSocket upgrade option, headers, and completes WinHTTP upgrade."
)]
fn complete_ws_upgrade(
    request: &WinHttpHandle,
    headers: &[(String, String)],
    timeout: Duration,
) -> BistreResult<WinHttpHandle> {
    let ms = i32::try_from(timeout.as_millis()).unwrap_or(15_000);
    // SAFETY: `request` is valid; `WINHTTP_OPTION_UPGRADE_TO_WEB_SOCKET` takes null/0.
    unsafe {
        WinHttpSetTimeouts(request.raw(), ms, ms, ms, 0);
        WinHttpSetOption(
            request.raw(),
            WINHTTP_OPTION_UPGRADE_TO_WEB_SOCKET,
            ptr::null(),
            0,
        );
    }
    let mut hdrs = String::new();
    for (k, v) in headers {
        hdrs.push_str(&format!("{k}: {v}\r\n"));
    }
    if !hdrs.is_empty() {
        let w = to_wide(&hdrs);
        // SAFETY: `w` is NUL-terminated UTF-16.
        unsafe {
            WinHttpAddRequestHeaders(request.raw(), w.as_ptr(), u32::MAX, WINHTTP_ADDREQ_FLAG_ADD);
        }
    }
    // SAFETY: Synchronous WebSocket upgrade handshake.
    let sent =
        unsafe { WinHttpSendRequest(request.raw(), ptr::null(), 0, ptr::null_mut(), 0, 0, 0) };
    if sent == 0 {
        return Err(crate::tool_spill::err_provider("live_tls"));
    }
    // SAFETY: `request` completed `WinHttpSendRequest`.
    let recv = unsafe { WinHttpReceiveResponse(request.raw(), ptr::null_mut()) };
    if recv == 0 {
        return Err(crate::tool_spill::err_provider("live_tls"));
    }
    let mut status: u32 = 0;
    let mut sz: u32 = u32::try_from(size_of::<u32>()).unwrap_or(4);
    // SAFETY: Queries HTTP status code into `status`.
    unsafe {
        WinHttpQueryHeaders(
            request.raw(),
            WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
            ptr::null(),
            (&raw mut status).cast(),
            &raw mut sz,
            ptr::null_mut(),
        );
    }
    if status != 101 {
        return Err(crate::tool_spill::err_provider(format!("ws_http_{status}")));
    }
    // SAFETY: Upgrades the HTTP 101 request handle into a WinHTTP WebSocket handle.
    WinHttpHandle::new(unsafe { WinHttpWebSocketCompleteUpgrade(request.raw(), 0) })
        .map_err(|_| crate::tool_spill::err_provider("ws_upgrade_failed"))
}

#[expect(
    unsafe_code,
    reason = "Calls WinHttpWebSocketSend with a valid UTF-8 byte slice."
)]
fn send_ws_message(ws: &WinHttpHandle, payload: &[u8]) -> BistreResult<()> {
    let len = u32::try_from(payload.len())
        .map_err(|_| crate::tool_spill::err_invalid("ws_frame_too_large"))?;
    // SAFETY: `payload` is readable for `len` bytes and `ws` is a valid WebSocket handle.
    let rc = unsafe {
        WinHttpWebSocketSend(
            ws.raw(),
            WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE,
            payload.as_ptr().cast::<c_void>().cast_mut(),
            len,
        )
    };
    if rc != 0 {
        return Err(crate::tool_spill::err_provider("ws_write"));
    }
    Ok(())
}

#[expect(
    unsafe_code,
    reason = "Reads WebSocket frames via WinHttpWebSocketReceive into a bounded buffer."
)]
fn run_winhttp_ws_reader(ws: &WinHttpHandle, tx: &mpsc::Sender<WsReaderMsg>) {
    let mut chunk = vec![0_u8; WS_RECV_CHUNK];
    let mut assembled = Vec::new();
    loop {
        let mut bytes_read: u32 = 0;
        let mut buf_type: i32 = 0;
        let cap = u32::try_from(chunk.len()).unwrap_or(16_384);
        // SAFETY: `chunk` is writable for `cap` bytes and `ws` is valid.
        let rc = unsafe {
            WinHttpWebSocketReceive(
                ws.raw(),
                chunk.as_mut_ptr().cast(),
                cap,
                &raw mut bytes_read,
                &raw mut buf_type,
            )
        };
        if rc != 0 {
            if tx
                .blocking_send(Err(crate::tool_spill::err_provider("ws_read")))
                .is_err()
            {
                tracing::trace!("winhttp ws reader error send dropped");
            }
            return;
        }
        if buf_type == WINHTTP_WEB_SOCKET_CLOSE_BUFFER_TYPE {
            if tx.blocking_send(Ok(None)).is_err() {
                tracing::trace!("winhttp ws reader close send dropped");
            }
            return;
        }
        let n = usize::try_from(bytes_read).unwrap_or(0).min(chunk.len());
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
        let is_complete = buf_type == WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE
            || buf_type == WINHTTP_WEB_SOCKET_BINARY_MESSAGE_BUFFER_TYPE;
        let is_fragment = buf_type == WINHTTP_WEB_SOCKET_UTF8_FRAGMENT_BUFFER_TYPE
            || buf_type == WINHTTP_WEB_SOCKET_BINARY_FRAGMENT_BUFFER_TYPE;
        if is_complete {
            let opcode: u8 = if buf_type == WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE {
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
