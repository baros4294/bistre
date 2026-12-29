//! Unit and security regression tests for `GzipStreamDecoder`.

use std::io::Write;

use flate2::Compression;
use flate2::write::DeflateEncoder;

use super::*;

fn build_gzip_frame(
    payload: &[u8],
    extra: Option<&[u8]>,
    name: Option<&[u8]>,
    comment: Option<&[u8]>,
    with_hcrc: bool,
) -> Result<Vec<u8>, std::io::Error> {
    let mut flags = 0_u8;
    if extra.is_some() {
        flags |= FLAG_FEXTRA;
    }
    if name.is_some() {
        flags |= FLAG_FNAME;
    }
    if comment.is_some() {
        flags |= FLAG_FCOMMENT;
    }
    if with_hcrc {
        flags |= FLAG_FHCRC;
    }

    let mut out = vec![
        GZIP_MAGIC_0,
        GZIP_MAGIC_1,
        GZIP_METHOD_DEFLATE,
        flags,
        0,
        0,
        0,
        0,
        0,
        255,
    ];
    if let Some(ex) = extra {
        let len = u16::try_from(ex.len()).unwrap_or(u16::MAX);
        out.extend_from_slice(&len.to_le_bytes());
        out.extend_from_slice(ex);
    }
    if let Some(n) = name {
        out.extend_from_slice(n);
        out.push(0);
    }
    if let Some(c) = comment {
        out.extend_from_slice(c);
        out.push(0);
    }
    if with_hcrc {
        out.extend_from_slice(&[0x12, 0x34]);
    }

    let mut enc = DeflateEncoder::new(Vec::new(), Compression::default());
    enc.write_all(payload)?;
    let deflated = enc.finish()?;
    out.extend_from_slice(&deflated);

    let mut crc = Crc::new();
    crc.update(payload);
    out.extend_from_slice(&crc.sum().to_le_bytes());
    out.extend_from_slice(&crc.amount().to_le_bytes());
    Ok(out)
}

fn decode_in_steps(input: &[u8], step: usize) -> Result<(Vec<u8>, Vec<usize>), &'static str> {
    let mut dec = GzipStreamDecoder::new();
    let mut out = Vec::new();
    let mut chunk_sizes = Vec::new();
    for piece in input.chunks(step.max(1)) {
        dec.push_input(piece);
        while let Some(chunk) = dec.next_output_chunk(false)? {
            chunk_sizes.push(chunk.len());
            out.extend_from_slice(&chunk);
        }
    }
    while let Some(chunk) = dec.next_output_chunk(true)? {
        chunk_sizes.push(chunk.len());
        out.extend_from_slice(&chunk);
    }
    assert!(dec.is_done(), "decoder must reach Done after valid EOF");
    Ok((out, chunk_sizes))
}

#[test]
fn gzip_decoder_handles_all_optional_header_flags_incrementally()
-> Result<(), Box<dyn std::error::Error>> {
    let payload = b"hello from rfc1952 with optional header fields";
    let full = build_gzip_frame(
        payload,
        Some(b"EX\x01\x02"),
        Some(b"sample.txt"),
        Some(b"gzip header comment"),
        true,
    )?;
    let (decoded_bytewise, _) = decode_in_steps(&full, 1)?;
    assert_eq!(decoded_bytewise, payload);

    let extra_only = build_gzip_frame(payload, Some(b"ab"), None, None, false)?;
    let (decoded_extra, _) = decode_in_steps(&extra_only, 3)?;
    assert_eq!(decoded_extra, payload);

    let name_and_hcrc = build_gzip_frame(payload, None, Some(b"a.bin"), None, true)?;
    let (decoded_name, _) = decode_in_steps(&name_and_hcrc, 2)?;
    assert_eq!(decoded_name, payload);

    let comment_only = build_gzip_frame(payload, None, None, Some(b"note"), false)?;
    let (decoded_comment, _) = decode_in_steps(&comment_only, 4)?;
    assert_eq!(decoded_comment, payload);
    Ok(())
}

