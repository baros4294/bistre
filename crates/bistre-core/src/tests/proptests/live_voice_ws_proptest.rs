//! Deterministic `proptest` suites for RFC 6455 SHA-1 accept calculation, handshake header
//! validation & size limits, masking, fragmentation, and malformed frame handling.

use proptest::prelude::*;
use proptest::test_runner::{Config, RngSeed};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};

use super::{
    LiveByteReader, LiveByteStream, MAX_WS_HANDSHAKE_HEADER_BYTES, WsFrameDecoder,
    compute_ws_accept, encode_masked_ws_frame, sha1_digest, validate_ws_handshake_response,
    ws_handshake,
};

fn build_raw_frame(fin: bool, opcode: u8, mask: Option<[u8; 4]>, payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(payload.len() + 14);
    out.push((if fin { 0x80 } else { 0 }) | (opcode & 0x0F));
    let mask_bit = if mask.is_some() { 0x80 } else { 0 };
    if payload.len() < 126 {
        out.push(mask_bit | u8::try_from(payload.len()).unwrap_or(0));
    } else if let Ok(len16) = u16::try_from(payload.len()) {
        out.push(mask_bit | 0x7e);
        out.extend_from_slice(&len16.to_be_bytes());
    } else {
        out.push(mask_bit | 0x7f);
        out.extend_from_slice(&u64::try_from(payload.len()).unwrap_or(0).to_be_bytes());
    }
    if let Some(m) = mask {
        out.extend_from_slice(&m);
        for (b, k) in payload.iter().zip(m.iter().cycle()) {
            out.push(b ^ k);
        }
    } else {
        out.extend_from_slice(payload);
    }
    out
}

fn to_hex(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        if let Some(&hi) = HEX.get(usize::from(b >> 4)) {
            out.push(char::from(hi));
        }
        if let Some(&lo) = HEX.get(usize::from(b & 0x0f)) {
            out.push(char::from(lo));
        }
    }
    out
}

#[test]
fn sha1_and_rfc6455_vectors_match_specifications() {
    assert_eq!(
        to_hex(&sha1_digest(b"")),
        "da39a3ee5e6b4b0d3255bfef95601890afd80709"
    );
    assert_eq!(
        to_hex(&sha1_digest(b"abc")),
        "a9993e364706816aba3e25717850c26c9cd0d89d"
    );
    assert_eq!(
        to_hex(&sha1_digest(
            b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"
        )),
        "84983e441c3bd26ebaae4aa1f95129e5e54670f1"
    );
    assert_eq!(
        compute_ws_accept("dGhlIHNhbXBsZSBub25jZQ=="),
        "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
    );
}

#[tokio::test]
async fn ws_handshake_enforces_header_size_limit_and_eof() {
    let (client, mut server) = tokio::io::duplex(MAX_WS_HANDSHAKE_HEADER_BYTES + 1024);
    let mut client = LiveByteStream::from_async_io(client);
    let srv_oversized = crate::task_spawn::spawn_erased(async move {
        let mut req_buf = [0_u8; 512];
        let _n = server.read(&mut req_buf).await;
        let junk = vec![b'X'; MAX_WS_HANDSHAKE_HEADER_BYTES + 64];
        let _w = server.write_all(&junk).await;
    });
    let err = ws_handshake(&mut client, "example.invalid", "/ws", &[])
        .await
        .err();
    let _join = srv_oversized.await;
    assert_eq!(
        err.and_then(|e| e.detail_code).as_deref(),
        Some("ws_hdr_too_large")
    );

    let (client2, mut server2) = tokio::io::duplex(512);
    let mut client2 = LiveByteStream::from_async_io(client2);
    let srv_eof = crate::task_spawn::spawn_erased(async move {
        let mut req_buf = [0_u8; 512];
        let _n = server2.read(&mut req_buf).await;
        let _w = server2.write_all(b"HTTP/1.1 101 Switching").await;
    });
    let err2 = ws_handshake(&mut client2, "example.invalid", "/ws", &[])
        .await
        .err();
    let _join2 = srv_eof.await;
    assert_eq!(
        err2.and_then(|e| e.detail_code).as_deref(),
        Some("ws_eof_handshake")
    );
}

#[tokio::test]
async fn decoder_rejects_unexpected_continuation_interleaved_data_and_oversized_frames() {
    let mut dec = WsFrameDecoder::default();
    let cont_frame = build_raw_frame(true, 0x0, None, b"orphan");
    let err = dec
        .next_message(&mut LiveByteReader::from_bytes(cont_frame))
        .await
        .err();
    assert_eq!(
        err.and_then(|e| e.detail_code).as_deref(),
        Some("ws_unexpected_continuation")
    );

    let mut dec2 = WsFrameDecoder::default();
    let mut interleaved = build_raw_frame(false, 0x1, None, b"part1");
    interleaved.extend_from_slice(&build_raw_frame(true, 0x2, None, b"illegal"));
    let err2 = dec2
        .next_message(&mut LiveByteReader::from_bytes(interleaved))
        .await
        .err();
    assert_eq!(
        err2.and_then(|e| e.detail_code).as_deref(),
        Some("ws_interleaved_data_frame")
    );

    let mut dec3 = WsFrameDecoder::default();
    let mut huge_hdr = vec![0x82_u8, 127_u8];
    huge_hdr.extend_from_slice(
        &(u64::try_from(crate::voice::MAX_WS_FRAME_BYTES + 1).unwrap_or(u64::MAX)).to_be_bytes(),
    );
    let err3 = dec3
        .next_message(&mut LiveByteReader::from_bytes(huge_hdr))
        .await
        .err();
    assert_eq!(
        err3.and_then(|e| e.detail_code).as_deref(),
        Some("ws_frame_too_large")
    );
}

