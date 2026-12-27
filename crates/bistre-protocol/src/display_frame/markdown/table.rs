//! Markdown table accumulator and pre-formatted CSV / Markdown export strings.

use pulldown_cmark::{Alignment, Tag, TagEnd};

use super::super::markdown_inline::InlineAccumulator;
use super::super::{DisplayBlockKind, DisplayTableCell, MarkdownTableAlignment, detect_text_dir};

pub(super) struct TableFrame {
    alignments: Vec<MarkdownTableAlignment>,
    header: Vec<DisplayTableCell>,
    rows: Vec<Vec<DisplayTableCell>>,
    in_head: bool,
    current_row: Vec<DisplayTableCell>,
    current_cell: InlineAccumulator,
}

impl TableFrame {
    pub(super) fn new(aligns: Vec<Alignment>) -> Self {
        Self {
            alignments: aligns.into_iter().map(map_alignment).collect(),
            header: Vec::new(),
            rows: Vec::new(),
            in_head: false,
            current_row: Vec::new(),
            current_cell: InlineAccumulator::new(),
        }
    }

    pub(super) fn current_cell_mut(&mut self) -> &mut InlineAccumulator {
        &mut self.current_cell
    }

    pub(super) fn start_part(&mut self, tag: &Tag<'_>) {
        match tag {
            Tag::TableHead => self.in_head = true,
            Tag::TableRow => self.current_row.clear(),
            Tag::TableCell => self.current_cell.clear(),
            _ => {}
        }
    }

    pub(super) fn end_part(&mut self, tag_end: TagEnd) {
        match tag_end {
            TagEnd::TableCell => {
                let (runs, plain) = self.current_cell.finish();
                let dir = detect_text_dir(&plain);
                let cell = DisplayTableCell { runs, plain, dir };
                if self.in_head {
                    self.header.push(cell);
                } else {
                    self.current_row.push(cell);
                }
            }
            TagEnd::TableHead => self.in_head = false,
            TagEnd::TableRow => {
                let cells = std::mem::take(&mut self.current_row);
                if !cells.is_empty() {
                    self.rows.push(cells);
                }
            }
            _ => {}
        }
    }

    pub(super) fn finish(self) -> DisplayBlockKind {
        let csv = format_table_csv(&self.header, &self.rows);
        let markdown = format_table_markdown(&self.header, &self.rows);
        DisplayBlockKind::Table {
            alignments: self.alignments,
            header: self.header,
            rows: self.rows,
            csv,
            markdown,
        }
    }
}

fn map_alignment(a: Alignment) -> MarkdownTableAlignment {
    match a {
        Alignment::None => MarkdownTableAlignment::None,
        Alignment::Left => MarkdownTableAlignment::Left,
        Alignment::Center => MarkdownTableAlignment::Center,
        Alignment::Right => MarkdownTableAlignment::Right,
    }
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
