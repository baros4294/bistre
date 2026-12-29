//! Single-pass, allocation-lean pure-Rust Markdown-to-prose stripper for search snippets.

mod inline;

use crate::snippet_latex::{is_display_math_fence, normalize_latex_into};
use inline::strip_inline_markdown;

/// Strips raw Markdown and LaTeX syntax markers so search snippets read as clean prose.
///
/// Pure-Rust single-pass implementation (no regex crate) that strips fenced code markers, ATX
/// headings, blockquotes, list markers, links/images (keeping labels), inline code backticks,
/// inline/display LaTeX math, and bold/italic/strikethrough while preserving currency amounts like
/// `$10`, `snake_case_id` underscores, and Unicode/CJK, joining paragraphs with ` · ` when the
/// preceding block lacks terminal punctuation.
#[must_use]
pub fn strip_markdown_snippet(raw: &str) -> String {
    if raw.is_empty() {
        return String::new();
    }
    let mut writer = SnippetWriter::with_capacity(raw.len());
    let mut in_display_math = false;
    for raw_line in raw.split('\n') {
        let line = raw_line.strip_suffix('\r').unwrap_or(raw_line);
        let indent_trimmed = trim_up_to_3_indent(line);
        let trimmed = indent_trimmed.trim();
        if is_display_math_fence(trimmed) {
            in_display_math = !in_display_math;
            writer.mark_para_break();
            continue;
        }
        if in_display_math {
            if !trimmed.is_empty() {
                writer.begin_line();
                normalize_latex_into(trimmed, 0, &mut writer);
            }
            continue;
        }
        if is_fence_line(indent_trimmed)
            || trimmed.is_empty()
            || is_thematic_break(trimmed)
            || is_table_delimiter_row(trimmed)
        {
            writer.mark_para_break();
            continue;
        }
        if is_table_row(trimmed) {
            strip_table_row(trimmed, &mut writer);
            continue;
        }
        let body = strip_line_block_markers(indent_trimmed);
        if body.trim().is_empty() {
            continue;
        }
        writer.begin_line();
        strip_inline_markdown(body, 0, &mut writer);
    }
    writer.finish()
}

pub(crate) struct SnippetWriter {
    out: String,
    para_break: bool,
    space_pending: bool,
}

impl SnippetWriter {
    fn with_capacity(cap: usize) -> Self {
        Self {
            out: String::with_capacity(cap),
            para_break: false,
            space_pending: false,
        }
    }

    fn mark_para_break(&mut self) {
        if !self.out.is_empty() {
            self.para_break = true;
            self.space_pending = false;
        }
    }

    fn begin_line(&mut self) {
        if !self.out.is_empty() && !self.para_break {
            self.space_pending = true;
        }
    }

    pub(crate) fn push_space(&mut self) {
        if !self.out.is_empty() && !self.para_break {
            self.space_pending = true;
        }
    }

    pub(crate) fn push_char(&mut self, ch: char) {
        if ch.is_whitespace() {
            self.push_space();
            return;
        }
        if self.para_break {
            let terminal = self
                .out
                .chars()
                .next_back()
                .is_some_and(|c| matches!(c, '.' | '!' | '?' | ':' | ';' | ','));
            self.out.push_str(if terminal { " " } else { " \u{00B7} " });
            self.para_break = false;
            self.space_pending = false;
        } else if self.space_pending {
            self.out.push(' ');
            self.space_pending = false;
        }
        self.out.push(ch);
    }

    pub(crate) fn push_str(&mut self, s: &str) {
        for ch in s.chars() {
            self.push_char(ch);
        }
    }

    fn push_cell_separator(&mut self) {
        if self.out.is_empty() || self.para_break {
            return;
        }
        let has_punct = self
            .out
            .chars()
            .next_back()
            .is_some_and(|c| matches!(c, '.' | '!' | '?' | ':' | ';' | ','));
        if !has_punct {
            self.out.push(',');
        }
        self.space_pending = true;
    }

    fn finish(self) -> String {
        self.out
    }
}

fn trim_up_to_3_indent(line: &str) -> &str {
    let bytes = line.as_bytes();
    let mut i = 0;
    while i < 3 && matches!(bytes.get(i), Some(b' ' | b'\t')) {
        i += 1;
    }
    line.get(i..).unwrap_or(line)
}

fn is_fence_line(trimmed: &str) -> bool {
    trimmed.starts_with("```") || trimmed.starts_with("~~~")
}

fn is_thematic_break(trimmed: &str) -> bool {
    let mut marker: Option<u8> = None;
    let mut count = 0_usize;
    for &b in trimmed.as_bytes() {
        match b {
            b' ' | b'\t' => {}
            b'-' | b'*' | b'_' if marker.is_none_or(|m| m == b) => {
                marker = Some(b);
                count += 1;
            }
            _ => return false,
        }
    }
    count >= 3
}

