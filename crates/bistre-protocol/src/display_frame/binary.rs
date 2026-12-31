//! Compact little-endian binary wire codec for [`DisplayFrame`], [`DisplayFrameDelta`],
//! and [`DiffDisplayFrame`]. Eliminates JSON serialization and `Map<String, Object?>`
//! allocations across the hot FFI boundary.

use crate::binary_ipc::{BinReader, BinWriter, WireErr, WireResult, frame_len_err};
use crate::{BistreError, BistreResult, DiagnosticKey, MarkdownTableAlignment};

use super::binary_blocks::{read_block, read_blocks, write_block, write_blocks};
use super::{
    CalloutKind, DiffDisplayFrame, DiffLine, DiffLineKind, DisplayFrame, DisplayFrameDelta,
    DisplayFrameOp, DisplayRunKind, SplitDiffRow, TextDir,
};

const BIN_WIRE_VERSION: u8 = 1;

#[cold]
#[inline(never)]
fn decode_err() -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, "display_frame_bin")
}

pub(super) const fn text_dir_to_u8(d: TextDir) -> u8 {
    match d {
        TextDir::Auto => 0,
        TextDir::Ltr => 1,
        TextDir::Rtl => 2,
        TextDir::Unknown => 3,
    }
}

pub(super) const fn text_dir_from_u8(v: u8) -> TextDir {
    match v {
        0 => TextDir::Auto,
        1 => TextDir::Ltr,
        2 => TextDir::Rtl,
        _ => TextDir::Unknown,
    }
}

pub(super) const fn callout_to_u8(c: Option<CalloutKind>) -> u8 {
    match c {
        None => 0,
        Some(CalloutKind::Note) => 1,
        Some(CalloutKind::Tip) => 2,
        Some(CalloutKind::Important) => 3,
        Some(CalloutKind::Warning) => 4,
        Some(CalloutKind::Caution) => 5,
        Some(CalloutKind::Unknown) => 6,
    }
}

pub(super) const fn callout_from_u8(v: u8) -> Option<CalloutKind> {
    match v {
        0 => None,
        1 => Some(CalloutKind::Note),
        2 => Some(CalloutKind::Tip),
        3 => Some(CalloutKind::Important),
        4 => Some(CalloutKind::Warning),
        5 => Some(CalloutKind::Caution),
        _ => Some(CalloutKind::Unknown),
    }
}

pub(super) const fn run_kind_to_u8(k: DisplayRunKind) -> u8 {
    match k {
        DisplayRunKind::Text => 0,
        DisplayRunKind::Code => 1,
        DisplayRunKind::Latex => 2,
        DisplayRunKind::Link => 3,
        DisplayRunKind::Image => 4,
        DisplayRunKind::SoftBreak => 5,
        DisplayRunKind::HardBreak => 6,
        DisplayRunKind::Unknown => 7,
    }
}

pub(super) const fn run_kind_from_u8(v: u8) -> DisplayRunKind {
    match v {
        0 => DisplayRunKind::Text,
        1 => DisplayRunKind::Code,
        2 => DisplayRunKind::Latex,
        3 => DisplayRunKind::Link,
        4 => DisplayRunKind::Image,
        5 => DisplayRunKind::SoftBreak,
        6 => DisplayRunKind::HardBreak,
        _ => DisplayRunKind::Unknown,
    }
}

const fn diff_kind_to_u8(k: DiffLineKind) -> u8 {
    match k {
        DiffLineKind::Header => 0,
        DiffLineKind::Hunk => 1,
        DiffLineKind::Added => 2,
        DiffLineKind::Removed => 3,
        DiffLineKind::Context => 4,
        DiffLineKind::Unknown => 5,
    }
}

const fn diff_kind_from_u8(v: u8) -> DiffLineKind {
    match v {
        0 => DiffLineKind::Header,
        1 => DiffLineKind::Hunk,
        2 => DiffLineKind::Added,
        3 => DiffLineKind::Removed,
        4 => DiffLineKind::Context,
        _ => DiffLineKind::Unknown,
    }
}

pub(super) const fn align_to_u8(a: MarkdownTableAlignment) -> u8 {
    match a {
        MarkdownTableAlignment::None => 0,
        MarkdownTableAlignment::Left => 1,
        MarkdownTableAlignment::Center => 2,
        MarkdownTableAlignment::Right => 3,
        MarkdownTableAlignment::Unknown => 4,
    }
}

