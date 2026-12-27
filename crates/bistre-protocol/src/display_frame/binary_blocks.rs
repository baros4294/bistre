//! Block, run, list, and table binary wire encoders and decoders for [`DisplayFrame`].

use crate::BistreResult;
use crate::binary_ipc::{BinReader, BinWriter};

use super::binary::{
    align_from_u8, align_to_u8, callout_from_u8, callout_to_u8, decode_err, read_diff_body,
    run_kind_from_u8, run_kind_to_u8, text_dir_from_u8, text_dir_to_u8, write_diff_body,
};
use super::{
    DisplayBlock, DisplayBlockKind, DisplayListItem, DisplayRun, DisplayTableCell,
    MarkdownTableAlignment, TextDir,
};

fn write_runs(w: &mut BinWriter<'_>, runs: &[DisplayRun]) -> BistreResult<()> {
    w.write_slice(runs, |w, run| {
        w.write_u8(run_kind_to_u8(run.kind));
        w.write_u8(run.style);
        w.write_str(&run.text)?;
        w.write_opt_str(run.url.as_deref())?;
        w.write_opt_str(run.title.as_deref())
    })
}

fn read_runs(r: &mut BinReader<'_>) -> BistreResult<Vec<DisplayRun>> {
    r.read_vec_capped(64, |r| {
        let kind = run_kind_from_u8(r.read_u8()?);
        let style = r.read_u8()?;
        let text = r.read_string()?;
        let url = r.read_opt_string()?;
        let title = r.read_opt_string()?;
        Ok(DisplayRun {
            kind,
            text,
            style,
            url,
            title,
        })
    })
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

fn write_list_block(
    w: &mut BinWriter<'_>,
    ordered: bool,
    start: u64,
    items: &[DisplayListItem],
) -> BistreResult<()> {
    w.write_u8(9);
    w.write_bool(ordered);
    w.write_u64(start);
    w.write_slice(items, |w, item| {
        w.write_opt_bool(item.checked);
        write_blocks(w, &item.blocks)
    })
}

fn write_table_block(
    w: &mut BinWriter<'_>,
    alignments: &[MarkdownTableAlignment],
    header: &[DisplayTableCell],
    rows: &[Vec<DisplayTableCell>],
    csv: &str,
    markdown: &str,
) -> BistreResult<()> {
    w.write_u8(10);
    w.write_slice(alignments, |w, &a| {
        w.write_u8(align_to_u8(a));
        Ok(())
    })?;
    w.write_slice(header, write_table_cell)?;
    w.write_slice(rows, |w, row| w.write_slice(row, write_table_cell))?;
    w.write_str(csv)?;
    w.write_str(markdown)
}

pub(super) fn write_blocks(w: &mut BinWriter<'_>, blocks: &[DisplayBlock]) -> BistreResult<()> {
    w.write_slice(blocks, write_block)
}

fn write_heading_block(
    w: &mut BinWriter<'_>,
    level: u8,
    dir: TextDir,
    plain: &str,
    runs: &[DisplayRun],
) -> BistreResult<()> {
    w.write_u8(0);
    w.write_u8(level);
    w.write_u8(text_dir_to_u8(dir));
    w.write_str(plain)?;
    write_runs(w, runs)
}

pub(super) fn write_block(w: &mut BinWriter<'_>, block: &DisplayBlock) -> BistreResult<()> {
    w.write_str(&block.id)?;
    match &block.kind {
        DisplayBlockKind::Heading {
            level,
            dir,
            runs,
            plain,
        } => write_heading_block(w, *level, *dir, plain, runs)?,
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
        } => write_list_block(w, *ordered, *start, items)?,
        DisplayBlockKind::Table {
            alignments,
            header,
            rows,
            csv,
            markdown,
        } => write_table_block(w, alignments, header, rows, csv, markdown)?,
        DisplayBlockKind::Divider => w.write_u8(11),
        DisplayBlockKind::Unknown => w.write_u8(12),
    }
    Ok(())
}

pub(super) fn read_blocks(r: &mut BinReader<'_>) -> BistreResult<Vec<DisplayBlock>> {
    r.read_vec_capped(64, read_block)
}

fn read_table_block(r: &mut BinReader<'_>) -> BistreResult<DisplayBlockKind> {
    let alignments = r.read_vec_capped(32, |r| Ok(align_from_u8(r.read_u8()?)))?;
    let header = r.read_vec_capped(32, read_table_cell)?;
    let rows = r.read_vec_capped(64, |r| r.read_vec_capped(32, read_table_cell))?;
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
    let items = r.read_vec_capped(32, |r| {
        let checked = r.read_opt_bool()?;
        let blocks = read_blocks(r)?;
        Ok(DisplayListItem { checked, blocks })
    })?;
    Ok(DisplayBlockKind::List {
        ordered,
        start,
        items,
    })
}

pub(super) fn read_block(r: &mut BinReader<'_>) -> BistreResult<DisplayBlock> {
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
            code_start_utf16: r.read_usize_u32()?,
            code_end_utf16: r.read_usize_u32()?,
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
