//! RFC 6455 WebSocket byte stream, client upgrade handshake, and framed reader/writer tasks.

#[cfg(any(not(windows), feature = "desktop-host", test))]
use std::io;
#[cfg(any(not(windows), feature = "desktop-host", test))]
use std::time::Duration;

use bistre_protocol::BistreResult;
#[cfg(any(not(windows), feature = "desktop-host", test))]
use bistre_protocol::{BistreError, DiagnosticKey};
#[cfg(any(not(windows), feature = "desktop-host", test))]
use bytes::Bytes;
#[cfg(any(not(windows), feature = "desktop-host", test))]
use tokio::sync::mpsc;

#[cfg(any(not(windows), feature = "desktop-host", test))]
use super::live_voice_ws_codec::WsFrameDecoder;
#[cfg(test)]
use super::live_voice_ws_codec::sha1_digest;
#[cfg(any(not(windows), feature = "desktop-host", test))]
pub(crate) use super::live_voice_ws_codec::{
    compute_ws_accept, encode_masked_ws_frame, generate_ws_key,
};

/// Channel-backed async byte reader for RFC 6455 live voice streams (no `tokio/io-util`).
#[cfg(any(not(windows), feature = "desktop-host", test))]
pub(crate) struct LiveByteReader {
    rx: mpsc::Receiver<io::Result<Bytes>>,
    pending: Bytes,
}

/// Channel-backed async byte writer for RFC 6455 live voice streams (no `tokio/io-util`).
#[cfg(any(not(windows), feature = "desktop-host", test))]
pub(crate) struct LiveByteWriter {
    tx: mpsc::Sender<Bytes>,
}

/// Split-ready bidirectional byte stream for RFC 6455 live voice sessions.
#[cfg(any(not(windows), feature = "desktop-host", test))]
pub(crate) struct LiveByteStream {
    pub(crate) reader: LiveByteReader,
    pub(crate) writer: LiveByteWriter,
}

#[cfg(any(not(windows), feature = "desktop-host", test))]
impl LiveByteStream {
    pub(crate) fn from_channels(
        rx: mpsc::Receiver<io::Result<Bytes>>,
        tx: mpsc::Sender<Bytes>,
    ) -> Self {
        Self {
            reader: LiveByteReader {
                rx,
                pending: Bytes::new(),
            },
            writer: LiveByteWriter { tx },
        }
    }

    pub(crate) fn into_split(self) -> (LiveByteReader, LiveByteWriter) {
        (self.reader, self.writer)
    }

    /// Adapts a desktop `AsyncRead + AsyncWrite` stream onto bounded `LiveByteStream` channels.
    #[cfg(any(feature = "desktop-host", target_os = "linux"))]
    pub(crate) fn from_async_io<S>(stream: S) -> Self
    where
        S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
    {
        use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};

        let (mut rd, mut wr) = tokio::io::split(stream);
        let (in_tx, in_rx) = mpsc::channel::<io::Result<Bytes>>(32);
        let (out_tx, mut out_rx) = mpsc::channel::<Bytes>(32);
        drop(crate::task_spawn::spawn_erased(async move {
            let mut buf = vec![0_u8; 8 * 1024];
            loop {
                let read = tokio::select! {
                    () = in_tx.closed() => break,
                    res = rd.read(&mut buf) => res,
                };
                match read {
                    Ok(0) => break,
                    Ok(n) => {
                        let Some(slice) = buf.get(..n) else {
                            break;
                        };
                        if in_tx.send(Ok(Bytes::copy_from_slice(slice))).await.is_err() {
                            break;
                        }
                    }
                    Err(err) => {
                        if in_tx.send(Err(err)).await.is_err() {
                            tracing::trace!("live byte reader receiver dropped");
                        }
                        break;
                    }
                }
            }
        }));
        drop(crate::task_spawn::spawn_erased(async move {
            while let Some(chunk) = out_rx.recv().await {
                if let Err(err) = wr.write_all(&chunk).await {
                    tracing::debug!(%err, "live byte writer write failed");
                    break;
                }
                if let Err(err) = wr.flush().await {
                    tracing::debug!(%err, "live byte writer flush failed");
                    break;
                }
            }
            if let Err(err) = wr.shutdown().await {
                tracing::trace!(%err, "live byte writer shutdown error");
            }
        }));
        Self::from_channels(in_rx, out_tx)
    }
}

