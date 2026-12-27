//! Single-pass, allocation-lean pure-Rust Markdown-to-prose stripper for search snippets.

use crate::snippet_latex::{
    is_display_math_fence, match_backslash_math, match_dollar_math, normalize_latex_into,
};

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
            i += 2;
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
            i += 2;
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

enum InlineMatch<'a> {
    Markdown(&'a str, usize, bool),
    Latex(&'a str, usize),
}

fn strip_inline_markdown(s: &str, depth: u8, w: &mut SnippetWriter) {
    let bytes = s.as_bytes();
    let mut i = 0;
    while let Some(&b) = bytes.get(i) {
        match try_match_inline(s, bytes, i, depth) {
            Some(InlineMatch::Markdown(inner, next_i, recurse)) => {
                if recurse && depth < 3 {
                    strip_inline_markdown(inner, depth + 1, w);
                } else {
                    w.push_str(inner);
                }
                i = next_i;
                continue;
            }
            Some(InlineMatch::Latex(inner, next_i)) => {
                normalize_latex_into(inner, 0, w);
                i = next_i;
                continue;
            }
            None => {}
        }
        if b < 0x80 {
            w.push_char(char::from(b));
            i += 1;
        } else if let Some(ch) = s.get(i..).and_then(|tail| tail.chars().next()) {
            w.push_char(ch);
            i += ch.len_utf8();
        } else {
            break;
        }
    }
}

fn try_match_inline<'a>(s: &'a str, bytes: &[u8], i: usize, depth: u8) -> Option<InlineMatch<'a>> {
    match bytes.get(i).copied()? {
        b'$' => match_dollar_math(s, bytes, i).map(|(inner, next)| InlineMatch::Latex(inner, next)),
        b'\\' => {
            match_backslash_math(s, bytes, i).map(|(inner, next)| InlineMatch::Latex(inner, next))
        }
        b'!' if bytes.get(i + 1) == Some(&b'[') => {
            match_link(s, bytes, i + 1).map(|(a, b, c)| InlineMatch::Markdown(a, b, c))
        }
        b'[' => match_link(s, bytes, i).map(|(a, b, c)| InlineMatch::Markdown(a, b, c)),
        b'`' => match_inline_code(s, bytes, i).map(|(a, b, c)| InlineMatch::Markdown(a, b, c)),
        b'*' if depth < 3 => match_double_delim(s, bytes, i, b'*', false)
            .or_else(|| match_single_star(s, bytes, i))
            .map(|(a, b, c)| InlineMatch::Markdown(a, b, c)),
        b'~' if depth < 3 => match_double_delim(s, bytes, i, b'~', false)
            .map(|(a, b, c)| InlineMatch::Markdown(a, b, c)),
        b'_' if depth < 3 => match_double_delim(s, bytes, i, b'_', true)
            .or_else(|| match_single_underscore(s, bytes, i))
            .map(|(a, b, c)| InlineMatch::Markdown(a, b, c)),
        _ => None,
    }
}

fn match_link<'a>(s: &'a str, bytes: &[u8], open_bracket: usize) -> Option<(&'a str, usize, bool)> {
    let label_start = open_bracket + 1;
    let rel_close = bytes.get(label_start..)?.iter().position(|&c| c == b']')?;
    if rel_close == 0 {
        return None;
    }
    let close_bracket = label_start + rel_close;
    if bytes.get(close_bracket + 1) != Some(&b'(') {
        return None;
    }
    let url_start = close_bracket + 2;
    let rel_paren = bytes.get(url_start..)?.iter().position(|&c| c == b')')?;
    let label = s.get(label_start..close_bracket)?;
    Some((label, url_start + rel_paren + 1, true))
}

fn match_inline_code<'a>(s: &'a str, bytes: &[u8], i: usize) -> Option<(&'a str, usize, bool)> {
    let mut open_end = i;
    while bytes.get(open_end) == Some(&b'`') {
        open_end += 1;
    }
    let rel_close = bytes.get(open_end..)?.iter().position(|&c| c == b'`')?;
    if rel_close == 0 {
        return None;
    }
    let close_start = open_end + rel_close;
    let mut close_end = close_start;
    while bytes.get(close_end) == Some(&b'`') {
        close_end += 1;
    }
    let inner = s.get(open_end..close_start)?;
    Some((inner, close_end, false))
}

fn match_double_delim<'a>(
    s: &'a str,
    bytes: &[u8],
    i: usize,
    delim: u8,
    word_bounded: bool,
) -> Option<(&'a str, usize, bool)> {
    if bytes.get(i + 1) != Some(&delim) {
        return None;
    }
    if word_bounded
        && i.checked_sub(1)
            .and_then(|p| bytes.get(p))
            .is_some_and(u8::is_ascii_alphanumeric)
    {
        return None;
    }
    let inner_start = i + 2;
    let first_inner = s.get(inner_start..)?.chars().next()?;
    if first_inner.is_whitespace() {
        return None;
    }
    let mut j = inner_start + first_inner.len_utf8();
    while j + 1 < bytes.len() {
        if bytes.get(j) == Some(&delim) && bytes.get(j + 1) == Some(&delim) {
            let inner = s.get(inner_start..j)?;
            let last_ok = inner
                .chars()
                .next_back()
                .is_some_and(|c| !c.is_whitespace());
            let right_ok =
                !word_bounded || bytes.get(j + 2).is_none_or(|b| !b.is_ascii_alphanumeric());
            if last_ok && right_ok {
                return Some((inner, j + 2, true));
            }
        }
        j += 1;
    }
    None
}

fn match_single_star<'a>(s: &'a str, bytes: &[u8], i: usize) -> Option<(&'a str, usize, bool)> {
    let inner_start = i + 1;
    let first_inner = s.get(inner_start..)?.chars().next()?;
    if first_inner.is_whitespace() || first_inner == '*' {
        return None;
    }
    let mut j = inner_start + first_inner.len_utf8();
    while j < bytes.len() {
        if bytes.get(j) == Some(&b'*') {
            let inner = s.get(inner_start..j)?;
            if inner
                .chars()
                .next_back()
                .is_some_and(|c| !c.is_whitespace())
            {
                return Some((inner, j + 1, true));
            }
        }
        j += 1;
    }
    None
}

fn match_single_underscore<'a>(
    s: &'a str,
    bytes: &[u8],
    i: usize,
) -> Option<(&'a str, usize, bool)> {
    let left_ok = i == 0
        || s.get(..i)
            .and_then(|p| p.chars().next_back())
            .is_some_and(|c| c.is_whitespace() || matches!(c, '(' | '[' | '{' | '"' | '\''));
    if !left_ok {
        return None;
    }
    let inner_start = i + 1;
    let first_inner = s.get(inner_start..)?.chars().next()?;
    if first_inner.is_whitespace() || first_inner == '_' {
        return None;
    }
    let rel_close = bytes.get(inner_start..)?.iter().position(|&c| c == b'_')?;
    let close = inner_start + rel_close;
    let inner = s.get(inner_start..close)?;
    if inner.chars().next_back().is_none_or(char::is_whitespace) {
        return None;
    }
    let right_ok = s
        .get(close + 1..)
        .and_then(|tail| tail.chars().next())
        .is_none_or(|c| {
            c.is_whitespace()
                || matches!(
                    c,
                    '.' | ',' | '!' | '?' | ';' | ':' | ')' | ']' | '}' | '"' | '\''
                )
        });
    right_ok.then_some((inner, close + 1, true))
}
