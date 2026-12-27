//! Bounded streaming RFC 1952 gzip decoder built directly on `flate2::Decompress` (`miniz_oxide`).
//!
//! Produces decompressed output in small fixed-size chunks so callers enforcing a byte cap
//! (such as `read_body_capped` and `PublicWebTransport`) abort immediately on gzip bombs.

use std::collections::VecDeque;

use bytes::Bytes;
use flate2::{Crc, Decompress, FlushDecompress, Status};

const MAX_OUTPUT_CHUNK: usize = 8 * 1024;
const GZIP_MAGIC_0: u8 = 0x1F;
const GZIP_MAGIC_1: u8 = 0x8B;
const GZIP_METHOD_DEFLATE: u8 = 8;
const FLAG_FHCRC: u8 = 0x02;
const FLAG_FEXTRA: u8 = 0x04;
const FLAG_FNAME: u8 = 0x08;
const FLAG_FCOMMENT: u8 = 0x10;

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum HeaderField {
    Extra,
    Name,
    Comment,
    Crc,
}

#[derive(Debug)]
enum Stage {
    HeaderFixed(Vec<u8>),
    HeaderExtraLen { flags: u8, buf: Vec<u8> },
    HeaderExtraData { flags: u8, remaining: usize },
    HeaderName { flags: u8 },
    HeaderComment { flags: u8 },
    HeaderCrc { remaining: usize },
    Deflate,
    Trailer(Vec<u8>),
    Done,
}

/// Incremental RFC 1952 gzip decoder yielding bounded output chunks.
pub(crate) struct GzipStreamDecoder {
    stage: Stage,
    decompress: Decompress,
    crc: Crc,
    pending: VecDeque<u8>,
}

impl std::fmt::Debug for GzipStreamDecoder {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("GzipStreamDecoder")
            .field("stage", &self.stage)
            .field("pending_len", &self.pending.len())
            .finish_non_exhaustive()
    }
}

impl GzipStreamDecoder {
    pub(crate) fn new() -> Self {
        Self {
            stage: Stage::HeaderFixed(Vec::with_capacity(10)),
            decompress: Decompress::new(false),
            crc: Crc::new(),
            pending: VecDeque::new(),
        }
    }

    pub(crate) fn push_input(&mut self, bytes: &[u8]) {
        self.pending.extend(bytes);
    }

    #[cfg(test)]
    pub(crate) fn is_done(&self) -> bool {
        matches!(self.stage, Stage::Done)
    }

