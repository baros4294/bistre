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

    pub(crate) fn is_done(&self) -> bool {
        matches!(self.stage, Stage::Done)
    }

    /// Produces the next bounded decompressed chunk (`Ok(Some(bytes))`), or `Ok(None)` when more
    /// compressed input is needed (or the stream has finished).
    pub(crate) fn next_output_chunk(&mut self, eof: bool) -> Result<Option<Bytes>, &'static str> {
        loop {
            match &mut self.stage {
                Stage::HeaderFixed(buf) => {
                    if self.pending.is_empty() {
                        return if eof && !buf.is_empty() {
                            Err("truncated_gzip_header")
                        } else {
                            Ok(None)
                        };
                    }
                    while buf.len() < 10 {
                        let Some(b) = self.pending.pop_front() else {
                            return if eof {
                                Err("truncated_gzip_header")
                            } else {
                                Ok(None)
                            };
                        };
                        buf.push(b);
                    }
                    let b0 = buf.first().copied().unwrap_or(0);
                    let b1 = buf.get(1).copied().unwrap_or(0);
                    let cm = buf.get(2).copied().unwrap_or(0);
                    let flags = buf.get(3).copied().unwrap_or(0);
                    if b0 != GZIP_MAGIC_0 || b1 != GZIP_MAGIC_1 || cm != GZIP_METHOD_DEFLATE {
                        return Err("invalid_gzip_header");
                    }
                    self.stage = next_header_stage(flags, FLAG_FEXTRA);
                }
                Stage::HeaderExtraLen { flags, buf } => {
                    let flags = *flags;
                    while buf.len() < 2 {
                        let Some(b) = self.pending.pop_front() else {
                            return if eof {
                                Err("truncated_gzip_header")
                            } else {
                                Ok(None)
                            };
                        };
                        buf.push(b);
                    }
                    let len = u16::from_le_bytes([
                        buf.first().copied().unwrap_or(0),
                        buf.get(1).copied().unwrap_or(0),
                    ]);
                    self.stage = Stage::HeaderExtraData {
                        flags,
                        remaining: usize::from(len),
                    };
                }
                Stage::HeaderExtraData { flags, remaining } => {
                    let flags = *flags;
                    while *remaining > 0 {
                        if self.pending.pop_front().is_none() {
                            return if eof {
                                Err("truncated_gzip_header")
                            } else {
                                Ok(None)
                            };
                        }
                        *remaining -= 1;
                    }
                    self.stage = next_header_stage(flags, FLAG_FNAME);
                }
                Stage::HeaderName { flags } => {
                    let flags = *flags;
                    loop {
                        let Some(b) = self.pending.pop_front() else {
                            return if eof {
                                Err("truncated_gzip_header")
                            } else {
                                Ok(None)
                            };
                        };
                        if b == 0 {
                            self.stage = next_header_stage(flags, FLAG_FCOMMENT);
                            break;
                        }
                    }
                }
                Stage::HeaderComment { flags } => {
                    let flags = *flags;
                    loop {
                        let Some(b) = self.pending.pop_front() else {
                            return if eof {
                                Err("truncated_gzip_header")
                            } else {
                                Ok(None)
                            };
                        };
                        if b == 0 {
                            self.stage = next_header_stage(flags, FLAG_FHCRC);
                            break;
                        }
                    }
                }
                Stage::HeaderCrc { remaining } => {
                    while *remaining > 0 {
                        if self.pending.pop_front().is_none() {
                            return if eof {
                                Err("truncated_gzip_header")
                            } else {
                                Ok(None)
                            };
                        }
                        *remaining -= 1;
                    }
                    self.stage = Stage::Deflate;
                }
                Stage::Deflate => {
                    if let Some(chunk) = self.pump_deflate(eof)? {
                        return Ok(Some(chunk));
                    }
                    if matches!(self.stage, Stage::Deflate) {
                        return Ok(None);
                    }
                }
                Stage::Trailer(buf) => {
                    while buf.len() < 8 {
                        let Some(b) = self.pending.pop_front() else {
                            return if eof {
                                Err("truncated_gzip_trailer")
                            } else {
                                Ok(None)
                            };
                        };
                        buf.push(b);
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
                    self.stage = Stage::Done;
                    return Ok(None);
                }
                Stage::Done => return Ok(None),
            }
        }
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
        let _ = self.pending.drain(..consumed);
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

fn next_header_stage(flags: u8, from_flag: u8) -> Stage {
    if from_flag <= FLAG_FEXTRA && (flags & FLAG_FEXTRA) != 0 {
        return Stage::HeaderExtraLen {
            flags,
            buf: Vec::with_capacity(2),
        };
    }
    if from_flag <= FLAG_FNAME && (flags & FLAG_FNAME) != 0 {
        return Stage::HeaderName { flags };
    }
    if from_flag <= FLAG_FCOMMENT && (flags & FLAG_FCOMMENT) != 0 {
        return Stage::HeaderComment { flags };
    }
    if from_flag <= FLAG_FHCRC && (flags & FLAG_FHCRC) != 0 {
        return Stage::HeaderCrc { remaining: 2 };
    }
    Stage::Deflate
}