proptest! {
    #![proptest_config(Config {
        rng_seed: RngSeed::Fixed(0x1105_6455),
        failure_persistence: None,
        ..Config::default()
    })]

    #[test]
    fn sha1_accept_is_deterministic_28_chars_and_changes_on_input_mutation(
        key in "[A-Za-z0-9+/=]{1,48}",
        extra in "[A-Za-z0-9]{1,8}",
    ) {
        let a1 = compute_ws_accept(&key);
        let a2 = compute_ws_accept(&key);
        prop_assert_eq!(&a1, &a2);
        prop_assert_eq!(a1.len(), 28);
        let mutated = format!("{key}{extra}");
        prop_assert_ne!(compute_ws_accept(&mutated), a1);
    }

    #[test]
    fn handshake_validation_accepts_valid_101_and_rejects_bad_status_or_headers(
        ws_key in "[A-Za-z0-9+/]{22}==",
        bad_status in (200_u16..=599),
        missing_which in 0_u8..=2,
    ) {
        let accept = compute_ws_accept(&ws_key);
        let valid = format!(
            "HTTP/1.1 101 Switching Protocols\r\nupgrade: WebSocket\r\nconnection: keep-alive, Upgrade\r\nsec-websocket-accept: {accept}\r\n\r\n"
        );
        prop_assert!(validate_ws_handshake_response(&valid, &ws_key).is_ok());

        let wrong_status = format!(
            "HTTP/1.1 {bad_status} Error\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n\r\n"
        );
        let err_detail = validate_ws_handshake_response(&wrong_status, &ws_key)
            .err()
            .and_then(|e| e.detail_code);
        let expected_detail = format!("ws_http_{bad_status}");
        prop_assert_eq!(err_detail.as_deref(), Some(expected_detail.as_str()));

        let incomplete = match missing_which {
            0 => format!("HTTP/1.1 101 Switching\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n\r\n"),
            1 => format!("HTTP/1.1 101 Switching\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: {accept}\r\n\r\n"),
            _ => "HTTP/1.1 101 Switching\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: wrong\r\n\r\n".to_owned(),
        };
        let miss_detail = validate_ws_handshake_response(&incomplete, &ws_key)
            .err()
            .and_then(|e| e.detail_code);
        prop_assert_eq!(miss_detail.as_deref(), Some("ws_accept_mismatch"));
    }

    #[test]
    fn masked_frame_encode_decode_roundtrips_and_reassembles_fragments(
        opcode in prop_oneof![Just(0x1_u8), Just(0x2_u8)],
        chunks in prop::collection::vec(prop::collection::vec(any::<u8>(), 0..192), 1..=5),
        mask_key in any::<[u8; 4]>(),
    ) {
        let rt = tokio::runtime::Builder::new_current_thread()
            .build()
            .map_err(|e| TestCaseError::fail(e.to_string()))?;

        // Single-frame round-trip through encode_masked_ws_frame (covers <126 and >=126 lengths)
        let full: Vec<u8> = chunks.iter().flat_map(|c| c.iter().copied()).collect();
        let encoded = encode_masked_ws_frame(opcode, &full)
            .map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
        prop_assert_eq!(encoded.first().copied(), Some(0x80 | opcode));
        prop_assert_eq!(encoded.get(1).copied().map(|b| b & 0x80), Some(0x80));

        let decoded = rt.block_on(async {
            let mut dec = WsFrameDecoder::default();
            dec.next_message(&mut LiveByteReader::from_bytes(encoded)).await
        }).map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
        prop_assert_eq!(decoded, Some((opcode, full.clone())));

        // Fragmented stream with an interleaved Ping control frame in the middle
        let mut wire = Vec::new();
        for (idx, chunk) in chunks.iter().enumerate() {
            let is_first = idx == 0;
            let is_last = idx + 1 == chunks.len();
            let op = if is_first { opcode } else { 0x0 };
            wire.extend_from_slice(&build_raw_frame(is_last, op, Some(mask_key), chunk));
            if !is_last {
                wire.extend_from_slice(&build_raw_frame(true, 0x9, None, b"ping"));
            }
        }
        let messages = rt.block_on(async {
            let mut dec = WsFrameDecoder::default();
            let mut reader = LiveByteReader::from_bytes(wire);
            let mut out = Vec::new();
            while let Some(msg) = dec.next_message(&mut reader).await? {
                out.push(msg);
            }
            Ok::<_, bistre_protocol::BistreError>(out)
        }).map_err(|e| TestCaseError::fail(format!("{e:?}")))?;

        let ping_count = messages.iter().filter(|(op, p)| *op == 0x9 && p == b"ping").count();
        prop_assert_eq!(ping_count, chunks.len() - 1);
        prop_assert_eq!(messages.last(), Some(&(opcode, full)));
    }

    #[test]
    fn arbitrary_malformed_bytes_never_panic_ws_decoder(
        raw in prop::collection::vec(any::<u8>(), 0..256),
    ) {
        let rt = tokio::runtime::Builder::new_current_thread()
            .build()
            .map_err(|e| TestCaseError::fail(e.to_string()))?;
        let outcome = rt.block_on(async {
            let mut dec = WsFrameDecoder::default();
            let mut reader = LiveByteReader::from_bytes(raw);
            let mut steps = 0_usize;
            while steps < 32 {
                steps += 1;
                match dec.next_message(&mut reader).await {
                    Ok(Some(_)) => {}
                    Ok(None) | Err(_) => break,
                }
            }
            steps
        });
        prop_assert!(outcome <= 32);
    }
}