    /// Produces the next bounded decompressed chunk (`Ok(Some(bytes))`), or `Ok(None)` when more
    /// compressed input is needed (or the stream has finished).
    pub(crate) fn next_output_chunk(&mut self, eof: bool) -> Result<Option<Bytes>, &'static str> {
        loop {
            match self.stage {
                Stage::HeaderFixed(_) => {
                    if !self.advance_fixed_header(eof)? {
                        return Ok(None);
                    }
                }
                Stage::HeaderExtraLen { .. } => {
                    if !self.advance_extra_len(eof)? {
                        return Ok(None);
                    }
                }
                Stage::HeaderExtraData { .. } => {
                    if !self.advance_extra_data(eof)? {
                        return Ok(None);
                    }
                }
                Stage::HeaderName { .. } => {
                    if !self.advance_cstr_field(eof, HeaderField::Comment)? {
                        return Ok(None);
                    }
                }
                Stage::HeaderComment { .. } => {
                    if !self.advance_cstr_field(eof, HeaderField::Crc)? {
                        return Ok(None);
                    }
                }
                Stage::HeaderCrc { .. } => {
                    if !self.advance_header_crc(eof)? {
                        return Ok(None);
                    }
                }
                Stage::Deflate => {
                    if let Some(chunk) = self.pump_deflate(eof)? {
                        return Ok(Some(chunk));
                    }
                    if matches!(self.stage, Stage::Deflate) {
                        return Ok(None);
                    }
                }
                Stage::Trailer(_) => {
                    if !self.advance_trailer(eof)? {
                        return Ok(None);
                    }
                }
                Stage::Done => return Ok(None),
            }
        }
    }

    fn advance_fixed_header(&mut self, eof: bool) -> Result<bool, &'static str> {
        let Stage::HeaderFixed(buf) = &mut self.stage else {
            return Ok(false);
        };
        if self.pending.is_empty() {
            if eof {
                if !buf.is_empty() {
                    return Err("truncated_gzip_header");
                }
                self.stage = Stage::Done;
            }
            return Ok(false);
        }
        if !fill_bytes(&mut self.pending, buf, 10, eof, "truncated_gzip_header")? {
            return Ok(false);
        }
        let b0 = buf.first().copied().unwrap_or(0);
        let b1 = buf.get(1).copied().unwrap_or(0);
        let cm = buf.get(2).copied().unwrap_or(0);
        let flags = buf.get(3).copied().unwrap_or(0);
        if b0 != GZIP_MAGIC_0 || b1 != GZIP_MAGIC_1 || cm != GZIP_METHOD_DEFLATE {
            return Err("invalid_gzip_header");
        }
        self.stage = next_header_stage(flags, HeaderField::Extra);
        Ok(true)
    }

    fn advance_extra_len(&mut self, eof: bool) -> Result<bool, &'static str> {
        let Stage::HeaderExtraLen { flags, buf } = &mut self.stage else {
            return Ok(false);
        };
        let flags = *flags;
        if !fill_bytes(&mut self.pending, buf, 2, eof, "truncated_gzip_header")? {
            return Ok(false);
        }
        let len = u16::from_le_bytes([
            buf.first().copied().unwrap_or(0),
            buf.get(1).copied().unwrap_or(0),
        ]);
        self.stage = Stage::HeaderExtraData {
            flags,
            remaining: usize::from(len),
        };
        Ok(true)
    }

    fn advance_extra_data(&mut self, eof: bool) -> Result<bool, &'static str> {
        let Stage::HeaderExtraData { flags, remaining } = &mut self.stage else {
            return Ok(false);
        };
        let flags = *flags;
        if !skip_bytes(&mut self.pending, remaining, eof)? {
            return Ok(false);
        }
        self.stage = next_header_stage(flags, HeaderField::Name);
        Ok(true)
    }

    fn advance_cstr_field(
        &mut self,
        eof: bool,
        next_field: HeaderField,
    ) -> Result<bool, &'static str> {
        let (Stage::HeaderName { flags } | Stage::HeaderComment { flags }) = self.stage else {
            return Ok(false);
        };
        if !skip_cstr(&mut self.pending, eof)? {
            return Ok(false);
        }
        self.stage = next_header_stage(flags, next_field);
        Ok(true)
    }

    fn advance_header_crc(&mut self, eof: bool) -> Result<bool, &'static str> {
        let Stage::HeaderCrc { remaining } = &mut self.stage else {
            return Ok(false);
        };
        if !skip_bytes(&mut self.pending, remaining, eof)? {
            return Ok(false);
        }
        self.stage = Stage::Deflate;
        Ok(true)
    }

    fn advance_trailer(&mut self, eof: bool) -> Result<bool, &'static str> {
        let Stage::Trailer(buf) = &mut self.stage else {
            return Ok(false);
        };
        if !fill_bytes(&mut self.pending, buf, 8, eof, "truncated_gzip_trailer")? {
            return Ok(false);
        }
        let expected_crc = u32::from_le_bytes([
            buf.first().copied().unwrap_or(0),
            buf.get(1).copied().unwrap_or(0),
            buf.get(2).copied().unwrap_or(0),
            buf.get(3).copied().unwrap_or(0),
        ]);
        let expected_isize = u32::from_le_bytes([
            buf.get(4).copied().unwrap_or(0),
            buf.get(5).copied().unwrap_or(0),
            buf.get(6).copied().unwrap_or(0),
            buf.get(7).copied().unwrap_or(0),
        ]);
        if expected_crc != self.crc.sum() || expected_isize != self.crc.amount() {
            return Err("gzip_crc_mismatch");
        }
        self.decompress.reset(false);
        self.crc.reset();
        self.stage = Stage::HeaderFixed(Vec::with_capacity(10));
        Ok(true)
    }

    fn pump_deflate(&mut self, eof: bool) -> Result<Option<Bytes>, &'static str> {
        let mut out = vec![0_u8; MAX_OUTPUT_CHUNK];
        let input_slice = self.pending.make_contiguous();
        if input_slice.is_empty() && !eof {
            return Ok(None);
        }
        let before_in = self.decompress.total_in();
        let before_out = self.decompress.total_out();
        let flush = if eof {
            FlushDecompress::Finish
        } else {
            FlushDecompress::None
        };
        let status = self
            .decompress
            .decompress(input_slice, &mut out, flush)
            .map_err(|_| "gzip_corrupt_stream")?;
        let consumed = usize::try_from(self.decompress.total_in().saturating_sub(before_in))
            .unwrap_or(input_slice.len());
        let produced =
            usize::try_from(self.decompress.total_out().saturating_sub(before_out)).unwrap_or(0);
        self.pending.drain(..consumed);
        out.truncate(produced);
        if produced > 0 {
            self.crc.update(&out);
        }
        if status == Status::StreamEnd {
            self.stage = Stage::Trailer(Vec::with_capacity(8));
        } else if eof && produced == 0 && consumed == 0 {
            return Err("truncated_gzip_stream");
        }
        if produced > 0 {
            Ok(Some(Bytes::from(out)))
        } else {
            Ok(None)
        }
    }
}

