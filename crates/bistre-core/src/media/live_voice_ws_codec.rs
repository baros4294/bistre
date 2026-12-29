//! RFC 6455 frame codec, pure-Rust SHA-1, CSPRNG nonce/mask generation, close-code validation,
//! and structured `<Failure>: <Cause>. <Fix>` error formatting for Live Voice sessions.

#[cfg(any(not(windows), feature = "desktop-host", test))]
use std::io;

#[cfg(any(not(windows), feature = "desktop-host", test))]
use base64::Engine as _;
#[cfg(any(not(windows), feature = "desktop-host", test))]
use bistre_protocol::BistreResult;
use bistre_protocol::{BistreError, DiagnosticKey};

#[cfg(any(not(windows), feature = "desktop-host", test))]
use super::live_voice_ws::LiveByteReader;
#[cfg(any(not(windows), feature = "desktop-host", test))]
use crate::voice::MAX_WS_FRAME_BYTES;

/// RFC 6455 Section 1.3 WebSocket accept GUID.
#[cfg(any(not(windows), feature = "desktop-host", test))]
const WS_ACCEPT_GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
/// RFC 6455 Section 5.5 maximum payload size for any control frame (Close, Ping, Pong).
#[cfg(any(not(windows), feature = "desktop-host", test))]
const MAX_WS_CONTROL_PAYLOAD_BYTES: usize = 125;
/// RFC 6455 Section 7.4.1 normal closure status code (`1000`, big-endian).
#[cfg(any(not(windows), feature = "desktop-host", test))]
pub(crate) const WS_CLOSE_NORMAL_PAYLOAD: [u8; 2] = 1000_u16.to_be_bytes();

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

