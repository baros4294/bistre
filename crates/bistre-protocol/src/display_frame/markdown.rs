//! Markdown-to-`DisplayFrame` projection powered by `pulldown-cmark`.
//!
//! Normalizes TeX delimiters, stabilizes open streaming inline markers, detects
//! GitHub callouts and `<details>` disclosures, pre-formats table CSV/Markdown
//! exports, and flattens inline AST trees into compact [`super::DisplayRun`] lists.

use crate::{
    MarkdownBlock, MarkdownInline, MarkdownListItem, MarkdownTableRow, parse_markdown_ast,
};

use super::markdown_inline::{collect_plain_inlines, flatten_inlines};
use super::{
    CalloutKind, DISPLAY_FRAME_SCHEMA_VERSION, DisplayBlock, DisplayBlockKind, DisplayFrame,
    DisplayListItem, DisplayTableCell, detect_text_dir,
};

/// Projects `markdown` into a flat, stable-keyed [`DisplayFrame`] ready for thin-glass rendering.
#[must_use]
pub fn project_markdown_display_frame(markdown: &str, is_streaming: bool) -> DisplayFrame {
    if markdown.is_empty() {
        return DisplayFrame {
            schema_version: DISPLAY_FRAME_SCHEMA_VERSION,
            frame_seq: 1,
            content_dir: super::TextDir::Auto,
            blocks: Vec::new(),
        };
    }
    let prepared = prepare_markdown(markdown, is_streaming);
    let doc = parse_markdown_ast(&prepared);
    let mut id_counter: u32 = 0;
    let blocks = project_blocks(&doc.blocks, "b", &mut id_counter);
    DisplayFrame {
        schema_version: DISPLAY_FRAME_SCHEMA_VERSION,
        frame_seq: 1,
        content_dir: detect_text_dir(markdown),
        blocks,
    }
}

/// Projects a Markdown slice with a caller-supplied ID prefix (used by streaming chunks).
pub(super) fn project_markdown_blocks(
    markdown: &str,
    is_streaming: bool,
    id_prefix: &str,
) -> Vec<DisplayBlock> {
    if markdown.is_empty() {
        return Vec::new();
    }
    let prepared = prepare_markdown(markdown, is_streaming);
    let doc = parse_markdown_ast(&prepared);
    let mut id_counter: u32 = 0;
    project_blocks(&doc.blocks, id_prefix, &mut id_counter)
}

/// Flattens `markdown` to clean plain text using the Rust `pulldown-cmark` AST.
#[must_use]
pub fn project_markdown_plain_text(markdown: &str) -> String {
    if markdown.trim().is_empty() {
        return String::new();
    }
    let normalized = normalize_tex_delimiters(markdown);
    let doc = parse_markdown_ast(&normalized);
    let mut out = String::new();
    flatten_blocks_plain(&doc.blocks, &mut out);
    out.trim().to_owned()
}

fn prepare_markdown(markdown: &str, is_streaming: bool) -> String {
    let normalized = normalize_tex_delimiters(markdown);
    if is_streaming {
        stabilize_streaming_tail(&normalized)
    } else {
        normalized
    }
}

/// Converts `\[...\]` and `\(...\)` TeX delimiters outside fenced code blocks into `$$...$$` / `$...$`.
pub(super) fn normalize_tex_delimiters(source: &str) -> String {
    if !source.contains(r"\(") && !source.contains(r"\[") {
        return source.to_owned();
    }
    let mut out = String::with_capacity(source.len() + 16);
    for (idx, part) in source.split("```").enumerate() {
        if idx > 0 {
            out.push_str("```");
        }
        if idx % 2 == 0 {
            let step1 = replace_delimited(part, r"\[", r"\]", "\n\n$$", "$$\n\n", true);
            let step2 = replace_delimited(&step1, r"\(", r"\)", "$", "$", false);
            out.push_str(&step2);
        } else {
            out.push_str(part);
        }
    }
    out
}

