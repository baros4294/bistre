//! Compact little-endian binary wire codec for [`DisplayFrame`], [`DisplayFrameDelta`],
//! and [`DiffDisplayFrame`]. Eliminates JSON serialization and `Map<String, Object?>`
//! allocations across the hot FFI boundary.

use crate::binary_ipc::{BinReader, BinWriter, MAX_BINARY_ARRAY_ITEMS};
use crate::{BistreError, BistreResult, DiagnosticKey, MarkdownTableAlignment};

use super::{
    CalloutKind, DiffDisplayFrame, DiffLine, DiffLineKind, DisplayBlock, DisplayBlockKind,
    DisplayFrame, DisplayFrameDelta, DisplayFrameOp, DisplayListItem, DisplayRun, DisplayRunKind,
    DisplayTableCell, SplitDiffRow, TextDir,
};

const BIN_WIRE_VERSION: u8 = 1;

fn decode_err() -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, "display_frame_bin")
}

fn read_len(r: &mut BinReader<'_>) -> BistreResult<usize> {
    let n = usize::try_from(r.read_u32()?).map_err(|_| decode_err())?;
    if n > MAX_BINARY_ARRAY_ITEMS {
        return Err(decode_err());
    }
    Ok(n)
}

fn write_len(w: &mut BinWriter<'_>, len: usize) -> BistreResult<()> {
    let n = u32::try_from(len).map_err(|_| decode_err())?;
    w.write_u32(n);
    Ok(())
}

const fn text_dir_to_u8(d: TextDir) -> u8 {
    match d {
        TextDir::Auto => 0,
        TextDir::Ltr => 1,
        TextDir::Rtl => 2,
        TextDir::Unknown => 3,
    }
}

const fn text_dir_from_u8(v: u8) -> TextDir {
    match v {
        0 => TextDir::Auto,
        1 => TextDir::Ltr,
        2 => TextDir::Rtl,
        _ => TextDir::Unknown,
    }
}