/// Encodes one masked RFC 6455 client frame using a fresh 4-byte CSPRNG masking key.
#[cfg(any(not(windows), feature = "desktop-host", test))]
pub(crate) fn encode_masked_ws_frame(opcode: u8, payload: &[u8]) -> BistreResult<Vec<u8>> {
    if payload.len() > MAX_WS_FRAME_BYTES {
        return Err(BistreError::with_detail(
            DiagnosticKey::ProviderStreamInterrupted,
            "ws_frame_too_large",
        ));
    }
    if opcode >= 0x8 && payload.len() > MAX_WS_CONTROL_PAYLOAD_BYTES {
        return Err(BistreError::with_detail(
            DiagnosticKey::ProviderStreamInterrupted,
            "ws_control_too_large",
        ));
    }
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

#[cfg(any(not(windows), feature = "desktop-host", test))]
fn ws_stream_err(detail: &'static str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::ProviderStreamInterrupted, detail)
}

#[cfg(any(not(windows), feature = "desktop-host", test))]
fn validate_frame_header(head: [u8; 2], len_usize: usize) -> BistreResult<(bool, u8, bool)> {
    if (head[0] & 0x70) != 0 {
        return Err(ws_stream_err("ws_reserved_bits"));
    }
    let fin = (head[0] & 0x80) != 0;
    let opcode = head[0] & 0x0F;
    if !matches!(opcode, 0x0 | 0x1 | 0x2 | 0x8 | 0x9 | 0xA) {
        return Err(ws_stream_err("ws_invalid_opcode"));
    }
    if opcode >= 0x8 {
        if !fin {
            return Err(ws_stream_err("ws_fragmented_control"));
        }
        if len_usize > MAX_WS_CONTROL_PAYLOAD_BYTES {
            return Err(ws_stream_err("ws_control_too_large"));
        }
    }
    if len_usize > MAX_WS_FRAME_BYTES {
        return Err(ws_stream_err("ws_frame_too_large"));
    }
    Ok((fin, opcode, (head[1] & 0x80) != 0))
}

#[cfg(any(not(windows), feature = "desktop-host", test))]
pub(super) async fn read_raw_ws_frame(
    reader: &mut LiveByteReader,
) -> BistreResult<Option<(bool, u8, Vec<u8>)>> {
    let mut head = [0_u8; 2];
    match reader.read_exact(&mut head).await {
        Ok(()) => {}
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(_) => return Err(ws_stream_err("ws_rx_hdr")),
    }
    let len = match head[1] & 0x7F {
        126 => {
            let mut ext = [0_u8; 2];
            reader
                .read_exact(&mut ext)
                .await
                .map_err(|_| ws_stream_err("ws_rx_len16"))?;
            u64::from(u16::from_be_bytes(ext))
        }
        127 => {
            let mut ext = [0_u8; 8];
            reader
                .read_exact(&mut ext)
                .await
                .map_err(|_| ws_stream_err("ws_rx_len64"))?;
            u64::from_be_bytes(ext)
        }
        short => u64::from(short),
    };
    let len_usize = usize::try_from(len).unwrap_or(usize::MAX);
    let (fin, opcode, masked) = validate_frame_header(head, len_usize)?;
    let mut mask_key = [0_u8; 4];
    if masked {
        reader
            .read_exact(&mut mask_key)
            .await
            .map_err(|_| ws_stream_err("ws_rx_mask"))?;
    }
    let mut payload = if len_usize > 0 {
        reader.read_exact_vec(len_usize).await.map_err(|err| {
            let detail = if err.kind() == io::ErrorKind::UnexpectedEof {
                "ws_rx_eof"
            } else {
                "ws_rx_body"
            };
            ws_stream_err(detail)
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
pub(super) struct WsFrameDecoder {
    assembled_opcode: Option<u8>,
    assembled_payload: Vec<u8>,
}

#[cfg(any(not(windows), feature = "desktop-host", test))]
impl WsFrameDecoder {
    pub(super) async fn next_message(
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
                (None, 0x0) => return Err(ws_stream_err("ws_unexpected_continuation")),
                (None, op) if fin => return Ok(Some((op, payload))),
                (None, op) => {
                    self.assembled_opcode = Some(op);
                    self.assembled_payload = payload;
                }
                (Some(op), 0x0) => {
                    if self.assembled_payload.len().saturating_add(payload.len())
                        > MAX_WS_FRAME_BYTES
                    {
                        return Err(ws_stream_err("ws_frame_too_large"));
                    }
                    self.assembled_payload.extend_from_slice(&payload);
                    if fin {
                        self.assembled_opcode = None;
                        return Ok(Some((op, core::mem::take(&mut self.assembled_payload))));
                    }
                }
                (Some(_), _) => return Err(ws_stream_err("ws_interleaved_data_frame")),
            }
        }
    }
}

/// Classifies an inbound RFC 6455 Close frame payload.
///
/// Empty payloads and status codes `1000` (Normal Closure) or `1001` (Going Away) return `Ok(())`.
/// Abnormal status codes return a `ProviderStreamInterrupted` error carrying the code and reason.
pub(crate) fn classify_ws_close_frame(payload: &[u8]) -> Result<(), BistreError> {
    if payload.is_empty() {
        return Ok(());
    }
    let [hi, lo, rest @ ..] = payload else {
        return Err(BistreError::with_detail(
            DiagnosticKey::ProviderStreamInterrupted,
            "ws_close_truncated",
        ));
    };
    let code = u16::from_be_bytes([*hi, *lo]);
    if matches!(code, 1000 | 1001) {
        return Ok(());
    }
    let reason = match std::str::from_utf8(rest) {
        Ok(text) => crate::finish::sanitize_reason(text),
        Err(err) => {
            tracing::debug!(%err, code, "ws close reason is not valid utf-8");
            String::new()
        }
    };
    let detail = if reason.is_empty() {
        format!("ws_close_{code}")
    } else {
        format!("ws_close_{code};reason={reason}")
    };
    Err(BistreError::with_detail(
        DiagnosticKey::ProviderStreamInterrupted,
        detail,
    ))
}

/// Formats a live-voice transport or protocol error using `<Failure>: <Cause>. <Fix>`.
#[must_use]
pub(crate) fn format_live_voice_error(err: &BistreError) -> String {
    let detail = err.detail_code.as_deref().unwrap_or("");
    if let Some(status) = detail.strip_prefix("ws_http_") {
        return format!(
            "Live voice connection failed: Provider rejected the WebSocket upgrade with HTTP {status}. Check your API key, model name, and provider permissions."
        );
    }
    if let Some(close_info) = detail.strip_prefix("ws_close_") {
        let (code, reason) = close_info
            .split_once(";reason=")
            .unwrap_or((close_info, ""));
        return if reason.is_empty() {
            format!(
                "Live voice disconnected: Server closed the WebSocket with status {code}. Retry the session or check provider status."
            )
        } else {
            format!(
                "Live voice disconnected: Server closed the WebSocket with status {code} ({reason}). Retry the session or check provider status."
            )
        };
    }
    if let Some(reason) = detail.split_once(";reason=").map(|(_, r)| r) {
        return format!(
            "Live voice session failed: Provider reported {reason}. Check your model configuration and retry."
        );
    }
    match detail {
        "ws_accept_mismatch" => {
            "Live voice handshake failed: Server returned an invalid WebSocket accept header. Verify the provider endpoint URL.".to_owned()
        }
        "ws_handshake_timeout" | "live_tcp_timeout" => {
            "Live voice connection timed out: Provider did not complete the WebSocket handshake in time. Check network connectivity and retry.".to_owned()
        }
        "ws_frame_too_large" | "ws_control_too_large" => {
            "Live voice stream interrupted: Frame exceeded the RFC 6455 size limit. Restart the live voice session.".to_owned()
        }
        "ws_reserved_bits" | "ws_invalid_opcode" | "ws_fragmented_control"
        | "ws_unexpected_continuation" | "ws_interleaved_data_frame" => {
            format!(
                "Live voice stream interrupted: Received a malformed WebSocket frame ({detail}). Restart the live voice session."
            )
        }
        "ws_invalid_header" => {
            "Live voice handshake failed: Target host, path, or custom header contains forbidden line breaks. Remove invalid characters from provider settings.".to_owned()
        }
        "live_insecure_transport" => {
            "Live voice connection blocked: Non-loopback endpoints require TLS (wss://). Enable HTTPS or use a loopback endpoint.".to_owned()
        }
        _ => format!("Live voice session failed: {err}. Check provider settings and retry."),
    }
}