fn replace_delimited(
    input: &str,
    open: &str,
    close: &str,
    rep_open: &str,
    rep_close: &str,
    allow_newline: bool,
) -> String {
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(start) = rest.find(open) {
        if let Some(before) = rest.get(..start) {
            out.push_str(before);
        }
        let after_open = rest.get(start + open.len()..).unwrap_or("");
        if let Some(end) = after_open.find(close) {
            let inner = after_open.get(..end).unwrap_or("");
            if !inner.is_empty() && (allow_newline || !inner.contains('\n')) {
                out.push_str(rep_open);
                out.push_str(inner);
                out.push_str(rep_close);
                rest = after_open.get(end + close.len()..).unwrap_or("");
                continue;
            }
        }
        out.push_str(open);
        rest = after_open;
    }
    out.push_str(rest);
    out
}

/// Closes unbalanced inline `` ` ``, `**`, or `~~` markers in the active streaming tail paragraph.
pub(super) fn stabilize_streaming_tail(source: &str) -> String {
    let tail = source
        .rfind("\n\n")
        .and_then(|pos| source.get(pos + 2..))
        .unwrap_or(source);
    let mut out = String::with_capacity(source.len() + 4);
    out.push_str(source);
    if tail.bytes().filter(|&b| b == b'`').count() % 2 == 1 {
        out.push('`');
    } else {
        if tail.matches("**").count() % 2 == 1 {
            out.push_str("**");
        }
        if tail.matches("~~").count() % 2 == 1 {
            out.push_str("~~");
        }
    }
    out
}

fn project_blocks(blocks: &[MarkdownBlock], prefix: &str, counter: &mut u32) -> Vec<DisplayBlock> {
    let mut out = Vec::with_capacity(blocks.len());
    let mut i = 0;
    while i < blocks.len() {
        let Some(block) = blocks.get(i) else {
            break;
        };
        if let Some((details, next_i)) = try_group_details(blocks, i, prefix, counter) {
            out.push(details);
            i = next_i;
            continue;
        }
        if let Some(projected) = project_one_block(block, prefix, counter) {
            out.push(projected);
        }
        i += 1;
    }
    out
}

fn next_id(prefix: &str, counter: &mut u32) -> String {
    let id = *counter;
    *counter = counter.saturating_add(1);
    format!("{prefix}:{id}")
}

fn try_group_details(
    blocks: &[MarkdownBlock],
    start: usize,
    prefix: &str,
    counter: &mut u32,
) -> Option<(DisplayBlock, usize)> {
    let MarkdownBlock::Paragraph { inlines } = blocks.get(start)? else {
        return None;
    };
    let mut plain = String::new();
    collect_plain_inlines(inlines, &mut plain);
    let mut summary = parse_details_open(&plain)?;
    let mut body_raw = Vec::new();
    let mut j = start + 1;
    while let Some(cur) = blocks.get(j) {
        if let MarkdownBlock::Paragraph { inlines: cur_in } = cur {
            let mut cur_plain = String::new();
            collect_plain_inlines(cur_in, &mut cur_plain);
            if is_details_close(&cur_plain) {
                j += 1;
                break;
            }
            if summary.is_empty()
                && let Some(found) = parse_summary_tag(&cur_plain)
            {
                summary = found;
                j += 1;
                continue;
            }
        }
        body_raw.push(cur.clone());
        j += 1;
    }
    let id = next_id(prefix, counter);
    let child_prefix = format!("{id}:d");
    let mut child_counter = 0;
    let body_blocks = project_blocks(&body_raw, &child_prefix, &mut child_counter);
    let final_summary = if summary.is_empty() {
        "Details".to_owned()
    } else {
        summary
    };
    Some((
        DisplayBlock {
            id,
            kind: DisplayBlockKind::Details {
                summary: final_summary,
                blocks: body_blocks,
            },
        },
        j,
    ))
}

fn parse_details_open(plain: &str) -> Option<String> {
    let trimmed = plain.trim_start();
    let lower = trimmed.to_ascii_lowercase();
    if !lower.starts_with("<details") {
        return None;
    }
    let gt = trimmed.find('>')?;
    let after = trimmed.get(gt + 1..)?.trim();
    if after.is_empty() {
        return Some(String::new());
    }
    Some(parse_summary_tag(after).unwrap_or_default())
}