const fn callout_to_u8(c: Option<CalloutKind>) -> u8 {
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

const fn callout_from_u8(v: u8) -> Option<CalloutKind> {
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

const fn run_kind_to_u8(k: DisplayRunKind) -> u8 {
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

const fn run_kind_from_u8(v: u8) -> DisplayRunKind {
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

const fn align_to_u8(a: MarkdownTableAlignment) -> u8 {
    match a {
        MarkdownTableAlignment::None => 0,
        MarkdownTableAlignment::Left => 1,
        MarkdownTableAlignment::Center => 2,
        MarkdownTableAlignment::Right => 3,
        MarkdownTableAlignment::Unknown => 4,
    }
}

const fn align_from_u8(v: u8) -> MarkdownTableAlignment {
    match v {
        0 => MarkdownTableAlignment::None,
        1 => MarkdownTableAlignment::Left,
        2 => MarkdownTableAlignment::Center,
        3 => MarkdownTableAlignment::Right,
        _ => MarkdownTableAlignment::Unknown,
    }
}

fn write_runs(w: &mut BinWriter<'_>, runs: &[DisplayRun]) -> BistreResult<()> {
    write_len(w, runs.len())?;
    for run in runs {
        w.write_u8(run_kind_to_u8(run.kind));
        w.write_u8(run.style);
        w.write_str(&run.text)?;
        w.write_opt_str(run.url.as_deref())?;
        w.write_opt_str(run.title.as_deref())?;
    }
    Ok(())
}

fn read_runs(r: &mut BinReader<'_>) -> BistreResult<Vec<DisplayRun>> {
    let n = read_len(r)?;
    let mut out = Vec::with_capacity(n.min(64));
    for _ in 0..n {
        let kind = run_kind_from_u8(r.read_u8()?);
        let style = r.read_u8()?;
        let text = r.read_string()?;
        let url = r.read_opt_string()?;
        let title = r.read_opt_string()?;
        out.push(DisplayRun {
            kind,
            text,
            style,
            url,
            title,
        });
    }
    Ok(out)
}

fn write_table_cell(w: &mut BinWriter<'_>, cell: &DisplayTableCell) -> BistreResult<()> {
    w.write_u8(text_dir_to_u8(cell.dir));
    w.write_str(&cell.plain)?;
    write_runs(w, &cell.runs)
}

fn read_table_cell(r: &mut BinReader<'_>) -> BistreResult<DisplayTableCell> {
    let dir = text_dir_from_u8(r.read_u8()?);
    let plain = r.read_string()?;
    let runs = read_runs(r)?;
    Ok(DisplayTableCell { runs, plain, dir })
}

fn write_diff_body(w: &mut BinWriter<'_>, frame: &DiffDisplayFrame) -> BistreResult<()> {
    w.write_u32(frame.schema_version);
    w.write_u32(frame.added);
    w.write_u32(frame.removed);
    w.write_opt_str(frame.line_range.as_deref())?;
    write_len(w, frame.lines.len())?;
    for line in &frame.lines {
        w.write_u8(diff_kind_to_u8(line.kind));
        w.write_str(&line.text)?;
    }
    write_len(w, frame.split_rows.len())?;
    for row in &frame.split_rows {
        w.write_opt_str(row.left.as_deref())?;
        w.write_opt_str(row.right.as_deref())?;
        w.write_u8(diff_kind_to_u8(row.left_kind));
        w.write_u8(diff_kind_to_u8(row.right_kind));
        w.write_bool(row.is_header);
    }
    Ok(())
}

fn read_diff_body(r: &mut BinReader<'_>) -> BistreResult<DiffDisplayFrame> {
    let schema_version = r.read_u32()?;
    let added = r.read_u32()?;
    let removed = r.read_u32()?;
    let line_range = r.read_opt_string()?;
    let line_count = read_len(r)?;
    let mut lines = Vec::with_capacity(line_count.min(128));
    for _ in 0..line_count {
        let kind = diff_kind_from_u8(r.read_u8()?);
        let text = r.read_string()?;
        lines.push(DiffLine { kind, text });
    }
    let row_count = read_len(r)?;
    let mut split_rows = Vec::with_capacity(row_count.min(128));
    for _ in 0..row_count {
        let left = r.read_opt_string()?;
        let right = r.read_opt_string()?;
        let left_kind = diff_kind_from_u8(r.read_u8()?);
        let right_kind = diff_kind_from_u8(r.read_u8()?);
        let is_header = r.read_bool()?;
        split_rows.push(SplitDiffRow {
            left,
            right,
            left_kind,
            right_kind,
            is_header,
        });
    }
    Ok(DiffDisplayFrame {
        schema_version,
        added,
        removed,
        line_range,
        lines,
        split_rows,
    })
}

fn write_blocks(w: &mut BinWriter<'_>, blocks: &[DisplayBlock]) -> BistreResult<()> {
    write_len(w, blocks.len())?;
    for block in blocks {
        write_block(w, block)?;
    }
    Ok(())
}

fn write_block(w: &mut BinWriter<'_>, block: &DisplayBlock) -> BistreResult<()> {
    w.write_str(&block.id)?;
    match &block.kind {
        DisplayBlockKind::Heading {
            level,
            dir,
            runs,
            plain,
        } => {
            w.write_u8(0);
            w.write_u8(*level);
            w.write_u8(text_dir_to_u8(*dir));
            w.write_str(plain)?;
            write_runs(w, runs)?;
        }
        DisplayBlockKind::Paragraph { dir, runs, plain } => {
            w.write_u8(1);
            w.write_u8(text_dir_to_u8(*dir));
            w.write_str(plain)?;
            write_runs(w, runs)?;
        }
        DisplayBlockKind::CodeBlock {
            language,
            code,
            line_count,
            is_open,
            is_svg,
            code_start_utf16,
            code_end_utf16,
        } => {
            w.write_u8(2);
            w.write_str(language)?;
            w.write_str(code)?;
            w.write_u32(*line_count);
            w.write_bool(*is_open);
            w.write_bool(*is_svg);
            w.write_u32(u32::try_from(*code_start_utf16).unwrap_or(u32::MAX));
            w.write_u32(u32::try_from(*code_end_utf16).unwrap_or(u32::MAX));
        }
        DisplayBlockKind::DiffBlock { frame } => {
            w.write_u8(3);
            write_diff_body(w, frame)?;
        }
        DisplayBlockKind::Mermaid { source } => {
            w.write_u8(4);
            w.write_str(source)?;
        }
        DisplayBlockKind::Svg { source } => {
            w.write_u8(5);
            w.write_str(source)?;
        }
        DisplayBlockKind::Latex { expression } => {
            w.write_u8(6);
            w.write_str(expression)?;
        }
        DisplayBlockKind::BlockQuote { callout, blocks } => {
            w.write_u8(7);
            w.write_u8(callout_to_u8(*callout));
            write_blocks(w, blocks)?;
        }
        DisplayBlockKind::Details { summary, blocks } => {
            w.write_u8(8);
            w.write_str(summary)?;
            write_blocks(w, blocks)?;
        }
        DisplayBlockKind::List {
            ordered,
            start,
            items,
        } => {
            w.write_u8(9);
            w.write_bool(*ordered);
            w.write_u64(*start);
            write_len(w, items.len())?;
            for item in items {
                let checked_tag = match item.checked {
                    None => 0,
                    Some(false) => 1,
                    Some(true) => 2,
                };
                w.write_u8(checked_tag);
                write_blocks(w, &item.blocks)?;
            }
        }
        DisplayBlockKind::Table {
            alignments,
            header,
            rows,
            csv,
            markdown,
        } => {
            w.write_u8(10);
            write_len(w, alignments.len())?;
            for &a in alignments {
                w.write_u8(align_to_u8(a));
            }
            write_len(w, header.len())?;
            for cell in header {
                write_table_cell(w, cell)?;
            }
            write_len(w, rows.len())?;
            for row in rows {
                write_len(w, row.len())?;
                for cell in row {
                    write_table_cell(w, cell)?;
                }
            }
            w.write_str(csv)?;
            w.write_str(markdown)?;
        }
        DisplayBlockKind::Divider => w.write_u8(11),
        DisplayBlockKind::Unknown => w.write_u8(12),
    }
    Ok(())
}

fn read_blocks(r: &mut BinReader<'_>) -> BistreResult<Vec<DisplayBlock>> {
    let n = read_len(r)?;
    let mut out = Vec::with_capacity(n.min(64));
    for _ in 0..n {
        out.push(read_block(r)?);
    }
    Ok(out)
}

fn read_table_block(r: &mut BinReader<'_>) -> BistreResult<DisplayBlockKind> {
    let align_len = read_len(r)?;
    let mut alignments = Vec::with_capacity(align_len.min(32));
    for _ in 0..align_len {
        alignments.push(align_from_u8(r.read_u8()?));
    }
    let header_len = read_len(r)?;
    let mut header = Vec::with_capacity(header_len.min(32));
    for _ in 0..header_len {
        header.push(read_table_cell(r)?);
    }
    let row_len = read_len(r)?;
    let mut rows = Vec::with_capacity(row_len.min(64));
    for _ in 0..row_len {
        let cell_len = read_len(r)?;
        let mut row = Vec::with_capacity(cell_len.min(32));
        for _ in 0..cell_len {
            row.push(read_table_cell(r)?);
        }
        rows.push(row);
    }
    let csv = r.read_string()?;
    let markdown = r.read_string()?;
    Ok(DisplayBlockKind::Table {
        alignments,
        header,
        rows,
        csv,
        markdown,
    })
}

fn read_list_block(r: &mut BinReader<'_>) -> BistreResult<DisplayBlockKind> {
    let ordered = r.read_bool()?;
    let start = r.read_u64()?;
    let item_len = read_len(r)?;
    let mut items = Vec::with_capacity(item_len.min(32));
    for _ in 0..item_len {
        let checked = match r.read_u8()? {
            0 => None,
            1 => Some(false),
            2 => Some(true),
            _ => return Err(decode_err()),
        };
        let blocks = read_blocks(r)?;
        items.push(DisplayListItem { checked, blocks });
    }
    Ok(DisplayBlockKind::List {
        ordered,
        start,
        items,
    })
}

fn read_block(r: &mut BinReader<'_>) -> BistreResult<DisplayBlock> {
    let id = r.read_string()?;
    let kind = match r.read_u8()? {
        0 => DisplayBlockKind::Heading {
            level: r.read_u8()?,
            dir: text_dir_from_u8(r.read_u8()?),
            plain: r.read_string()?,
            runs: read_runs(r)?,
        },
        1 => DisplayBlockKind::Paragraph {
            dir: text_dir_from_u8(r.read_u8()?),
            plain: r.read_string()?,
            runs: read_runs(r)?,
        },
        2 => DisplayBlockKind::CodeBlock {
            language: r.read_string()?,
            code: r.read_string()?,
            line_count: r.read_u32()?,
            is_open: r.read_bool()?,
            is_svg: r.read_bool()?,
            code_start_utf16: usize::try_from(r.read_u32()?).map_err(|_| decode_err())?,
            code_end_utf16: usize::try_from(r.read_u32()?).map_err(|_| decode_err())?,
        },
        3 => DisplayBlockKind::DiffBlock {
            frame: read_diff_body(r)?,
        },
        4 => DisplayBlockKind::Mermaid {
            source: r.read_string()?,
        },
        5 => DisplayBlockKind::Svg {
            source: r.read_string()?,
        },
        6 => DisplayBlockKind::Latex {
            expression: r.read_string()?,
        },
        7 => DisplayBlockKind::BlockQuote {
            callout: callout_from_u8(r.read_u8()?),
            blocks: read_blocks(r)?,
        },
        8 => DisplayBlockKind::Details {
            summary: r.read_string()?,
            blocks: read_blocks(r)?,
        },
        9 => read_list_block(r)?,
        10 => read_table_block(r)?,
        11 => DisplayBlockKind::Divider,
        12 => DisplayBlockKind::Unknown,
        _ => return Err(decode_err()),
    };
    Ok(DisplayBlock { id, kind })
}

/// Encodes a [`DisplayFrame`] into compact little-endian binary bytes.
pub fn encode_display_frame(frame: &DisplayFrame) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(64);
    let mut w = BinWriter::new(&mut out);
    w.write_u8(BIN_WIRE_VERSION);
    w.write_u32(frame.schema_version);
    w.write_u64(frame.frame_seq);
    w.write_u8(text_dir_to_u8(frame.content_dir));
    write_blocks(&mut w, &frame.blocks)?;
    Ok(out)
}

/// Decodes a [`DisplayFrame`] from compact little-endian binary bytes.
pub fn decode_display_frame(bytes: &[u8]) -> BistreResult<DisplayFrame> {
    let mut r = BinReader::new(bytes);
    if r.read_u8()? != BIN_WIRE_VERSION {
        return Err(decode_err());
    }
    let schema_version = r.read_u32()?;
    let frame_seq = r.read_u64()?;
    let content_dir = text_dir_from_u8(r.read_u8()?);
    let blocks = read_blocks(&mut r)?;
    r.finish()?;
    Ok(DisplayFrame {
        schema_version,
        frame_seq,
        content_dir,
        blocks,
    })
}

/// Encodes a [`DiffDisplayFrame`] into compact little-endian binary bytes.
pub fn encode_diff_display_frame(frame: &DiffDisplayFrame) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(64);
    let mut w = BinWriter::new(&mut out);
    w.write_u8(BIN_WIRE_VERSION);
    write_diff_body(&mut w, frame)?;
    Ok(out)
}

/// Decodes a [`DiffDisplayFrame`] from compact little-endian binary bytes.
pub fn decode_diff_display_frame(bytes: &[u8]) -> BistreResult<DiffDisplayFrame> {
    let mut r = BinReader::new(bytes);
    if r.read_u8()? != BIN_WIRE_VERSION {
        return Err(decode_err());
    }
    let frame = read_diff_body(&mut r)?;
    r.finish()?;
    Ok(frame)
}

/// Encodes a [`DisplayFrameDelta`] into compact little-endian binary bytes.
pub fn encode_display_frame_delta(delta: &DisplayFrameDelta) -> BistreResult<Vec<u8>> {
    let mut out = Vec::with_capacity(64);
    let mut w = BinWriter::new(&mut out);
    w.write_u8(BIN_WIRE_VERSION);
    w.write_u32(delta.schema_version);
    w.write_u64(delta.frame_seq);
    w.write_u8(text_dir_to_u8(delta.content_dir));
    w.write_u32(u32::try_from(delta.committed_count).unwrap_or(u32::MAX));
    w.write_u32(u32::try_from(delta.committed_utf16_offset).unwrap_or(u32::MAX));
    w.write_u32(u32::try_from(delta.tail_slice_len).unwrap_or(u32::MAX));
    write_len(&mut w, delta.ops.len())?;
    for op in &delta.ops {
        match op {
            DisplayFrameOp::Append { block } => {
                w.write_u8(0);
                write_block(&mut w, block)?;
            }
            DisplayFrameOp::Patch { id, block } => {
                w.write_u8(1);
                w.write_str(id)?;
                write_block(&mut w, block)?;
            }
            DisplayFrameOp::Replace { blocks } => {
                w.write_u8(2);
                write_blocks(&mut w, blocks)?;
            }
            DisplayFrameOp::Truncate { keep_count } => {
                w.write_u8(3);
                w.write_u32(u32::try_from(*keep_count).unwrap_or(u32::MAX));
            }
            DisplayFrameOp::Unknown => w.write_u8(4),
        }
    }
    Ok(out)
}

/// Decodes a [`DisplayFrameDelta`] from compact little-endian binary bytes.
pub fn decode_display_frame_delta(bytes: &[u8]) -> BistreResult<DisplayFrameDelta> {
    let mut r = BinReader::new(bytes);
    if r.read_u8()? != BIN_WIRE_VERSION {
        return Err(decode_err());
    }
    let schema_version = r.read_u32()?;
    let frame_seq = r.read_u64()?;
    let content_dir = text_dir_from_u8(r.read_u8()?);
    let committed_count = usize::try_from(r.read_u32()?).map_err(|_| decode_err())?;
    let committed_utf16_offset = usize::try_from(r.read_u32()?).map_err(|_| decode_err())?;
    let tail_slice_len = usize::try_from(r.read_u32()?).map_err(|_| decode_err())?;
    let op_count = read_len(&mut r)?;
    let mut ops = Vec::with_capacity(op_count.min(32));
    for _ in 0..op_count {
        let op = match r.read_u8()? {
            0 => DisplayFrameOp::Append {
                block: read_block(&mut r)?,
            },
            1 => DisplayFrameOp::Patch {
                id: r.read_string()?,
                block: read_block(&mut r)?,
            },
            2 => DisplayFrameOp::Replace {
                blocks: read_blocks(&mut r)?,
            },
            3 => DisplayFrameOp::Truncate {
                keep_count: usize::try_from(r.read_u32()?).map_err(|_| decode_err())?,
            },
            4 => DisplayFrameOp::Unknown,
            _ => return Err(decode_err()),
        };
        ops.push(op);
    }
    r.finish()?;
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
