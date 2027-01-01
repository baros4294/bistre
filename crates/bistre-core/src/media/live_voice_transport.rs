//! Unified WebSocket frame transport trait and platform-specific connectors for Live Voice
//! (RFC 6455 split streams and `WinHTTP`).

use std::future::Future;
use std::pin::Pin;
use std::time::Duration;

use bistre_protocol::BistreResult;
use tokio::sync::mpsc;
use tokio::task::AbortHandle;

use super::live_voice_ws::WsReaderMsg;
#[cfg(any(not(windows), feature = "desktop-host"))]
use super::live_voice_ws::{
    LiveByteReader, LiveByteStream, LiveByteWriter, run_ws_reader, write_ws_frame, ws_handshake,
};
#[cfg(any(not(windows), feature = "desktop-host"))]
use super::live_voice_ws_codec::WS_CLOSE_NORMAL_PAYLOAD;
use crate::voice::LiveTarget;

/// Upper bound for TCP connect, TLS handshake, and `WebSocket` HTTP upgrade.
pub(super) const LIVE_CONNECT_TIMEOUT: Duration = Duration::from_secs(15);

/// Boxed future returned by [`LiveFrameTransport`] outbound frame operations.
pub(crate) type TransportFut<'a> = Pin<Box<dyn Future<Output = BistreResult<()>> + Send + 'a>>;

/// Unified WebSocket frame transport shared by RFC 6455 split streams and `WinHTTP`.
pub(crate) trait LiveFrameTransport: Send {
    fn spawn_reader(&mut self, tx: mpsc::Sender<WsReaderMsg>) -> Option<AbortHandle>;
    fn send_text(&mut self, text: String) -> TransportFut<'_>;
    fn send_pong(&mut self, payload: Vec<u8>) -> TransportFut<'_>;
    fn send_close(&mut self) -> TransportFut<'_>;
}

#[cfg(any(not(windows), feature = "desktop-host"))]
struct Rfc6455Transport {
    reader: Option<LiveByteReader>,
    writer: LiveByteWriter,
}

#[cfg(any(not(windows), feature = "desktop-host"))]
impl LiveFrameTransport for Rfc6455Transport {
    fn spawn_reader(&mut self, tx: mpsc::Sender<WsReaderMsg>) -> Option<AbortHandle> {
        let reader = self.reader.take()?;
        Some(crate::task_spawn::spawn_erased(run_ws_reader(reader, tx)).abort_handle())
    }

    fn send_text(&mut self, text: String) -> TransportFut<'_> {
        Box::pin(async move { write_ws_frame(&mut self.writer, 0x1, text.as_bytes()).await })
    }

    fn send_pong(&mut self, payload: Vec<u8>) -> TransportFut<'_> {
        Box::pin(async move { write_ws_frame(&mut self.writer, 0xA, &payload).await })
    }

    fn send_close(&mut self) -> TransportFut<'_> {
        Box::pin(
            async move { write_ws_frame(&mut self.writer, 0x8, &WS_CLOSE_NORMAL_PAYLOAD).await },
        )
    }
}

#[cfg(windows)]
impl LiveFrameTransport for bistre_platform::http_clients::WinHttpWsSession {
    fn spawn_reader(&mut self, tx: mpsc::Sender<WsReaderMsg>) -> Option<tokio::task::AbortHandle> {
        Some(Self::spawn_reader(self, tx, crate::voice::MAX_WS_FRAME_BYTES).abort_handle())
    }

    fn send_text(&mut self, text: String) -> TransportFut<'_> {
        Box::pin(Self::send_text(self, text))
    }

    /// `WinHTTP` answers WebSocket Ping frames natively inside `WinHttpWebSocketReceive`.
    fn send_pong(&mut self, _payload: Vec<u8>) -> TransportFut<'_> {
        Box::pin(std::future::ready(Ok(())))
    }

    fn send_close(&mut self) -> TransportFut<'_> {
        Box::pin(Self::send_close(self))
    }
}

#[cfg(all(windows, not(feature = "desktop-host")))]
pub(super) async fn connect_transport(
    target: &LiveTarget,
) -> BistreResult<Box<dyn LiveFrameTransport>> {
    if target.is_tls {
        let ws = bistre_platform::http_clients::connect_winhttp_ws(
            &target.host,
            target.port,
            &target.path_and_query,
            &target.headers,
            LIVE_CONNECT_TIMEOUT,
        )
        .await?;
        return Ok(Box::new(ws));
    }
    Err(crate::tool_spill::err_invalid(
        "live_insecure_ws_unsupported",
    ))
}

#[cfg(any(not(windows), feature = "desktop-host"))]
pub(super) async fn connect_transport(
    target: &LiveTarget,
) -> BistreResult<Box<dyn LiveFrameTransport>> {
    let mut stream: LiveByteStream = if target.is_tls {
        #[cfg(windows)]
        {
            let ws = bistre_platform::http_clients::connect_winhttp_ws(
                &target.host,
                target.port,
                &target.path_and_query,
                &target.headers,
                LIVE_CONNECT_TIMEOUT,
            )
            .await?;
            return Ok(Box::new(ws));
        }
        #[cfg(target_os = "android")]
        {
            let (in_rx, out_tx) = bistre_platform::http_clients::connect_tls_channels(
                &target.host,
                target.port,
                LIVE_CONNECT_TIMEOUT,
            )
            .await?;
            LiveByteStream::from_channels(in_rx, out_tx)
        }
        #[cfg(all(not(windows), not(target_os = "android")))]
        {
            LiveByteStream::from_async_io(
                bistre_platform::http_clients::connect_tls_stream(
                    &target.host,
                    target.port,
                    LIVE_CONNECT_TIMEOUT,
                )
                .await?,
            )
        }
    } else {
        #[cfg(feature = "desktop-host")]
        {
            let tcp = tokio::time::timeout(
                LIVE_CONNECT_TIMEOUT,
                tokio::net::TcpStream::connect((target.host.as_str(), target.port)),
            )
            .await
            .map_err(|_| crate::tool_spill::err_provider("live_tcp_timeout"))?
            .map_err(|_| crate::tool_spill::err_provider("live_tcp"))?;
            LiveByteStream::from_async_io(tcp)
        }
        #[cfg(not(feature = "desktop-host"))]
        {
            return Err(crate::tool_spill::err_invalid(
                "live_insecure_ws_unsupported",
            ));
        }
    };
    tokio::time::timeout(
        LIVE_CONNECT_TIMEOUT,
        ws_handshake(
            &mut stream,
            &target.host,
            &target.path_and_query,
            &target.headers,
        ),
    )
    .await
    .map_err(|_| crate::tool_spill::err_provider("ws_handshake_timeout"))??;
    let (reader, writer) = stream.into_split();
    Ok(Box::new(Rfc6455Transport {
        reader: Some(reader),
        writer,
    }))
}