fn parse_summary_tag(plain: &str) -> Option<String> {
    let trimmed = plain.trim();
    let lower = trimmed.to_ascii_lowercase();
    if !lower.starts_with("<summary") {
        return None;
    }
    let open_end = trimmed.find('>')?;
    let close_start = lower.rfind("</summary>")?;
    if close_start <= open_end {
        return None;
    }
    Some(trimmed.get(open_end + 1..close_start)?.trim().to_owned())
}

fn is_details_close(plain: &str) -> bool {
    plain.trim().eq_ignore_ascii_case("</details>")
}

fn project_one_block(
    block: &MarkdownBlock,
    prefix: &str,
    counter: &mut u32,
) -> Option<DisplayBlock> {
    let id = next_id(prefix, counter);
    let kind = match block {
        MarkdownBlock::Heading { level, inlines } => {
            let (runs, plain) = flatten_inlines(inlines);
            DisplayBlockKind::Heading {
                level: (*level).clamp(1, 6),
                dir: detect_text_dir(&plain),
                runs,
                plain,
            }
        }
        MarkdownBlock::Paragraph { inlines } => {
            let (runs, plain) = flatten_inlines(inlines);
            if runs.is_empty() {
                return None;
            }
            DisplayBlockKind::Paragraph {
                dir: detect_text_dir(&plain),
                runs,
                plain,
            }
        }
        MarkdownBlock::CodeBlock { language, code } => {
            let lang = language.as_deref().unwrap_or("").trim().to_owned();
            let trimmed = code.strip_suffix('\n').unwrap_or(code);
            let is_svg = lang.eq_ignore_ascii_case("svg")
                || trimmed
                    .trim_start()
                    .to_ascii_lowercase()
                    .starts_with("<svg");
            DisplayBlockKind::CodeBlock {
                language: lang,
                line_count: count_code_lines(trimmed),
                code: trimmed.to_owned(),
                is_open: false,
                is_svg,
                code_start_utf16: 0,
                code_end_utf16: 0,
            }
        }
        MarkdownBlock::MermaidBlock { source } => DisplayBlockKind::Mermaid {
            source: source.clone(),
        },
        MarkdownBlock::SvgBlock { source } => DisplayBlockKind::Svg {
            source: source.clone(),
        },
        MarkdownBlock::LatexBlock { expression } => DisplayBlockKind::Latex {
            expression: expression.clone(),
        },
        MarkdownBlock::BlockQuote { blocks } => project_blockquote(blocks, &id),
        MarkdownBlock::List {
            ordered,
            start,
            items,
        } => project_list(*ordered, start.unwrap_or(1), items, &id),
        MarkdownBlock::Table {
            alignments,
            header,
            rows,
        } => project_table(alignments, header, rows),
        MarkdownBlock::ThematicBreak => DisplayBlockKind::Divider,
        MarkdownBlock::Unknown => return None,
    };
    Some(DisplayBlock { id, kind })
}

fn project_blockquote(inner: &[MarkdownBlock], parent_id: &str) -> DisplayBlockKind {
    let mut blocks = inner.to_vec();
    let callout = extract_callout(&mut blocks);
    let child_prefix = format!("{parent_id}:q");
    let mut child_counter = 0;
    let projected = project_blocks(&blocks, &child_prefix, &mut child_counter);
    DisplayBlockKind::BlockQuote {
        callout,
        blocks: projected,
    }
}