#[cfg(any(not(windows), feature = "desktop-host", test))]
impl LiveByteReader {
    #[cfg(test)]
    pub(crate) fn from_bytes(bytes: Vec<u8>) -> Self {
        let (_tx, rx) = mpsc::channel(1);
        Self {
            rx,
            pending: Bytes::from(bytes),
        }
    }

    async fn fill_pending(&mut self) -> io::Result<bool> {
        while self.pending.is_empty() {
            match self.rx.recv().await {
                Some(Ok(bytes)) => self.pending = bytes,
                Some(Err(err)) => return Err(err),
                None => return Ok(false),
            }
        }
        Ok(true)
    }

    pub(crate) async fn read_byte(&mut self) -> io::Result<Option<u8>> {
        if !self.fill_pending().await? {
            return Ok(None);
        }
        Ok(self.pending.split_to(1).first().copied())
    }

    pub(crate) async fn read_exact(&mut self, mut dst: &mut [u8]) -> io::Result<()> {
        while !dst.is_empty() {
            if !self.fill_pending().await? {
                return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "ws_eof"));
            }
            let take = self.pending.len().min(dst.len());
            let head = self.pending.split_to(take);
            let (out_head, out_rest) = dst.split_at_mut(take);
            out_head.copy_from_slice(&head);
            dst = out_rest;
        }
        Ok(())
    }

    pub(crate) async fn read_exact_vec(&mut self, len: usize) -> io::Result<Vec<u8>> {
        let mut out = Vec::with_capacity(len.min(64 * 1024));
        let mut remaining = len;
        while remaining > 0 {
            if !self.fill_pending().await? {
                return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "ws_eof"));
            }
            let take = self.pending.len().min(remaining);
            let head = self.pending.split_to(take);
            out.extend_from_slice(&head);
            remaining -= take;
        }
        Ok(out)
    }
}

#[cfg(any(not(windows), feature = "desktop-host", test))]
impl LiveByteWriter {
    pub(crate) async fn write_all(&mut self, data: &[u8]) -> io::Result<()> {
        self.tx
            .send(Bytes::copy_from_slice(data))
            .await
            .map_err(|_| io::Error::new(io::ErrorKind::BrokenPipe, "ws_closed"))
    }
}

/// Upper bound on WebSocket handshake HTTP response headers (bytes).
#[cfg(any(not(windows), feature = "desktop-host", test))]
const MAX_WS_HANDSHAKE_HEADER_BYTES: usize = 16_384;
/// Maximum time allowed to write and flush one outbound WebSocket frame.
#[cfg(any(not(windows), feature = "desktop-host", test))]
pub(crate) const LIVE_WRITE_TIMEOUT: Duration = Duration::from_secs(10);

#[cfg(any(not(windows), feature = "desktop-host", test))]
fn has_crlf(s: &str) -> bool {
    s.bytes().any(|b| matches!(b, b'\r' | b'\n' | b'\0'))
}

/// Validates an RFC 6455 HTTP 101 Switching Protocols response header block against `ws_key`.
#[cfg(any(not(windows), feature = "desktop-host", test))]
pub(crate) fn validate_ws_handshake_response(header_str: &str, ws_key: &str) -> BistreResult<()> {
    let status_line = header_str.lines().next().unwrap_or("").trim();
    let status_code = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|s| match s.parse::<u16>() {
            Ok(code) => Some(code),
            Err(_) => None,
        });
    if status_code != Some(101) {
        let detail = match status_code {
            Some(code) => format!("ws_http_{code}"),
            None => "ws_rejected".to_owned(),
        };
        return Err(crate::tool_spill::err_provider(detail));
    }
    let mut upgrade_ok = false;
    let mut connection_ok = false;
    let mut accept_val: Option<&str> = None;
    for line in header_str.lines().skip(1) {
        let Some((name, val)) = line.split_once(':') else {
            continue;
        };
        let key = name.trim();
        let value = val.trim();
        if key.eq_ignore_ascii_case("upgrade") && value.eq_ignore_ascii_case("websocket") {
            upgrade_ok = true;
        } else if key.eq_ignore_ascii_case("connection")
            && value
                .split(',')
                .any(|tok| tok.trim().eq_ignore_ascii_case("upgrade"))
        {
            connection_ok = true;
        } else if key.eq_ignore_ascii_case("sec-websocket-accept") {
            accept_val = Some(value);
        }
    }
    let expected = compute_ws_accept(ws_key);
    if !upgrade_ok || !connection_ok || accept_val != Some(expected.as_str()) {
        return Err(crate::tool_spill::err_provider("ws_accept_mismatch"));
    }
    Ok(())
}

