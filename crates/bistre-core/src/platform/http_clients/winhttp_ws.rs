//! Windows OS-native `wss://` WebSocket transport backed by `WinHttpWebSocketCompleteUpgrade`.

use std::sync::Arc;
use std::time::Duration;

use bistre_protocol::BistreResult;
use tokio::sync::mpsc;

use crate::media::live_voice_ws::WsReaderMsg;
use crate::voice::{LiveTarget, MAX_WS_FRAME_BYTES};

use super::winhttp_ffi::{
    WINHTTP_WEB_SOCKET_BINARY_FRAGMENT_BUFFER_TYPE, WINHTTP_WEB_SOCKET_BINARY_MESSAGE_BUFFER_TYPE,
    WINHTTP_WEB_SOCKET_CLOSE_BUFFER_TYPE, WINHTTP_WEB_SOCKET_UTF8_FRAGMENT_BUFFER_TYPE,
    WINHTTP_WS_UTF8_MESSAGE, WinHttpHandle, add_request_headers, complete_ws_upgrade, connect,
    open_request, open_session, prepare_ws_upgrade, query_status_code, send_and_receive,
    ws_close_normal, ws_receive, ws_send_utf8,
};

const WS_RECV_CHUNK: usize = 16 * 1024;

/// Active `WinHTTP` WebSocket handle for `wss://` live voice sessions on Windows.
pub(crate) struct WinHttpWsSession {
    _session: WinHttpHandle,
    _conn: WinHttpHandle,
    ws: Arc<WinHttpHandle>,
}

impl WinHttpWsSession {
    /// Sends a UTF-8 text WebSocket message via `WinHttpWebSocketSend`.
    pub(crate) async fn send_text(&self, text: String) -> BistreResult<()> {
        let ws = Arc::clone(&self.ws);
        crate::task_spawn::spawn_blocking_erased(move || send_ws_message(&ws, text.as_bytes()))
            .await
            .map_err(|_| crate::tool_spill::err_provider("ws_write_join"))?
    }

    /// Sends a WebSocket close frame via `WinHttpWebSocketClose`.
    pub(crate) async fn send_close(&self) -> BistreResult<()> {
        let ws = Arc::clone(&self.ws);
        crate::task_spawn::spawn_blocking_erased(move || ws_close_normal(&ws))
            .await
            .map_err(|_| crate::tool_spill::err_provider("ws_close_join"))
    }

    /// Spawns a blocking reader loop forwarding `WinHTTP` WebSocket frames to `tx`.
    pub(crate) fn spawn_reader(
        &self,
        tx: mpsc::Sender<WsReaderMsg>,
    ) -> crate::task_spawn::ErasedJoinHandle<()> {
        let ws = Arc::clone(&self.ws);
        crate::task_spawn::spawn_blocking_erased(move || run_winhttp_ws_reader(&ws, &tx))
    }
}

impl crate::media::live_voice::LiveFrameTransport for WinHttpWsSession {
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
        crate::task_spawn::spawn_blocking_erased(move || {
            connect_winhttp_ws_blocking(&host, port, &path, &headers, timeout)
        }),
    )
    .await
    .map_err(|_| crate::tool_spill::err_provider("ws_handshake_timeout"))?
    .map_err(|_| crate::tool_spill::err_provider("live_tls"))?
}

fn connect_winhttp_ws_blocking(
    host: &str,
    port: u16,
    path_and_query: &str,
    headers: &[(String, String)],
    timeout: Duration,
) -> BistreResult<WinHttpWsSession> {
    let session = open_session(super::USER_AGENT)
        .map_err(|_| crate::tool_spill::err_internal("live_tls_config"))?;
    let conn =
        connect(&session, host, port).map_err(|_| crate::tool_spill::err_provider("live_tcp"))?;
    let request = open_request(&conn, "GET", path_and_query, true)
        .map_err(|_| crate::tool_spill::err_provider("live_tls"))?;
    let ws = upgrade_ws_request(&request, headers, timeout)?;
    Ok(WinHttpWsSession {
        _session: session,
        _conn: conn,
        ws: Arc::new(ws),
    })
}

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
    send_and_receive(request, &[], false)
        .map_err(|_| crate::tool_spill::err_provider("live_tls"))?;
    let status =
        query_status_code(request).map_err(|_| crate::tool_spill::err_provider("live_tls"))?;
    if status != 101 {
        return Err(crate::tool_spill::err_provider(format!("ws_http_{status}")));
    }
    complete_ws_upgrade(request).map_err(|_| crate::tool_spill::err_provider("ws_upgrade_failed"))
}

fn send_ws_message(ws: &WinHttpHandle, payload: &[u8]) -> BistreResult<()> {
    if u32::try_from(payload.len()).is_err() {
        return Err(crate::tool_spill::err_invalid("ws_frame_too_large"));
    }
    ws_send_utf8(ws, payload).map_err(|_| crate::tool_spill::err_provider("ws_write"))
}

fn run_winhttp_ws_reader(ws: &WinHttpHandle, tx: &mpsc::Sender<WsReaderMsg>) {
    let mut chunk = vec![0_u8; WS_RECV_CHUNK];
    let mut assembled = Vec::new();
    loop {
        let Ok((n, buf_type)) = ws_receive(ws, &mut chunk) else {
            if tx
                .blocking_send(Err(crate::tool_spill::err_provider("ws_read")))
                .is_err()
            {
                tracing::trace!("winhttp ws reader error send dropped");
            }
            return;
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
