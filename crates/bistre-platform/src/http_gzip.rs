//! Bounded streaming RFC 1952 gzip decoder built directly on `flate2::Decompress` (`miniz_oxide`).
//!
//! Produces decompressed output in small fixed-size chunks so callers enforcing a byte cap
//! (such as `read_body_capped` and `PublicWebTransport`) abort immediately on gzip bombs.

use std::collections::VecDeque;

use bytes::Bytes;
use flate2::{Crc, Decompress, FlushDecompress, Status};

const MAX_OUTPUT_CHUNK: usize = 8 * 1024;
const MAX_GZIP_HEADER_FIELD_BYTES: usize = 64 * 1024;
const MAX_GZIP_MEMBERS: usize = 64;
const MIN_RATIO_CHECK_BYTES: u64 = 1024 * 1024;
const MAX_GZIP_DECOMPRESSION_RATIO: u64 = 100;

const GZIP_MAGIC_0: u8 = 0x1F;
const GZIP_MAGIC_1: u8 = 0x8B;
const GZIP_METHOD_DEFLATE: u8 = 8;
const FLAG_FHCRC: u8 = 0x02;
const FLAG_FEXTRA: u8 = 0x04;
const FLAG_FNAME: u8 = 0x08;
const FLAG_FCOMMENT: u8 = 0x10;
const FLAG_RESERVED_MASK: u8 = 0xE0;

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
    HeaderName { flags: u8, skipped: usize },
    HeaderComment { flags: u8, skipped: usize },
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
    members_seen: usize,
    total_compressed_in: u64,
    total_decompressed_out: u64,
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
            members_seen: 0,
            total_compressed_in: 0,
            total_decompressed_out: 0,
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
        if b0 != GZIP_MAGIC_0
            || b1 != GZIP_MAGIC_1
            || cm != GZIP_METHOD_DEFLATE
            || (flags & FLAG_RESERVED_MASK) != 0
        {
            return Err("invalid_gzip_header");
        }
        self.members_seen = self.members_seen.saturating_add(1);
        if self.members_seen > MAX_GZIP_MEMBERS {
            return Err("gzip_too_many_members");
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
        let (Stage::HeaderName { flags, skipped } | Stage::HeaderComment { flags, skipped }) =
            &mut self.stage
        else {
            return Ok(false);
        };
        let flags = *flags;
        if !skip_cstr(&mut self.pending, skipped, eof)? {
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
        if self.pending.is_empty() && !eof {
            return Ok(None);
        }
        let mut out = vec![0_u8; MAX_OUTPUT_CHUNK];
        let input_slice = self.pending.make_contiguous();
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
        let consumed_u64 = self.decompress.total_in().saturating_sub(before_in);
        let produced_u64 = self.decompress.total_out().saturating_sub(before_out);
        let consumed = usize::try_from(consumed_u64)
            .unwrap_or(input_slice.len())
            .min(self.pending.len());
        let produced = usize::try_from(produced_u64).unwrap_or(0).min(out.len());
        self.pending.drain(..consumed);
        out.truncate(produced);
        self.total_compressed_in = self.total_compressed_in.saturating_add(consumed_u64);
        self.total_decompressed_out = self.total_decompressed_out.saturating_add(produced_u64);
        if self.total_decompressed_out > MIN_RATIO_CHECK_BYTES
            && self.total_decompressed_out
                > self
                    .total_compressed_in
                    .max(1)
                    .saturating_mul(MAX_GZIP_DECOMPRESSION_RATIO)
        {
            return Err("gzip_ratio_exceeded");
        }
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

fn skip_cstr(
    pending: &mut VecDeque<u8>,
    skipped: &mut usize,
    eof: bool,
) -> Result<bool, &'static str> {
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
        *skipped = skipped.saturating_add(1);
        if *skipped > MAX_GZIP_HEADER_FIELD_BYTES {
            return Err("gzip_header_too_large");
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
        return Stage::HeaderName { flags, skipped: 0 };
    }
    if from <= HeaderField::Comment && (flags & FLAG_FCOMMENT) != 0 {
        return Stage::HeaderComment { flags, skipped: 0 };
    }
    if from <= HeaderField::Crc && (flags & FLAG_FHCRC) != 0 {
        return Stage::HeaderCrc { remaining: 2 };
    }
    Stage::Deflate
}

#[cfg(test)]
#[path = "http_gzip_tests.rs"]
mod tests;
