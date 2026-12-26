//! Plain-text flattening for Markdown AST blocks, lists, and tables.

use crate::{MarkdownBlock, MarkdownInline, MarkdownListItem, MarkdownTableRow};

use super::super::markdown_inline::collect_plain_inlines;

pub(super) fn flatten_blocks_plain(blocks: &[MarkdownBlock], out: &mut String) {
    for block in blocks {
        match block {
            MarkdownBlock::Heading { inlines, .. } | MarkdownBlock::Paragraph { inlines } => {
                collect_plain_inlines(inlines, out);
                out.push('\n');
            }
            MarkdownBlock::CodeBlock { code, .. } => {
                out.push_str(code.strip_suffix('\n').unwrap_or(code));
                out.push('\n');
            }
            MarkdownBlock::MermaidBlock { source } | MarkdownBlock::SvgBlock { source } => {
                out.push_str(source);
                out.push('\n');
            }
            MarkdownBlock::LatexBlock { expression } => {
                out.push_str(expression);
                out.push('\n');
            }
            MarkdownBlock::BlockQuote { blocks } => flatten_blocks_plain(blocks, out),
            MarkdownBlock::List {
                ordered,
                start,
                items,
            } => flatten_list_plain(*ordered, start.unwrap_or(1), items, out),
            MarkdownBlock::Table { header, rows, .. } => flatten_table_plain(header, rows, out),
            MarkdownBlock::ThematicBreak | MarkdownBlock::Unknown => {}
        }
    }
}

fn flatten_list_plain(ordered: bool, start: u64, items: &[MarkdownListItem], out: &mut String) {
    for (idx, item) in items.iter().enumerate() {
        let mut buf = String::new();
        flatten_blocks_plain(&item.blocks, &mut buf);
        let text = buf.trim();
        if !text.is_empty() {
            if ordered {
                let num = start.saturating_add(u64::try_from(idx).unwrap_or(u64::MAX));
                out.push_str(&num.to_string());
                out.push_str(". ");
                out.push_str(text);
                out.push('\n');
            } else {
                out.push_str("- ");
                out.push_str(text);
                out.push('\n');
            }
        }
    }
}

fn flatten_table_plain(
    header: &[Vec<MarkdownInline>],
    rows: &[MarkdownTableRow],
    out: &mut String,
) {
    if !header.is_empty() {
        flatten_cells_plain(header, out);
        out.push('\n');
    }
    for row in rows {
        flatten_cells_plain(&row.cells, out);
        out.push('\n');
    }
}

fn flatten_cells_plain(cells: &[Vec<MarkdownInline>], out: &mut String) {
    for (idx, cell) in cells.iter().enumerate() {
        if idx > 0 {
            out.push(' ');
        }
        collect_plain_inlines(cell, out);
    }
}
