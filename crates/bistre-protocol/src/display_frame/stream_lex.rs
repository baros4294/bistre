//! Allocation-light line lexing helpers for [`super::stream::StreamFrameProjector`].
//!
//! Classifies completed Markdown lines from borrowed slices into compact stack enums
//! so the incremental projector can detect top-level block boundaries without per-line
//! `String` cloning or case-folding allocations.

/// Top-level block kind implied by the first non-blank line after a commit.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum BlockStarter {
    Paragraph,
    List,
    BlockQuote,
}

/// Classification of a completed line while outside any open code fence.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum NonFenceKind {
    Blank,
    DisplayMathDelim,
    FenceOpen {
        ch: u8,
        len: usize,
        lang: String,
    },
    Content {
        details_open: bool,
        details_close: bool,
        starter: BlockStarter,
    },
}

/// Stack classification of a completed non-fence line.
#[derive(Debug, PartialEq, Eq)]
pub(super) struct ClassifiedLine {
    pub(super) is_list_continuation: bool,
    pub(super) kind: NonFenceKind,
}

/// Classifies a completed line while outside any open fence.
pub(super) fn classify_non_fence_line(line: &str) -> ClassifiedLine {
    let trimmed = line.trim();
    if trimmed.is_empty() {
        return ClassifiedLine {
            is_list_continuation: false,
            kind: NonFenceKind::Blank,
        };
    }

    let is_list_continuation = is_list_continuation(line);
    if trimmed == "$$" {
        return ClassifiedLine {
            is_list_continuation,
            kind: NonFenceKind::DisplayMathDelim,
        };
    }

    if let Some((ch, len, info)) = parse_fence_open(line) {
        let lang = info.split_whitespace().next().unwrap_or("").to_owned();
        return ClassifiedLine {
            is_list_continuation,
            kind: NonFenceKind::FenceOpen { ch, len, lang },
        };
    }

    let starter = if is_list_marker(line) {
        BlockStarter::List
    } else if trimmed.starts_with('>') {
        BlockStarter::BlockQuote
    } else {
        BlockStarter::Paragraph
    };

    ClassifiedLine {
        is_list_continuation,
        kind: NonFenceKind::Content {
            details_open: contains_ascii_ci(trimmed, b"<details"),
            details_close: contains_ascii_ci(trimmed, b"</details>"),
            starter,
        },
    }
}

/// Returns whether a fence language requires AST projection instead of zero-copy code slicing.
pub(super) fn is_special_fence_lang(lang: &str) -> bool {
    lang.eq_ignore_ascii_case("mermaid")
        || lang.eq_ignore_ascii_case("svg")
        || lang.eq_ignore_ascii_case("math")
        || lang.eq_ignore_ascii_case("latex")
        || lang.eq_ignore_ascii_case("tex")
}

/// Returns whether `line` begins with an `<svg` tag (ASCII case-insensitive) after leading spaces.
pub(super) fn starts_with_svg_tag(line: &str) -> bool {
    line.trim_start()
        .as_bytes()
        .get(..4)
        .is_some_and(|prefix| prefix.eq_ignore_ascii_case(b"<svg"))
}

/// Parses an opening fenced code delimiter (` ``` ` or `~~~`) with up to 3 leading spaces.
pub(super) fn parse_fence_open(line: &str) -> Option<(u8, usize, &str)> {
    let trimmed = line.trim_end_matches(['\r', '\n']);
    let bytes = trimmed.as_bytes();
    let mut indent = 0;
    while indent < 3 && bytes.get(indent) == Some(&b' ') {
        indent += 1;
    }
    let ch = *bytes.get(indent)?;
    if ch != b'`' && ch != b'~' {
        return None;
    }
    let mut len = 0;
    while bytes.get(indent + len) == Some(&ch) {
        len += 1;
    }
    if len < 3 {
        return None;
    }
    let info = trimmed.get(indent + len..)?.trim();
    if ch == b'`' && info.contains('`') {
        return None;
    }
    Some((ch, len, info))
}

/// Returns whether `line` closes an open fence matching `fence_char` with at least `fence_len` chars.
pub(super) fn is_fence_close(line: &str, fence_char: u8, fence_len: usize) -> bool {
    let trimmed = line.trim_end_matches(['\r', '\n']);
    let bytes = trimmed.as_bytes();
    let mut indent = 0;
    while indent < 3 && bytes.get(indent) == Some(&b' ') {
        indent += 1;
    }
    let mut count = 0;
    while bytes.get(indent + count) == Some(&fence_char) {
        count += 1;
    }
    if count < fence_len {
        return false;
    }
    trimmed
        .get(indent + count..)
        .is_some_and(|rest| rest.trim().is_empty())
}

/// Returns whether `line` starts with an unordered (`-`, `*`, `+`) or ordered (`1.`, `1)`) list marker.
pub(super) fn is_list_marker(line: &str) -> bool {
    let bytes = line.as_bytes();
    let mut i = 0;
    while i < 3 && bytes.get(i) == Some(&b' ') {
        i += 1;
    }
    let Some(&first) = bytes.get(i) else {
        return false;
    };
    if matches!(first, b'-' | b'*' | b'+') {
        return bytes.get(i + 1).is_some_and(u8::is_ascii_whitespace);
    }
    if first.is_ascii_digit() {
        let mut digits = 0;
        while digits < 9 && bytes.get(i + digits).is_some_and(u8::is_ascii_digit) {
            digits += 1;
        }
        let punct = bytes.get(i + digits).copied();
        let after = bytes.get(i + digits + 1);
        return matches!(punct, Some(b'.' | b')')) && after.is_some_and(u8::is_ascii_whitespace);
    }
    false
}

/// Returns whether `line` continues a list after a blank line.
pub(super) fn is_list_continuation(line: &str) -> bool {
    is_list_marker(line) || line.starts_with("  ") || line.starts_with('\t')
}

fn contains_ascii_ci(haystack: &str, needle: &[u8]) -> bool {
    if needle.is_empty() {
        return true;
    }
    haystack
        .as_bytes()
        .windows(needle.len())
        .any(|window| window.eq_ignore_ascii_case(needle))
}
