//! Markdown table projection and pre-formatted CSV / Markdown export strings.

use crate::{MarkdownInline, MarkdownTableAlignment, MarkdownTableRow};

use super::super::markdown_inline::flatten_inlines;
use super::super::{DisplayBlockKind, DisplayTableCell, detect_text_dir};

pub(super) fn project_table(
    alignments: &[MarkdownTableAlignment],
    header: &[Vec<MarkdownInline>],
    rows: &[MarkdownTableRow],
) -> DisplayBlockKind {
    let header_cells: Vec<DisplayTableCell> = header.iter().map(|c| project_cell(c)).collect();
    let body_rows: Vec<Vec<DisplayTableCell>> = rows
        .iter()
        .map(|r| r.cells.iter().map(|c| project_cell(c)).collect())
        .collect();
    let csv = format_table_csv(&header_cells, &body_rows);
    let markdown = format_table_markdown(&header_cells, &body_rows);
    DisplayBlockKind::Table {
        alignments: alignments.to_vec(),
        header: header_cells,
        rows: body_rows,
        csv,
        markdown,
    }
}

fn project_cell(inlines: &[MarkdownInline]) -> DisplayTableCell {
    let (runs, plain) = flatten_inlines(inlines);
    let dir = detect_text_dir(&plain);
    DisplayTableCell { runs, plain, dir }
}

fn format_table_csv(header: &[DisplayTableCell], rows: &[Vec<DisplayTableCell>]) -> String {
    let mut out = String::new();
    push_csv_row(header, &mut out);
    for row in rows {
        out.push('\n');
        push_csv_row(row, &mut out);
    }
    out
}

fn push_csv_row(cells: &[DisplayTableCell], out: &mut String) {
    for (idx, cell) in cells.iter().enumerate() {
        if idx > 0 {
            out.push(',');
        }
        let s = &cell.plain;
        if s.contains(',') || s.contains('"') || s.contains('\n') {
            out.push('"');
            for part in s.split('"') {
                out.push_str(part);
                out.push_str("\"\"");
            }
            // Replace the extra trailing `""` written after the last split part with a single `"`.
            out.truncate(out.len().saturating_sub(1));
        } else {
            out.push_str(s);
        }
    }
}

fn format_table_markdown(header: &[DisplayTableCell], rows: &[Vec<DisplayTableCell>]) -> String {
    if header.is_empty() {
        return String::new();
    }
    let mut out = String::new();
    push_markdown_row(header, &mut out);
    out.push('\n');
    out.push_str("| ");
    for idx in 0..header.len() {
        if idx > 0 {
            out.push_str(" | ");
        }
        out.push_str("---");
    }
    out.push_str(" |");
    for row in rows {
        out.push('\n');
        push_markdown_row(row, &mut out);
    }
    out
}

fn push_markdown_row(cells: &[DisplayTableCell], out: &mut String) {
    out.push_str("| ");
    for (idx, cell) in cells.iter().enumerate() {
        if idx > 0 {
            out.push_str(" | ");
        }
        for (part_idx, part) in cell.plain.split('|').enumerate() {
            if part_idx > 0 {
                out.push_str(r"\|");
            }
            out.push_str(part);
        }
    }
    out.push_str(" |");
}
