//! Markdown AST block projection, `<details>` grouping, callout extraction, and list projection.

use crate::{MarkdownBlock, MarkdownInline, MarkdownListItem};

use super::super::markdown_inline::{collect_plain_inlines, flatten_inlines};
use super::super::{CalloutKind, DisplayBlock, DisplayBlockKind, DisplayListItem, detect_text_dir};
use super::table::project_table;

pub(super) fn project_blocks(
    blocks: &[MarkdownBlock],
    prefix: &str,
    counter: &mut u32,
) -> Vec<DisplayBlock> {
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
    Some((
        DisplayBlock {
            id,
            kind: DisplayBlockKind::Details {
                summary,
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
    let child_prefix = format!("{parent_id}:q");
    let mut child_counter = 0;
    if let Some((callout, updated_blocks)) = extract_callout(inner) {
        let projected = project_blocks(&updated_blocks, &child_prefix, &mut child_counter);
        DisplayBlockKind::BlockQuote {
            callout: Some(callout),
            blocks: projected,
        }
    } else {
        let projected = project_blocks(inner, &child_prefix, &mut child_counter);
        DisplayBlockKind::BlockQuote {
            callout: None,
            blocks: projected,
        }
    }
}

fn extract_callout(inner: &[MarkdownBlock]) -> Option<(CalloutKind, Vec<MarkdownBlock>)> {
    let MarkdownBlock::Paragraph { inlines } = inner.first()? else {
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

    let mut updated_inlines = Vec::new();
    if !after_marker.is_empty() {
        updated_inlines.push(MarkdownInline::Text {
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
        updated_inlines.push(node.clone());
    }

    let mut blocks = Vec::with_capacity(inner.len());
    if !updated_inlines.is_empty() {
        blocks.push(MarkdownBlock::Paragraph {
            inlines: updated_inlines,
        });
    }
    if let Some(rest) = inner.get(1..) {
        blocks.extend_from_slice(rest);
    }
    Some((callout, blocks))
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

pub(in super::super) fn count_code_lines(code: &str) -> u32 {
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
