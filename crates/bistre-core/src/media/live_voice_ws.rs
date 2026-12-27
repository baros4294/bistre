//! RFC 6455 WebSocket transport primitives, pure-Rust SHA-1, and CSPRNG nonce/mask generation.

#[cfg(any(not(windows), feature = "desktop-host", test))]
use std::io;
#[cfg(any(not(windows), feature = "desktop-host", test))]
use std::time::Duration;

#[cfg(any(not(windows), feature = "desktop-host", test))]
use base64::Engine as _;
use bistre_protocol::BistreResult;
#[cfg(any(not(windows), feature = "desktop-host", test))]
use bistre_protocol::{BistreError, DiagnosticKey};
#[cfg(any(not(windows), feature = "desktop-host", test))]
use bytes::Bytes;
#[cfg(any(not(windows), feature = "desktop-host", test))]
use tokio::sync::mpsc;

#[cfg(any(not(windows), feature = "desktop-host", test))]
use crate::voice::MAX_WS_FRAME_BYTES;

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
                if wr.write_all(&chunk).await.is_err() || wr.flush().await.is_err() {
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

/// RFC 6455 Section 1.3 WebSocket accept GUID.
#[cfg(any(not(windows), feature = "desktop-host", test))]
const WS_ACCEPT_GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
/// Upper bound on WebSocket handshake HTTP response headers (bytes).
#[cfg(any(not(windows), feature = "desktop-host", test))]
const MAX_WS_HANDSHAKE_HEADER_BYTES: usize = 16_384;
/// Maximum time allowed to write and flush one outbound WebSocket frame.
#[cfg(any(not(windows), feature = "desktop-host", test))]
pub(crate) const LIVE_WRITE_TIMEOUT: Duration = Duration::from_secs(10);

#[cfg(any(not(windows), feature = "desktop-host", test))]
fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// Reads `N` cryptographically random bytes from the OS CSPRNG via `bistre_crypto`.
#[cfg(any(not(windows), feature = "desktop-host", test))]
pub(crate) fn csprng_bytes<const N: usize>() -> BistreResult<[u8; N]> {
    let hex_str = bistre_crypto::fs_confinement::random_hex(N)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ws_csprng_failed"))?;
    let bytes = hex_str.as_bytes();
    let mut out = [0_u8; N];
    for (i, slot) in out.iter_mut().enumerate() {
        let hi = bytes.get(i.saturating_mul(2)).copied().and_then(hex_nibble);
        let lo = bytes
            .get(i.saturating_mul(2).saturating_add(1))
            .copied()
            .and_then(hex_nibble);
        let (Some(h), Some(l)) = (hi, lo) else {
            return Err(crate::tool_spill::err_internal("ws_csprng_decode"));
        };
        *slot = (h << 4) | l;
    }
    Ok(out)
}

/// Generates a 16-byte CSPRNG `Sec-WebSocket-Key` encoded as Base64 per RFC 6455 Section 4.1.
#[cfg(any(not(windows), feature = "desktop-host", test))]
pub(crate) fn generate_ws_key() -> BistreResult<String> {
    let nonce = csprng_bytes::<16>()?;
    Ok(base64::engine::general_purpose::STANDARD.encode(nonce))
}

/// Computes the exact RFC 6455 `Sec-WebSocket-Accept` value for `ws_key`.
#[cfg(any(not(windows), feature = "desktop-host", test))]
pub(crate) fn compute_ws_accept(ws_key: &str) -> String {
    let mut material = Vec::with_capacity(ws_key.len().saturating_add(WS_ACCEPT_GUID.len()));
    material.extend_from_slice(ws_key.as_bytes());
    material.extend_from_slice(WS_ACCEPT_GUID.as_bytes());
    let digest = sha1_digest(&material);
    base64::engine::general_purpose::STANDARD.encode(digest)
}

/// Minimal pure-Rust RFC 3174 `SHA-1` (strictly for RFC 6455 `Sec-WebSocket-Accept`).
#[cfg(any(not(windows), feature = "desktop-host", test))]
pub(crate) fn sha1_digest(data: &[u8]) -> [u8; 20] {
    let bit_len = u64::try_from(data.len()).unwrap_or(0).wrapping_mul(8);
    let mut padded = Vec::with_capacity(data.len().saturating_add(72));
    padded.extend_from_slice(data);
    padded.push(0x80);
    while padded.len() % 64 != 56 {
        padded.push(0x00);
    }
    padded.extend_from_slice(&bit_len.to_be_bytes());

    let mut state: [u32; 5] = [
        0x6745_2301,
        0xEFCD_AB89,
        0x98BA_DCFE,
        0x1032_5476,
        0xC3D2_E1F0,
    ];
    let (blocks, _) = padded.as_chunks::<64>();
    for block in blocks {
        sha1_compress(&mut state, block);
    }
    let mut out = [0_u8; 20];
    for (idx, word) in state.iter().enumerate() {
        let bytes = word.to_be_bytes();
        let base = idx.saturating_mul(4);
        if let Some(dst) = out.get_mut(base..base.saturating_add(4)) {
            dst.copy_from_slice(&bytes);
        }
    }
    out
}

#[cfg(any(not(windows), feature = "desktop-host", test))]
fn sha1_compress(state: &mut [u32; 5], block: &[u8; 64]) {
    let mut words = [0_u32; 80];
    let (word_bytes, _) = block.as_chunks::<4>();
    for (idx, &quad) in word_bytes.iter().enumerate() {
        if let Some(slot) = words.get_mut(idx) {
            *slot = u32::from_be_bytes(quad);
        }
    }
    for idx in 16..80 {
        let w3 = words.get(idx - 3).copied().unwrap_or(0);
        let w8 = words.get(idx - 8).copied().unwrap_or(0);
        let w14 = words.get(idx - 14).copied().unwrap_or(0);
        let w16 = words.get(idx - 16).copied().unwrap_or(0);
        if let Some(slot) = words.get_mut(idx) {
            *slot = (w3 ^ w8 ^ w14 ^ w16).rotate_left(1);
        }
    }
    let [mut s0, mut s1, mut s2, mut s3, mut s4] = *state;
    for (idx, &wi) in words.iter().enumerate() {
        let (mix, round_k) = match idx {
            0..=19 => ((s1 & s2) | ((!s1) & s3), 0x5A82_7999_u32),
            20..=39 => (s1 ^ s2 ^ s3, 0x6ED9_EBA1_u32),
            40..=59 => ((s1 & s2) | (s1 & s3) | (s2 & s3), 0x8F1B_BCDC_u32),
            _ => (s1 ^ s2 ^ s3, 0xCA62_C1D6_u32),
        };
        let temp = s0
            .rotate_left(5)
            .wrapping_add(mix)
            .wrapping_add(s4)
            .wrapping_add(round_k)
            .wrapping_add(wi);
        s4 = s3;
        s3 = s2;
        s2 = s1.rotate_left(30);
        s1 = s0;
        s0 = temp;
    }
    let [h0, h1, h2, h3, h4] = *state;
    *state = [
        h0.wrapping_add(s0),
        h1.wrapping_add(s1),
        h2.wrapping_add(s2),
        h3.wrapping_add(s3),
        h4.wrapping_add(s4),
    ];
}

/// Validates an RFC 6455 HTTP 101 Switching Protocols response header block against `ws_key`.
#[cfg(any(not(windows), feature = "desktop-host", test))]
pub(crate) fn validate_ws_handshake_response(header_str: &str, ws_key: &str) -> BistreResult<()> {
    let status_line = header_str.lines().next().unwrap_or("").trim();
    let status_code = status_line.split_whitespace().nth(1).and_then(|s| {
        if let Ok(code) = s.parse::<u16>() {
            Some(code)
        } else {
            None
        }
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

/// Encodes one masked RFC 6455 client frame using a fresh 4-byte CSPRNG masking key.
#[cfg(any(not(windows), feature = "desktop-host", test))]
pub(crate) fn encode_masked_ws_frame(opcode: u8, payload: &[u8]) -> BistreResult<Vec<u8>> {
    let mask_key = csprng_bytes::<4>()?;
    let len = payload.len();
    let mut frame = Vec::with_capacity(len.saturating_add(14));
    frame.push(0x80 | (opcode & 0x0F));
    if len < 126 {
        frame.push(0x80 | u8::try_from(len).unwrap_or(0));
    } else if let Ok(len16) = u16::try_from(len) {
        frame.push(0x80 | 0x7E);
        frame.extend_from_slice(&len16.to_be_bytes());
    } else {
        frame.push(0x80 | 0x7F);
        frame.extend_from_slice(&u64::try_from(len).unwrap_or(0).to_be_bytes());
    }
    frame.extend_from_slice(&mask_key);
    for (b, m) in payload.iter().zip(mask_key.iter().cycle()) {
        frame.push(b ^ m);
    }
    Ok(frame)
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

#[cfg(any(not(windows), feature = "desktop-host", test))]
async fn read_raw_ws_frame(
    reader: &mut LiveByteReader,
) -> BistreResult<Option<(bool, u8, Vec<u8>)>> {
    let mut head = [0_u8; 2];
    match reader.read_exact(&mut head).await {
        Ok(()) => {}
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(_) => {
            return Err(BistreError::with_detail(
                DiagnosticKey::ProviderStreamInterrupted,
                "ws_rx_hdr",
            ));
        }
    }
    let fin = (head[0] & 0x80) != 0;
    let opcode = head[0] & 0x0F;
    let masked = (head[1] & 0x80) != 0;
    let mut len = u64::from(head[1] & 0x7F);
    if len == 126 {
        let mut ext = [0_u8; 2];
        reader.read_exact(&mut ext).await.map_err(|_| {
            BistreError::with_detail(DiagnosticKey::ProviderStreamInterrupted, "ws_rx_len16")
        })?;
        len = u64::from(u16::from_be_bytes(ext));
    } else if len == 127 {
        let mut ext = [0_u8; 8];
        reader.read_exact(&mut ext).await.map_err(|_| {
            BistreError::with_detail(DiagnosticKey::ProviderStreamInterrupted, "ws_rx_len64")
        })?;
        len = u64::from_be_bytes(ext);
    }
    let len_usize = usize::try_from(len).unwrap_or(usize::MAX);
    if len_usize > MAX_WS_FRAME_BYTES {
        return Err(BistreError::with_detail(
            DiagnosticKey::ProviderStreamInterrupted,
            "ws_frame_too_large",
        ));
    }
    let mut mask_key = [0_u8; 4];
    if masked {
        reader.read_exact(&mut mask_key).await.map_err(|_| {
            BistreError::with_detail(DiagnosticKey::ProviderStreamInterrupted, "ws_rx_mask")
        })?;
    }
    let mut payload = if len_usize > 0 {
        reader.read_exact_vec(len_usize).await.map_err(|err| {
            let detail = if err.kind() == io::ErrorKind::UnexpectedEof {
                "ws_rx_eof"
            } else {
                "ws_rx_body"
            };
            BistreError::with_detail(DiagnosticKey::ProviderStreamInterrupted, detail)
        })?
    } else {
        Vec::new()
    };
    if masked {
        for (b, m) in payload.iter_mut().zip(mask_key.iter().cycle()) {
            *b ^= m;
        }
    }
    Ok(Some((fin, opcode, payload)))
}

#[cfg(any(not(windows), feature = "desktop-host", test))]
#[derive(Default)]
struct WsFrameDecoder {
    assembled_opcode: Option<u8>,
    assembled_payload: Vec<u8>,
}

#[cfg(any(not(windows), feature = "desktop-host", test))]
impl WsFrameDecoder {
    async fn next_message(
        &mut self,
        reader: &mut LiveByteReader,
    ) -> BistreResult<Option<(u8, Vec<u8>)>> {
        loop {
            let Some((fin, opcode, payload)) = read_raw_ws_frame(reader).await? else {
                return Ok(None);
            };
            if opcode >= 0x8 {
                return Ok(Some((opcode, payload)));
            }
            match (self.assembled_opcode, opcode) {
                (None, 0x0) => {
                    return Err(BistreError::with_detail(
                        DiagnosticKey::ProviderStreamInterrupted,
                        "ws_unexpected_continuation",
                    ));
                }
                (None, op) if fin => return Ok(Some((op, payload))),
                (None, op) => {
                    self.assembled_opcode = Some(op);
                    self.assembled_payload = payload;
                }
                (Some(op), 0x0) => {
                    if self.assembled_payload.len().saturating_add(payload.len())
                        > MAX_WS_FRAME_BYTES
                    {
                        return Err(BistreError::with_detail(
                            DiagnosticKey::ProviderStreamInterrupted,
                            "ws_frame_too_large",
                        ));
                    }
                    self.assembled_payload.extend_from_slice(&payload);
                    if fin {
                        self.assembled_opcode = None;
                        return Ok(Some((op, core::mem::take(&mut self.assembled_payload))));
                    }
                }
                (Some(_), _) => {
                    return Err(BistreError::with_detail(
                        DiagnosticKey::ProviderStreamInterrupted,
                        "ws_interleaved_data_frame",
                    ));
                }
            }
        }
    }
}

pub(crate) enum LiveOutbound {
    PcmChunk(String),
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