#[test]
fn gzip_decoder_rejects_truncated_headers_and_trailers() -> Result<(), Box<dyn std::error::Error>> {
    let full = build_gzip_frame(
        b"truncated test body",
        Some(b"1234"),
        Some(b"file.txt"),
        Some(b"comment"),
        true,
    )?;
    let header_cuts = [3, 9, 11, 13, 18, 28, 34];
    for cut in header_cuts {
        let mut dec = GzipStreamDecoder::new();
        let slice = full.get(..cut).ok_or("cut within frame")?;
        dec.push_input(slice);
        let err = dec
            .next_output_chunk(true)
            .err()
            .ok_or("truncated header must fail")?;
        assert_eq!(err, "truncated_gzip_header", "cut at {cut} bytes");
    }

    let trailer_slice = full
        .get(..full.len().saturating_sub(3))
        .ok_or("trailer cut within frame")?;
    let mut dec = GzipStreamDecoder::new();
    dec.push_input(trailer_slice);
    let mut got_err = None;
    loop {
        match dec.next_output_chunk(true) {
            Ok(Some(_)) => {}
            Ok(None) => break,
            Err(e) => {
                got_err = Some(e);
                break;
            }
        }
    }
    assert_eq!(got_err, Some("truncated_gzip_trailer"));
    Ok(())
}

#[test]
fn gzip_decoder_rejects_invalid_magic_and_crc_or_isize_mismatch()
-> Result<(), Box<dyn std::error::Error>> {
    let mut bad_magic = build_gzip_frame(b"data", None, None, None, false)?;
    if let Some(first) = bad_magic.first_mut() {
        *first = 0x00;
    }
    let mut dec_magic = GzipStreamDecoder::new();
    dec_magic.push_input(&bad_magic);
    assert_eq!(
        dec_magic.next_output_chunk(true),
        Err("invalid_gzip_header")
    );

    let mut bad_crc = build_gzip_frame(b"verify crc check", None, None, None, false)?;
    let crc_idx = bad_crc.len().saturating_sub(8);
    if let Some(byte) = bad_crc.get_mut(crc_idx) {
        *byte ^= 0xFF;
    }
    let err_crc = decode_in_steps(&bad_crc, 64)
        .err()
        .ok_or("corrupt CRC must fail")?;
    assert_eq!(err_crc, "gzip_crc_mismatch");

    let mut bad_isize = build_gzip_frame(b"verify isize check", None, None, None, false)?;
    if let Some(last) = bad_isize.last_mut() {
        *last ^= 0x01;
    }
    let err_isize = decode_in_steps(&bad_isize, 64)
        .err()
        .ok_or("corrupt ISIZE must fail")?;
    assert_eq!(err_isize, "gzip_crc_mismatch");
    Ok(())
}

#[test]
fn gzip_decoder_emits_bounded_8kib_chunks() -> Result<(), Box<dyn std::error::Error>> {
    let payload = vec![b'z'; MAX_OUTPUT_CHUNK * 3 + 513];
    let frame = build_gzip_frame(&payload, None, None, None, false)?;
    let (decoded, chunk_sizes) = decode_in_steps(&frame, frame.len())?;

    assert_eq!(decoded, payload);
    assert!(chunk_sizes.len() >= 4, "expected multiple bounded chunks");
    assert!(
        chunk_sizes.iter().all(|&n| n > 0 && n <= MAX_OUTPUT_CHUNK),
        "every chunk must stay within 1..={MAX_OUTPUT_CHUNK}: {chunk_sizes:?}"
    );
    Ok(())
}

#[test]
fn gzip_decoder_decodes_concatenated_multi_member_streams_incrementally()
-> Result<(), Box<dyn std::error::Error>> {
    let m1 = build_gzip_frame(b"first-member-", Some(b"ex"), Some(b"a.txt"), None, true)?;
    let m2 = build_gzip_frame(b"", None, None, Some(b"empty"), false)?;
    let part3 = vec![b'q'; MAX_OUTPUT_CHUNK + 123];
    let m3 = build_gzip_frame(&part3, None, None, None, false)?;

    let mut combined = Vec::with_capacity(m1.len() + m2.len() + m3.len());
    combined.extend_from_slice(&m1);
    combined.extend_from_slice(&m2);
    combined.extend_from_slice(&m3);

    let mut expected = Vec::with_capacity(13 + part3.len());
    expected.extend_from_slice(b"first-member-");
    expected.extend_from_slice(&part3);

    let (decoded_bytewise, sizes_bytewise) = decode_in_steps(&combined, 1)?;
    assert_eq!(decoded_bytewise, expected);
    assert!(
        sizes_bytewise
            .iter()
            .all(|&n| n > 0 && n <= MAX_OUTPUT_CHUNK)
    );

    let (decoded_all, sizes_all) = decode_in_steps(&combined, combined.len())?;
    assert_eq!(decoded_all, expected);
    assert!(sizes_all.iter().all(|&n| n > 0 && n <= MAX_OUTPUT_CHUNK));
    Ok(())
}