pub(super) const fn align_from_u8(v: u8) -> MarkdownTableAlignment {
    match v {
        0 => MarkdownTableAlignment::None,
        1 => MarkdownTableAlignment::Left,
        2 => MarkdownTableAlignment::Center,
        3 => MarkdownTableAlignment::Right,
        _ => MarkdownTableAlignment::Unknown,
    }
}

pub(super) fn write_diff_body(w: &mut BinWriter<'_>, frame: &DiffDisplayFrame) -> WireResult<()> {
    w.write_u32(frame.schema_version);
    w.write_u32(frame.added);
    w.write_u32(frame.removed);
    w.opt_str(frame.line_range.as_deref())?;
    w.slice(&frame.lines, |w, line| {
        w.write_u8(diff_kind_to_u8(line.kind));
        w.str(&line.text)
    })?;
    w.slice(&frame.split_rows, |w, row| {
        w.opt_str(row.left.as_deref())?;
        w.opt_str(row.right.as_deref())?;
        w.write_u8(diff_kind_to_u8(row.left_kind));
        w.write_u8(diff_kind_to_u8(row.right_kind));
        w.write_bool(row.is_header);
        Ok(())
    })
}

pub(super) fn read_diff_body(r: &mut BinReader<'_>) -> WireResult<DiffDisplayFrame> {
    let schema_version = r.u32()?;
    let added = r.u32()?;
    let removed = r.u32()?;
    let line_range = r.opt_string()?;
    let lines = r.vec_capped(128, |r| {
        Ok(DiffLine {
            kind: diff_kind_from_u8(r.u8()?),
            text: r.string()?,
        })
    })?;
    let split_rows = r.vec_capped(128, |r| {
        Ok(SplitDiffRow {
            left: r.opt_string()?,
            right: r.opt_string()?,
            left_kind: diff_kind_from_u8(r.u8()?),
            right_kind: diff_kind_from_u8(r.u8()?),
            is_header: r.bool()?,
        })
    })?;
    Ok(DiffDisplayFrame {
        schema_version,
        added,
        removed,
        line_range,
        lines,
        split_rows,
    })
}

/// Encodes a [`DisplayFrame`] into compact little-endian binary bytes.
pub fn encode_display_frame(frame: &DisplayFrame) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(64);
    let mut w = BinWriter::new(&mut out);
    w.write_u8(BIN_WIRE_VERSION);
    w.write_u32(frame.schema_version);
    w.write_u64(frame.frame_seq);
    w.write_u8(text_dir_to_u8(frame.content_dir));
    write_blocks(&mut w, &frame.blocks).map_err(|_| frame_len_err())?;
    Ok(out)
}

fn decode_display_frame_wire(bytes: &[u8]) -> WireResult<DisplayFrame> {
    let mut r = BinReader::new(bytes);
    if r.u8()? != BIN_WIRE_VERSION {
        return Err(WireErr);
    }
    let schema_version = r.u32()?;
    let frame_seq = r.u64()?;
    let content_dir = text_dir_from_u8(r.u8()?);
    let blocks = read_blocks(&mut r)?;
    r.finish_ok()?;
    Ok(DisplayFrame {
        schema_version,
        frame_seq,
        content_dir,
        blocks,
    })
}

/// Decodes a [`DisplayFrame`] from compact little-endian binary bytes.
pub fn decode_display_frame(bytes: &[u8]) -> BistreResult<DisplayFrame> {
    decode_display_frame_wire(bytes).map_err(|_| decode_err())
}

/// Encodes a [`DiffDisplayFrame`] into compact little-endian binary bytes.
pub fn encode_diff_display_frame(frame: &DiffDisplayFrame) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(64);
    let mut w = BinWriter::new(&mut out);
    w.write_u8(BIN_WIRE_VERSION);
    write_diff_body(&mut w, frame).map_err(|_| frame_len_err())?;
    Ok(out)
}

fn decode_diff_display_frame_wire(bytes: &[u8]) -> WireResult<DiffDisplayFrame> {
    let mut r = BinReader::new(bytes);
    if r.u8()? != BIN_WIRE_VERSION {
        return Err(WireErr);
    }
    let frame = read_diff_body(&mut r)?;
    r.finish_ok()?;
    Ok(frame)
}

