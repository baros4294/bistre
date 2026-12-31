//! Fenced code tracking and minimal-markdown style checks scoped strictly to
//! `AGENTS.md` and `SOUL.md` (reference docs under `docs/*.md`, `README.md`,
//! `CONTRIBUTING.md`, and `.agents/skills/*/SKILL.md` may use clean tables and subheadings).

use crate::Finding;

const MINIMAL_MD_FIX_HINT: &str = "Use plain paragraphs, simple bullet lists, # / ## / ### headings, and inline code only in `AGENTS.md` and `SOUL.md` (see `AGENTS.md` and `SOUL.md`).";

fn is_minimal_markdown_doc(rel: &str) -> bool {
    matches!(rel, "AGENTS.md" | "SOUL.md")
}

pub(crate) fn parse_fence_opener(trimmed: &str) -> Option<(u8, usize)> {
    let first = *trimmed.as_bytes().first()?;
    if first != b'`' && first != b'~' {
        return None;
    }
    let count = trimmed.bytes().take_while(|&b| b == first).count();
    if count < 3 {
        return None;
    }
    if first == b'`'
        && trimmed
            .as_bytes()
            .get(count..)
            .is_some_and(|rest| rest.contains(&b'`'))
    {
        return None;
    }
    Some((first, count))
}

pub(crate) fn is_fence_closer(trimmed: &str, marker: u8, min_len: usize) -> bool {
    let count = trimmed.bytes().take_while(|&b| b == marker).count();
    count >= min_len
        && trimmed
            .as_bytes()
            .get(count..)
            .is_none_or(|rest| rest.iter().all(u8::is_ascii_whitespace))
}

pub(crate) fn strip_inline_code(line: &str) -> String {
    let bytes = line.as_bytes();
    let mut out = String::with_capacity(line.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes.get(i) != Some(&b'`') {
            if let Some(ch) = line.get(i..).and_then(|s| s.chars().next()) {
                out.push(ch);
                i += ch.len_utf8();
            } else {
                break;
            }
            continue;
        }
        let open_start = i;
        while bytes.get(i) == Some(&b'`') {
            i += 1;
        }
        let ticks = i - open_start;
        let mut scan = i;
        let mut close_end = None;
        while scan < bytes.len() {
            if bytes.get(scan) == Some(&b'`') {
                let run_start = scan;
                while bytes.get(scan) == Some(&b'`') {
                    scan += 1;
                }
                if scan - run_start == ticks {
                    close_end = Some(scan);
                    break;
                }
            } else {
                scan += 1;
            }
        }
        if let Some(end) = close_end {
            out.push('x');
            i = end;
        } else if let Some(raw_ticks) = line.get(open_start..i) {
            out.push_str(raw_ticks);
        }
    }
    out
}

fn is_heading_level_4_plus(trimmed: &str) -> bool {
    let hashes = trimmed.bytes().take_while(|&b| b == b'#').count();
    hashes >= 4
        && trimmed
            .as_bytes()
            .get(hashes)
            .is_none_or(|b| *b == b' ' || *b == b'\t')
}

fn is_blockquote_line(trimmed: &str) -> bool {
    trimmed == ">"
        || trimmed.starts_with("> ")
        || trimmed.starts_with(">\t")
        || trimmed.starts_with(">>")
}

fn is_table_line(trimmed: &str) -> bool {
    if !trimmed.contains('|') {
        return false;
    }
    let pipe_count = trimmed.bytes().filter(|&b| b == b'|').count();
    if trimmed.starts_with('|') && pipe_count >= 2 {
        return true;
    }
    let has_dash = trimmed.bytes().any(|b| b == b'-');
    has_dash
        && trimmed
            .bytes()
            .all(|b| matches!(b, b'|' | b'-' | b':' | b' ' | b'\t'))
}

fn strip_leading_bullet(trimmed: &str) -> &str {
    for prefix in ["- ", "* ", "+ ", "-\t", "*\t", "+\t"] {
        if let Some(rest) = trimmed.strip_prefix(prefix) {
            return rest.trim_start();
        }
    }
    trimmed
}

fn is_word_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric()
}

fn has_double_delim_emphasis(bytes: &[u8], delim: u8, word_bounded: bool) -> bool {
    let mut i = 0;
    while i + 2 < bytes.len() {
        let is_pair = bytes.get(i) == Some(&delim) && bytes.get(i + 1) == Some(&delim);
        let left_ok = !word_bounded
            || i.checked_sub(1)
                .and_then(|p| bytes.get(p))
                .is_none_or(|&b| !is_word_byte(b));
        let open_inner_ok = bytes
            .get(i + 2)
            .is_some_and(|&b| !b.is_ascii_whitespace() && b != delim);
        if is_pair && left_ok && open_inner_ok {
            let mut j = i + 3;
            while j + 1 < bytes.len() {
                if bytes.get(j) == Some(&delim)
                    && bytes.get(j + 1) == Some(&delim)
                    && bytes.get(j - 1).is_some_and(|&b| !b.is_ascii_whitespace())
                    && (!word_bounded || bytes.get(j + 2).is_none_or(|&b| !is_word_byte(b)))
                {
                    return true;
                }
                j += 1;
            }
        }
        i += 1;
    }
    false
}