fn is_table_delimiter_row(trimmed: &str) -> bool {
    if !trimmed.contains('|') || !trimmed.contains('-') {
        return false;
    }
    let mut has_cell = false;
    for cell in trimmed.split('|') {
        let c = cell.trim();
        if c.is_empty() {
            continue;
        }
        let inner = c.strip_prefix(':').unwrap_or(c);
        let inner = inner.strip_suffix(':').unwrap_or(inner);
        if inner.is_empty() || !inner.bytes().all(|b| b == b'-') {
            return false;
        }
        has_cell = true;
    }
    has_cell
}

fn is_table_row(trimmed: &str) -> bool {
    if !trimmed.contains('|') {
        return false;
    }
    if (trimmed.starts_with('|') && trimmed.ends_with('|') && trimmed.len() >= 2)
        || (trimmed.starts_with('|') && trimmed.get(1..).is_some_and(|r| r.contains('|')))
    {
        return true;
    }
    let bytes = trimmed.as_bytes();
    let mut in_code = false;
    let mut i = 0;
    while let Some(&b) = bytes.get(i) {
        if b == b'\\' && !in_code {
            i = i.saturating_add(2);
            continue;
        }
        if b == b'`' {
            in_code = !in_code;
        } else if b == b'|'
            && !in_code
            && i > 0
            && matches!(bytes.get(i - 1), Some(b' ' | b'\t'))
            && matches!(bytes.get(i + 1), Some(b' ' | b'\t'))
        {
            return true;
        }
        i += 1;
    }
    false
}

fn strip_table_row(trimmed: &str, writer: &mut SnippetWriter) {
    let bytes = trimmed.as_bytes();
    let mut in_code = false;
    let mut cell_start = 0;
    let mut emitted_any = false;
    let mut i = 0;
    while i <= bytes.len() {
        let at_end = i == bytes.len();
        let is_sep = !at_end && !in_code && bytes.get(i) == Some(&b'|');
        if !at_end && !in_code && bytes.get(i) == Some(&b'\\') {
            i = (i + 2).min(bytes.len());
            continue;
        }
        if !at_end && bytes.get(i) == Some(&b'`') {
            in_code = !in_code;
            i += 1;
            continue;
        }
        if at_end || is_sep {
            let cell = trimmed.get(cell_start..i).unwrap_or("").trim();
            if !cell.is_empty() {
                if emitted_any {
                    writer.push_cell_separator();
                } else {
                    writer.mark_para_break();
                }
                strip_table_cell(cell, writer);
                emitted_any = true;
            }
            cell_start = i + 1;
        }
        i += 1;
    }
    if emitted_any {
        writer.mark_para_break();
    }
}

fn strip_table_cell(cell: &str, writer: &mut SnippetWriter) {
    if !cell.contains("\\|") {
        strip_inline_markdown(cell, 0, writer);
        return;
    }
    let unescaped = cell.replace("\\|", "|");
    strip_inline_markdown(&unescaped, 0, writer);
}

fn strip_line_block_markers(s: &str) -> &str {
    let bytes = s.as_bytes();
    // ATX heading: #{1,6} followed by space/tab, plus optional trailing ` #+`.
    let hashes = bytes.iter().take_while(|&&b| b == b'#').count();
    if (1..=6).contains(&hashes) && matches!(bytes.get(hashes), Some(b' ' | b'\t')) {
        let rest = s
            .get(hashes..)
            .unwrap_or("")
            .trim_start_matches([' ', '\t']);
        return strip_heading_suffix(rest);
    }
    // Blockquote: `>` with optional space/tab.
    if let Some(rest) = s.strip_prefix('>') {
        return rest
            .strip_prefix(' ')
            .or_else(|| rest.strip_prefix('\t'))
            .unwrap_or(rest);
    }
    // Unordered list bullet: `-`, `*`, or `+` followed by space/tab.
    if matches!(bytes.first(), Some(b'-' | b'*' | b'+'))
        && matches!(bytes.get(1), Some(b' ' | b'\t'))
    {
        return s.get(1..).unwrap_or("").trim_start_matches([' ', '\t']);
    }
    // Ordered list marker: `\d+[.)]` followed by space/tab.
    let digits = bytes.iter().take_while(|b| b.is_ascii_digit()).count();
    if digits > 0
        && matches!(bytes.get(digits), Some(b'.' | b')'))
        && matches!(bytes.get(digits + 1), Some(b' ' | b'\t'))
    {
        return s
            .get(digits + 1..)
            .unwrap_or("")
            .trim_start_matches([' ', '\t']);
    }
    s
}

fn strip_heading_suffix(s: &str) -> &str {
    let trimmed = s.trim_end_matches([' ', '\t']);
    let without_hashes = trimmed.trim_end_matches('#');
    if without_hashes.len() < trimmed.len()
        && without_hashes
            .as_bytes()
            .last()
            .is_some_and(|&b| b == b' ' || b == b'\t')
    {
        without_hashes.trim_end_matches([' ', '\t'])
    } else {
        trimmed
    }
}
