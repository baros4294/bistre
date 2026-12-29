//! Block, run, list, and table binary wire encoders and decoders for [`DisplayFrame`].

use crate::binary_ipc::{BinReader, BinWriter, WireErr, WireResult};

use super::binary::{
    align_from_u8, align_to_u8, callout_from_u8, callout_to_u8, read_diff_body, run_kind_from_u8,
    run_kind_to_u8, text_dir_from_u8, text_dir_to_u8, write_diff_body,
};
use super::{
    DisplayBlock, DisplayBlockKind, DisplayListItem, DisplayRun, DisplayTableCell,
    MarkdownTableAlignment, TextDir,
};

fn write_runs(w: &mut BinWriter<'_>, runs: &[DisplayRun]) -> WireResult<()> {
    w.slice(runs, |w, run| {
        w.write_u8(run_kind_to_u8(run.kind));
        w.write_u8(run.style);
        w.str(&run.text)?;
        w.opt_str(run.url.as_deref())?;
        w.opt_str(run.title.as_deref())
    })
}

fn read_runs(r: &mut BinReader<'_>) -> WireResult<Vec<DisplayRun>> {
    r.vec_capped(64, |r| {
        let kind = run_kind_from_u8(r.u8()?);
        let style = r.u8()?;
        let text = r.string()?;
        let url = r.opt_string()?;
        let title = r.opt_string()?;
        Ok(DisplayRun {
            kind,
            text,
            style,
            url,
            title,
        })
    })
}

fn write_table_cell(w: &mut BinWriter<'_>, cell: &DisplayTableCell) -> WireResult<()> {
    w.write_u8(text_dir_to_u8(cell.dir));
    w.str(&cell.plain)?;
    write_runs(w, &cell.runs)
}

fn read_table_cell(r: &mut BinReader<'_>) -> WireResult<DisplayTableCell> {
    let dir = text_dir_from_u8(r.u8()?);
    let plain = r.string()?;
    let runs = read_runs(r)?;
    Ok(DisplayTableCell { runs, plain, dir })
}

fn write_list_block(
    w: &mut BinWriter<'_>,
    ordered: bool,
    start: u64,
    items: &[DisplayListItem],
) -> WireResult<()> {
    w.write_u8(9);
    w.write_bool(ordered);
    w.write_u64(start);
    w.slice(items, |w, item| {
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
) -> WireResult<()> {
    w.write_u8(10);
    w.slice(alignments, |w, &a| {
        w.write_u8(align_to_u8(a));
        Ok(())
    })?;
    w.slice(header, write_table_cell)?;
    w.slice(rows, |w, row| w.slice(row, write_table_cell))?;
    w.str(csv)?;
    w.str(markdown)
}

pub(super) fn write_blocks(w: &mut BinWriter<'_>, blocks: &[DisplayBlock]) -> WireResult<()> {
    w.slice(blocks, write_block)
}

fn write_heading_block(
    w: &mut BinWriter<'_>,
    level: u8,
    dir: TextDir,
    plain: &str,
    runs: &[DisplayRun],
) -> WireResult<()> {
    w.write_u8(0);
    w.write_u8(level);
    w.write_u8(text_dir_to_u8(dir));
    w.str(plain)?;
    write_runs(w, runs)
}

pub(super) fn write_block(w: &mut BinWriter<'_>, block: &DisplayBlock) -> WireResult<()> {
    w.str(&block.id)?;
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
            w.str(plain)?;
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
            w.str(language)?;
            w.str(code)?;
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
            w.str(source)?;
        }
        DisplayBlockKind::Svg { source } => {
            w.write_u8(5);
            w.str(source)?;
        }
        DisplayBlockKind::Latex { expression } => {
            w.write_u8(6);
            w.str(expression)?;
        }
        DisplayBlockKind::BlockQuote { callout, blocks } => {
            w.write_u8(7);
            w.write_u8(callout_to_u8(*callout));
            write_blocks(w, blocks)?;
        }
        DisplayBlockKind::Details { summary, blocks } => {
            w.write_u8(8);
            w.str(summary)?;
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

pub(super) fn read_blocks(r: &mut BinReader<'_>) -> WireResult<Vec<DisplayBlock>> {
    r.vec_capped(64, read_block)
}

fn read_table_block(r: &mut BinReader<'_>) -> WireResult<DisplayBlockKind> {
    let alignments = r.vec_capped(32, |r| Ok(align_from_u8(r.u8()?)))?;
    let header = r.vec_capped(32, read_table_cell)?;
    let rows = r.vec_capped(64, |r| r.vec_capped(32, read_table_cell))?;
    let csv = r.string()?;
    let markdown = r.string()?;
    Ok(DisplayBlockKind::Table {
        alignments,
        header,
        rows,
        csv,
        markdown,
    })
}

fn read_list_block(r: &mut BinReader<'_>) -> WireResult<DisplayBlockKind> {
    let ordered = r.bool()?;
    let start = r.u64()?;
    let items = r.vec_capped(32, |r| {
        let checked = r.opt_bool()?;
        let blocks = read_blocks(r)?;
        Ok(DisplayListItem { checked, blocks })
    })?;
    Ok(DisplayBlockKind::List {
        ordered,
        start,
        items,
    })
}

pub(super) fn read_block(r: &mut BinReader<'_>) -> WireResult<DisplayBlock> {
    let id = r.string()?;
    let kind = match r.u8()? {
        0 => DisplayBlockKind::Heading {
            level: r.u8()?,
            dir: text_dir_from_u8(r.u8()?),
            plain: r.string()?,
            runs: read_runs(r)?,
        },
        1 => DisplayBlockKind::Paragraph {
            dir: text_dir_from_u8(r.u8()?),
            plain: r.string()?,
            runs: read_runs(r)?,
        },
        2 => DisplayBlockKind::CodeBlock {
            language: r.string()?,
            code: r.string()?,
            line_count: r.u32()?,
            is_open: r.bool()?,
            is_svg: r.bool()?,
            code_start_utf16: r.usize_u32()?,
            code_end_utf16: r.usize_u32()?,
        },
        3 => DisplayBlockKind::DiffBlock {
            frame: read_diff_body(r)?,
        },
        4 => DisplayBlockKind::Mermaid {
            source: r.string()?,
        },
        5 => DisplayBlockKind::Svg {
            source: r.string()?,
        },
        6 => DisplayBlockKind::Latex {
            expression: r.string()?,
        },
        7 => DisplayBlockKind::BlockQuote {
            callout: callout_from_u8(r.u8()?),
            blocks: read_blocks(r)?,
        },
        8 => DisplayBlockKind::Details {
            summary: r.string()?,
            blocks: read_blocks(r)?,
        },
        9 => read_list_block(r)?,
        10 => read_table_block(r)?,
        11 => DisplayBlockKind::Divider,
        12 => DisplayBlockKind::Unknown,
        _ => return Err(WireErr),
    };
    Ok(DisplayBlock { id, kind })
}