fn has_single_delim_emphasis(bytes: &[u8], delim: u8, word_bounded: bool) -> bool {
    let mut i = 0;
    while i + 1 < bytes.len() {
        let is_single = bytes.get(i) == Some(&delim)
            && i.checked_sub(1)
                .and_then(|p| bytes.get(p))
                .is_none_or(|&b| b != delim)
            && bytes.get(i + 1).is_none_or(|&b| b != delim);
        let left_ok = !word_bounded
            || i.checked_sub(1)
                .and_then(|p| bytes.get(p))
                .is_none_or(|&b| !is_word_byte(b));
        let open_inner_ok = bytes.get(i + 1).is_some_and(|&b| !b.is_ascii_whitespace());
        if is_single && left_ok && open_inner_ok {
            let mut j = i + 2;
            while j < bytes.len() {
                let close_single = bytes.get(j) == Some(&delim)
                    && bytes
                        .get(j - 1)
                        .is_some_and(|&b| b != delim && !b.is_ascii_whitespace())
                    && bytes.get(j + 1).is_none_or(|&b| b != delim);
                let right_ok = !word_bounded || bytes.get(j + 1).is_none_or(|&b| !is_word_byte(b));
                if close_single && right_ok {
                    return true;
                }
                j += 1;
            }
        }
        i += 1;
    }
    false
}

fn is_horizontal_rule_line(trimmed: &str) -> bool {
    let mut marker: Option<u8> = None;
    let mut count = 0usize;
    for b in trimmed.bytes() {
        if b == b' ' || b == b'\t' {
            continue;
        }
        if !matches!(b, b'-' | b'*' | b'_') {
            return false;
        }
        match marker {
            None => {
                marker = Some(b);
                count = 1;
            }
            Some(m) if m == b => count += 1,
            Some(_) => return false,
        }
    }
    count >= 3
}

fn check_minimal_markdown_line(rel: &str, line_no: usize, line: &str, findings: &mut Vec<Finding>) {
    let trimmed = line.trim_start();
    if is_horizontal_rule_line(trimmed) {
        findings.push(Finding::error(
            rel,
            line_no,
            "doc-minimal-markdown",
            "Minimal markdown violation: horizontal rule (`---`, `***`, or `___`) is forbidden in `AGENTS.md` and `SOUL.md`.",
            MINIMAL_MD_FIX_HINT,
        ));
        return;
    }
    if is_heading_level_4_plus(trimmed) {
        findings.push(Finding::error(
            rel,
            line_no,
            "doc-minimal-markdown",
            "Minimal markdown violation: level-4+ heading (`####` or deeper) is forbidden in `AGENTS.md` and `SOUL.md`.",
            MINIMAL_MD_FIX_HINT,
        ));
    }
    if is_blockquote_line(trimmed) {
        findings.push(Finding::error(
            rel,
            line_no,
            "doc-minimal-markdown",
            "Minimal markdown violation: blockquote (`> ...`) is forbidden in `AGENTS.md` and `SOUL.md`.",
            MINIMAL_MD_FIX_HINT,
        ));
    }
    let stripped = strip_inline_code(line);
    let stripped_trimmed = stripped.trim();
    if is_table_line(stripped_trimmed) {
        findings.push(Finding::error(
            rel,
            line_no,
            "doc-minimal-markdown",
            "Minimal markdown violation: Markdown table (`| ... |`) is forbidden in `AGENTS.md` and `SOUL.md`.",
            MINIMAL_MD_FIX_HINT,
        ));
    }
    let body_bytes = strip_leading_bullet(stripped.trim_start()).as_bytes();
    if has_double_delim_emphasis(body_bytes, b'*', false)
        || has_double_delim_emphasis(body_bytes, b'_', true)
    {
        findings.push(Finding::error(
            rel,
            line_no,
            "doc-minimal-markdown",
            "Minimal markdown violation: bold syntax (`**...**` or `__...__`) is forbidden in `AGENTS.md` and `SOUL.md`.",
            MINIMAL_MD_FIX_HINT,
        ));
    }
    if has_single_delim_emphasis(body_bytes, b'*', false)
        || has_single_delim_emphasis(body_bytes, b'_', true)
    {
        findings.push(Finding::error(
            rel,
            line_no,
            "doc-minimal-markdown",
            "Minimal markdown violation: italic syntax (`*...*` or `_..._`) is forbidden in `AGENTS.md` and `SOUL.md`.",
            MINIMAL_MD_FIX_HINT,
        ));
    }
    if has_double_delim_emphasis(body_bytes, b'~', false) {
        findings.push(Finding::error(
            rel,
            line_no,
            "doc-minimal-markdown",
            "Minimal markdown violation: strikethrough (`~~...~~`) is forbidden in `AGENTS.md` and `SOUL.md`.",
            MINIMAL_MD_FIX_HINT,
        ));
    }
}

/// Enforces strict minimal markdown formatting (no bold, italic, tables, blockquotes,
/// horizontal rules, or level-4+ headings outside fenced code blocks and inline code spans)
/// on `AGENTS.md` and `SOUL.md`.
pub(crate) fn scan_minimal_markdown(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    if !is_minimal_markdown_doc(rel) {
        return;
    }
    let mut fence: Option<(u8, usize)> = None;
    let mut in_frontmatter = false;
    for (idx, line) in text.lines().enumerate() {
        let trimmed = line.trim_start();
        if idx == 0 && trimmed.trim_end() == "---" {
            in_frontmatter = true;
            continue;
        }
        if in_frontmatter {
            if trimmed.trim_end() == "---" {
                in_frontmatter = false;
            }
            continue;
        }
        if let Some((marker, min_len)) = fence {
            if is_fence_closer(trimmed, marker, min_len) {
                fence = None;
            }
            continue;
        }
        if let Some(opened) = parse_fence_opener(trimmed) {
            fence = Some(opened);
            continue;
        }
        check_minimal_markdown_line(rel, idx + 1, line, findings);
    }
}