fn extract_callout(blocks: &mut Vec<MarkdownBlock>) -> Option<CalloutKind> {
    let MarkdownBlock::Paragraph { inlines } = blocks.first()? else {
        return None;
    };
    let mut leading = String::new();
    let mut leading_count = 0;
    for node in inlines {
        if let MarkdownInline::Text { text } = node {
            leading.push_str(text);
            leading_count += 1;
        } else {
            break;
        }
    }
    let trimmed = leading.trim_start();
    let (callout, tag_len) = match_callout_marker(trimmed)?;
    let leading_ws = leading.len().saturating_sub(trimmed.len());
    let after_marker = leading
        .get(leading_ws + tag_len..)
        .unwrap_or("")
        .trim_start();

    let mut updated = Vec::new();
    if !after_marker.is_empty() {
        updated.push(MarkdownInline::Text {
            text: after_marker.to_owned(),
        });
    }
    for (k, node) in inlines.iter().enumerate().skip(leading_count) {
        if k == leading_count
            && after_marker.is_empty()
            && matches!(node, MarkdownInline::SoftBreak | MarkdownInline::HardBreak)
        {
            continue;
        }
        updated.push(node.clone());
    }
    if updated.is_empty() {
        blocks.remove(0);
    } else if let Some(first) = blocks.first_mut() {
        *first = MarkdownBlock::Paragraph { inlines: updated };
    }
    Some(callout)
}

fn match_callout_marker(s: &str) -> Option<(CalloutKind, usize)> {
    const MARKERS: [(&str, CalloutKind); 5] = [
        ("[!NOTE]", CalloutKind::Note),
        ("[!TIP]", CalloutKind::Tip),
        ("[!IMPORTANT]", CalloutKind::Important),
        ("[!WARNING]", CalloutKind::Warning),
        ("[!CAUTION]", CalloutKind::Caution),
    ];
    for (tag, kind) in MARKERS {
        if let Some(prefix) = s.get(..tag.len())
            && prefix.eq_ignore_ascii_case(tag)
        {
            return Some((kind, tag.len()));
        }
    }
    None
}

fn project_list(
    ordered: bool,
    start: u64,
    items: &[MarkdownListItem],
    parent_id: &str,
) -> DisplayBlockKind {
    let mut out_items = Vec::with_capacity(items.len());
    for (idx, item) in items.iter().enumerate() {
        let item_prefix = format!("{parent_id}:li:{idx}");
        let mut child_counter = 0;
        let blocks = project_blocks(&item.blocks, &item_prefix, &mut child_counter);
        out_items.push(DisplayListItem {
            checked: item.checked,
            blocks,
        });
    }
    DisplayBlockKind::List {
        ordered,
        start,
        items: out_items,
    }
}

fn project_table(
    alignments: &[crate::MarkdownTableAlignment],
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
    fn escape_csv(s: &str) -> String {
        if s.contains(',') || s.contains('"') || s.contains('\n') {
            format!("\"{}\"", s.replace('"', "\"\""))
        } else {
            s.to_owned()
        }
    }
    let mut out = String::new();
    let header_line: Vec<String> = header.iter().map(|c| escape_csv(&c.plain)).collect();
    out.push_str(&header_line.join(","));
    for row in rows {
        out.push('\n');
        let line: Vec<String> = row.iter().map(|c| escape_csv(&c.plain)).collect();
        out.push_str(&line.join(","));
    }
    out
}

fn format_table_markdown(header: &[DisplayTableCell], rows: &[Vec<DisplayTableCell>]) -> String {
    fn row_line(cells: &[DisplayTableCell]) -> String {
        let joined: Vec<String> = cells.iter().map(|c| c.plain.replace('|', r"\|")).collect();
        format!("| {} |", joined.join(" | "))
    }
    if header.is_empty() {
        return String::new();
    }
    let sep = format!("| {} |", vec!["---"; header.len()].join(" | "));
    let mut out = String::new();
    out.push_str(&row_line(header));
    out.push('\n');
    out.push_str(&sep);
    for row in rows {
        out.push('\n');
        out.push_str(&row_line(row));
    }
    out
}

pub(super) fn count_code_lines(code: &str) -> u32 {
    if code.is_empty() {
        return 1;
    }
    let trimmed_end = code.trim_end_matches(|c: char| c <= ' ');
    if trimmed_end.is_empty() {
        return 1;
    }
    let newlines = trimmed_end.bytes().filter(|&b| b == b'\n').count();
    u32::try_from(newlines.saturating_add(1)).unwrap_or(u32::MAX)
}

fn flatten_blocks_plain(blocks: &[MarkdownBlock], out: &mut String) {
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