/// Performs an RFC 6455 client upgrade handshake and validates `Sec-WebSocket-Accept`.
#[cfg(any(not(windows), feature = "desktop-host", test))]
pub(crate) async fn ws_handshake(
    stream: &mut LiveByteStream,
    host: &str,
    path: &str,
    extra_headers: &[(String, String)],
) -> BistreResult<()> {
    if has_crlf(host) || has_crlf(path) {
        return Err(crate::tool_spill::err_provider("ws_invalid_header"));
    }
    for (k, v) in extra_headers {
        if k.is_empty() || has_crlf(k) || has_crlf(v) {
            return Err(crate::tool_spill::err_provider("ws_invalid_header"));
        }
    }
    let ws_key = generate_ws_key()?;
    let mut req = format!(
        "GET {path} HTTP/1.1\r\nHost: {host}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {ws_key}\r\nSec-WebSocket-Version: 13\r\n"
    );
    for (k, v) in extra_headers {
        req.push_str(k);
        req.push_str(": ");
        req.push_str(v);
        req.push_str("\r\n");
    }
    req.push_str("\r\n");
    stream
        .writer
        .write_all(req.as_bytes())
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "ws_write"))?;

    let mut header_buf = Vec::with_capacity(512);
    while header_buf.len() < MAX_WS_HANDSHAKE_HEADER_BYTES {
        let Some(byte) = stream.reader.read_byte().await.map_err(|_| {
            BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "ws_hdr")
        })?
        else {
            return Err(crate::tool_spill::err_provider("ws_eof_handshake"));
        };
        header_buf.push(byte);
        if header_buf.ends_with(b"\r\n\r\n") {
            break;
        }
    }
    if !header_buf.ends_with(b"\r\n\r\n") {
        return Err(crate::tool_spill::err_provider("ws_hdr_too_large"));
    }
    let header_str = String::from_utf8_lossy(&header_buf);
    validate_ws_handshake_response(&header_str, &ws_key)
}

/// Writes a masked RFC 6455 client frame bounded by [`LIVE_WRITE_TIMEOUT`].
#[cfg(any(not(windows), feature = "desktop-host", test))]
pub(crate) async fn write_ws_frame(
    writer: &mut LiveByteWriter,
    opcode: u8,
    payload: &[u8],
) -> BistreResult<()> {
    let frame = encode_masked_ws_frame(opcode, payload)?;
    tokio::time::timeout(LIVE_WRITE_TIMEOUT, async {
        writer.write_all(&frame).await.map_err(|_| {
            BistreError::with_detail(DiagnosticKey::ProviderStreamInterrupted, "ws_tx_p")
        })
    })
    .await
    .map_err(|_| {
        BistreError::with_detail(DiagnosticKey::ProviderStreamInterrupted, "ws_tx_timeout")
    })?
}

pub(crate) type WsReaderMsg = BistreResult<Option<(u8, Vec<u8>)>>;

#[cfg(any(not(windows), feature = "desktop-host", test))]
pub(crate) async fn run_ws_reader(mut reader: LiveByteReader, tx: mpsc::Sender<WsReaderMsg>) {
    let mut decoder = WsFrameDecoder::default();
    loop {
        let item = decoder.next_message(&mut reader).await;
        let stop = matches!(item, Ok(None) | Err(_));
        if tx.send(item).await.is_err() || stop {
            break;
        }
    }
}

pub(crate) enum LiveOutbound {
    PcmChunk(Vec<u8>),
    Close,
}

/// Immutable session configuration passed into `LiveVoiceManager::start_session`.
pub(crate) struct LiveVoiceSessionConfig {
    pub provider: bistre_protocol::ProviderProfile,
    pub keys: crate::credentials::KeyRing,
    pub model: String,
    pub voice: String,
    pub system_prompt: String,
    pub auth_mode: crate::providers::AuthMode,
    pub extra_headers: Vec<crate::custom_headers::CustomHeader>,
    pub allow_insecure_http: bool,
    pub billing: Option<super::stt_billing::LiveVoiceBilling>,
}

#[cfg(test)]
#[path = "../tests/proptests/live_voice_ws_proptest.rs"]
mod proptests;