/// Decodes a [`DiffDisplayFrame`] from compact little-endian binary bytes.
pub fn decode_diff_display_frame(bytes: &[u8]) -> BistreResult<DiffDisplayFrame> {
    decode_diff_display_frame_wire(bytes).map_err(|_| decode_err())
}

fn write_delta_op(w: &mut BinWriter<'_>, op: &DisplayFrameOp) -> WireResult<()> {
    match op {
        DisplayFrameOp::Append { block } => {
            w.write_u8(0);
            write_block(w, block)
        }
        DisplayFrameOp::Patch { id, block } => {
            w.write_u8(1);
            w.str(id)?;
            write_block(w, block)
        }
        DisplayFrameOp::Replace { blocks } => {
            w.write_u8(2);
            write_blocks(w, blocks)
        }
        DisplayFrameOp::Truncate { keep_count } => {
            w.write_u8(3);
            w.write_u32(u32::try_from(*keep_count).unwrap_or(u32::MAX));
            Ok(())
        }
        DisplayFrameOp::Unknown => {
            w.write_u8(4);
            Ok(())
        }
    }
}

fn read_delta_op(r: &mut BinReader<'_>) -> WireResult<DisplayFrameOp> {
    match r.u8()? {
        0 => Ok(DisplayFrameOp::Append {
            block: read_block(r)?,
        }),
        1 => Ok(DisplayFrameOp::Patch {
            id: r.string()?,
            block: read_block(r)?,
        }),
        2 => Ok(DisplayFrameOp::Replace {
            blocks: read_blocks(r)?,
        }),
        3 => Ok(DisplayFrameOp::Truncate {
            keep_count: r.usize_u32()?,
        }),
        4 => Ok(DisplayFrameOp::Unknown),
        _ => Err(WireErr),
    }
}

/// Encodes a [`DisplayFrameDelta`] into `out` (clearing it first), reusing its allocation.
pub fn encode_display_frame_delta_into(
    delta: &DisplayFrameDelta,
    out: &mut Vec<u8>,
) -> BistreResult<()> {
    out.clear();
    let mut w = BinWriter::new(out);
    w.write_u8(BIN_WIRE_VERSION);
    w.write_u32(delta.schema_version);
    w.write_u64(delta.frame_seq);
    w.write_u8(text_dir_to_u8(delta.content_dir));
    w.write_u32(u32::try_from(delta.committed_count).unwrap_or(u32::MAX));
    w.write_u32(u32::try_from(delta.committed_utf16_offset).unwrap_or(u32::MAX));
    w.write_u32(u32::try_from(delta.tail_slice_len).unwrap_or(u32::MAX));
    w.slice(&delta.ops, write_delta_op)
        .map_err(|_| frame_len_err())
}

/// Encodes a [`DisplayFrameDelta`] into compact little-endian binary bytes.
pub fn encode_display_frame_delta(delta: &DisplayFrameDelta) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(64);
    encode_display_frame_delta_into(delta, &mut out)?;
    Ok(out)
}

fn decode_display_frame_delta_wire(bytes: &[u8]) -> WireResult<DisplayFrameDelta> {
    let mut r = BinReader::new(bytes);
    if r.u8()? != BIN_WIRE_VERSION {
        return Err(WireErr);
    }
    let schema_version = r.u32()?;
    let frame_seq = r.u64()?;
    let content_dir = text_dir_from_u8(r.u8()?);
    let committed_count = r.usize_u32()?;
    let committed_utf16_offset = r.usize_u32()?;
    let tail_slice_len = r.usize_u32()?;
    let ops = r.vec_capped(32, read_delta_op)?;
    r.finish_ok()?;
    Ok(DisplayFrameDelta {
        schema_version,
        frame_seq,
        content_dir,
        ops,
        committed_count,
        committed_utf16_offset,
        tail_slice_len,
    })
}

/// Decodes a [`DisplayFrameDelta`] from compact little-endian binary bytes.
pub fn decode_display_frame_delta(bytes: &[u8]) -> BistreResult<DisplayFrameDelta> {
    decode_display_frame_delta_wire(bytes).map_err(|_| decode_err())
}