fn fill_bytes(
    pending: &mut VecDeque<u8>,
    buf: &mut Vec<u8>,
    target: usize,
    eof: bool,
    err: &'static str,
) -> Result<bool, &'static str> {
    while buf.len() < target {
        let Some(b) = pending.pop_front() else {
            return if eof { Err(err) } else { Ok(false) };
        };
        buf.push(b);
    }
    Ok(true)
}

fn skip_bytes(
    pending: &mut VecDeque<u8>,
    remaining: &mut usize,
    eof: bool,
) -> Result<bool, &'static str> {
    while *remaining > 0 {
        if pending.pop_front().is_none() {
            return if eof {
                Err("truncated_gzip_header")
            } else {
                Ok(false)
            };
        }
        *remaining -= 1;
    }
    Ok(true)
}

fn skip_cstr(pending: &mut VecDeque<u8>, eof: bool) -> Result<bool, &'static str> {
    loop {
        let Some(b) = pending.pop_front() else {
            return if eof {
                Err("truncated_gzip_header")
            } else {
                Ok(false)
            };
        };
        if b == 0 {
            return Ok(true);
        }
    }
}

fn next_header_stage(flags: u8, from: HeaderField) -> Stage {
    if from <= HeaderField::Extra && (flags & FLAG_FEXTRA) != 0 {
        return Stage::HeaderExtraLen {
            flags,
            buf: Vec::with_capacity(2),
        };
    }
    if from <= HeaderField::Name && (flags & FLAG_FNAME) != 0 {
        return Stage::HeaderName { flags };
    }
    if from <= HeaderField::Comment && (flags & FLAG_FCOMMENT) != 0 {
        return Stage::HeaderComment { flags };
    }
    if from <= HeaderField::Crc && (flags & FLAG_FHCRC) != 0 {
        return Stage::HeaderCrc { remaining: 2 };
    }
    Stage::Deflate
}

#[cfg(test)]
mod tests {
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
    fn gzip_decoder_rejects_truncated_headers_and_trailers()
    -> Result<(), Box<dyn std::error::Error>> {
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
}