#[test]
fn gzip_decoder_rejects_corrupt_or_truncated_second_member()
-> Result<(), Box<dyn std::error::Error>> {
    let m1 = build_gzip_frame(b"member-one", None, None, None, false)?;
    let m2 = build_gzip_frame(b"member-two", None, None, None, false)?;

    let mut bad_magic = m1.clone();
    bad_magic.extend_from_slice(&[0x00; 10]);
    assert_eq!(
        decode_in_steps(&bad_magic, 7).err(),
        Some("invalid_gzip_header")
    );

    let mut trunc_hdr = m1.clone();
    trunc_hdr.extend_from_slice(m2.get(..5).ok_or("header prefix")?);
    assert_eq!(
        decode_in_steps(&trunc_hdr, 7).err(),
        Some("truncated_gzip_header")
    );

    let mut trunc_trailer = m1.clone();
    trunc_trailer.extend_from_slice(m2.get(..m2.len().saturating_sub(3)).ok_or("trailer cut")?);
    assert_eq!(
        decode_in_steps(&trunc_trailer, 7).err(),
        Some("truncated_gzip_trailer")
    );

    let mut bad_crc = m1;
    let mut m2_bad = m2;
    if let Some(last) = m2_bad.last_mut() {
        *last ^= 0x01;
    }
    bad_crc.extend_from_slice(&m2_bad);
    assert_eq!(
        decode_in_steps(&bad_crc, 7).err(),
        Some("gzip_crc_mismatch")
    );
    Ok(())
}

#[test]
fn gzip_decoder_rejects_bomb_ratio_oversized_header_reserved_flags_and_member_flood()
-> Result<(), Box<dyn std::error::Error>> {
    // 2 MiB of zeros compresses to ~2 KiB -> aborts on decompression ratio cap.
    let bomb = build_gzip_frame(&vec![0_u8; 2 * 1024 * 1024], None, None, None, false)?;
    assert_eq!(
        decode_in_steps(&bomb, 512).err(),
        Some("gzip_ratio_exceeded")
    );

    // Unterminated FNAME exceeding MAX_GZIP_HEADER_FIELD_BYTES fails closed.
    let mut huge_name = vec![
        GZIP_MAGIC_0,
        GZIP_MAGIC_1,
        GZIP_METHOD_DEFLATE,
        FLAG_FNAME,
        0,
        0,
        0,
        0,
        0,
        255,
    ];
    huge_name.resize(huge_name.len() + MAX_GZIP_HEADER_FIELD_BYTES + 8, b'a');
    assert_eq!(
        decode_in_steps(&huge_name, 4096).err(),
        Some("gzip_header_too_large")
    );

    // Reserved FLG bits must be rejected per RFC 1952.
    let mut reserved = build_gzip_frame(b"ok", None, None, None, false)?;
    if let Some(flg) = reserved.get_mut(3) {
        *flg |= 0x20;
    }
    assert_eq!(
        decode_in_steps(&reserved, 64).err(),
        Some("invalid_gzip_header")
    );

    // Concatenated empty-member flood aborts at MAX_GZIP_MEMBERS.
    let empty_member = build_gzip_frame(b"", None, None, None, false)?;
    let mut flood = Vec::with_capacity(empty_member.len() * (MAX_GZIP_MEMBERS + 2));
    for _ in 0..=MAX_GZIP_MEMBERS {
        flood.extend_from_slice(&empty_member);
    }
    assert_eq!(
        decode_in_steps(&flood, 128).err(),
        Some("gzip_too_many_members")
    );
    Ok(())
}
