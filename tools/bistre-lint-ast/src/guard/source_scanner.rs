//! Balanced Rust/Dart brace, comment, and string scanners for `cfg(test)` stripping and test extraction.
//!
//! Rust port of `tools/bistre_guard/lib/source_scanner.dart`.

use crate::guard::fs_util::lazy_re;

lazy_re!(RE_RUST_TEST_ATTR, r"^#\[\s*(?:[A-Za-z0-9_]+::)*test\b");
lazy_re!(
    RE_RUST_FN_SIG,
    r"^(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?(?:unsafe\s+)?fn\s+([A-Za-z0-9_]+)"
);

/// One extracted Rust `#[test]` / `#[tokio::test]` function block.
#[derive(Debug, Clone)]
pub(crate) struct RustTestBlock {
    pub(crate) name: String,
    pub(crate) start_line: usize,
    pub(crate) body: String,
    pub(crate) should_panic: bool,
}

/// Strips every `#[cfg(test)]` / `#[cfg(all(..., test, ...))]` item preserving newlines.
pub(crate) fn strip_rust_cfg_test_blocks(content: &str) -> String {
    let bytes = content.as_bytes();
    let mut out = bytes.to_vec();
    let len = bytes.len();
    let mut i = 0;
    while i < len {
        let skip = skip_rust_non_code(bytes, i);
        if skip > i {
            i = skip;
            continue;
        }
        if bytes.get(i) == Some(&b'#') && bytes.get(i + 1) == Some(&b'[') {
            let attr_end = match_balanced_rust(bytes, i + 1, b'[', b']');
            if attr_end > i + 1
                && let Some(attr_str) = content.get(i..attr_end)
                && is_cfg_test_attr(attr_str)
            {
                let item_end = find_annotated_rust_item_end(bytes, attr_end);
                blank_preserving_newlines(&mut out, i, item_end);
                i = item_end;
                continue;
            }
        }
        i += 1;
    }
    match String::from_utf8(out) {
        Ok(s) => s,
        Err(_) => content.to_owned(),
    }
}

fn is_cfg_test_attr(attr_text: &str) -> bool {
    let compact: String = attr_text.chars().filter(|c| !c.is_whitespace()).collect();
    if compact == "#[cfg(test)]" {
        return true;
    }
    if compact.starts_with("#[cfg(all(") {
        return compact
            .split(['(', ')', ',', '[', ']'])
            .any(|tok| tok == "test");
    }
    false
}

/// Extracts all Rust `#[test]` and `#[tokio::test]` functions with balanced brace bodies.
pub(crate) fn extract_rust_test_blocks(content: &str) -> Vec<RustTestBlock> {
    let bytes = content.as_bytes();
    let len = bytes.len();
    let mut blocks = Vec::new();
    let mut i = 0;
    while i < len {
        let skip = skip_rust_non_code(bytes, i);
        if skip > i {
            i = skip;
            continue;
        }
        if bytes.get(i) == Some(&b'#') && bytes.get(i + 1) == Some(&b'[') {
            let attr_end = match_balanced_rust(bytes, i + 1, b'[', b']');
            let attr_text = content.get(i..attr_end).unwrap_or("");
            if RE_RUST_TEST_ATTR
                .as_ref()
                .is_some_and(|re| re.is_match(attr_text))
                && let Some((block, next_pos)) =
                    parse_rust_test_after_attr(content, bytes, attr_end)
            {
                blocks.push(block);
                i = next_pos;
                continue;
            }
            i = attr_end;
            continue;
        }
        i += 1;
    }
    blocks
}

fn parse_rust_test_after_attr(
    content: &str,
    bytes: &[u8],
    attr_end: usize,
) -> Option<(RustTestBlock, usize)> {
    let len = bytes.len();
    let mut cursor = attr_end;
    let mut should_panic = false;
    while cursor < len {
        cursor = skip_ws_and_comments(bytes, cursor);
        if bytes.get(cursor) == Some(&b'#') && bytes.get(cursor + 1) == Some(&b'[') {
            let next_end = match_balanced_rust(bytes, cursor + 1, b'[', b']');
            if content
                .get(cursor..next_end)
                .is_some_and(|s| s.contains("should_panic"))
            {
                should_panic = true;
            }
            cursor = next_end;
            continue;
        }
        break;
    }
    let tail = content.get(cursor..)?;
    let caps = RE_RUST_FN_SIG.as_ref()?.captures(tail)?;
    let name = caps.get(1)?.as_str().to_owned();
    let sig_end = cursor + caps.get(0)?.end();
    let open_brace = find_next_rust_top_level_char(bytes, sig_end, b'{', Some(b';'))?;
    let close_end = match_balanced_rust(bytes, open_brace, b'{', b'}');
    let start_line = content
        .get(..cursor)
        .unwrap_or("")
        .bytes()
        .filter(|&b| b == b'\n')
        .count()
        + 1;
    let body = content.get(open_brace..close_end).unwrap_or("").to_owned();
    Some((
        RustTestBlock {
            name,
            start_line,
            body,
            should_panic,
        },
        close_end,
    ))
}

pub(crate) fn find_annotated_rust_item_end(bytes: &[u8], start: usize) -> usize {
    let mut i = start;
    let mut paren = 0usize;
    let mut bracket = 0usize;
    while i < bytes.len() {
        let skip = skip_rust_non_code(bytes, i);
        if skip > i {
            i = skip;
            continue;
        }
        match bytes.get(i).copied() {
            Some(b'(') => paren += 1,
            Some(b')') if paren > 0 => paren -= 1,
            Some(b'[') => bracket += 1,
            Some(b']') if bracket > 0 => bracket -= 1,
            Some(b';') if paren == 0 && bracket == 0 => return i + 1,
            Some(b'{') if paren == 0 && bracket == 0 => {
                let end = match_balanced_rust(bytes, i, b'{', b'}');
                let j = skip_ws_and_comments(bytes, end);
                return if bytes.get(j) == Some(&b';') {
                    j + 1
                } else {
                    end
                };
            }
            _ => {}
        }
        i += 1;
    }
    bytes.len()
}

pub(crate) fn find_next_rust_top_level_char(
    bytes: &[u8],
    start: usize,
    target: u8,
    stop_at: Option<u8>,
) -> Option<usize> {
    let mut i = start;
    let mut paren = 0usize;
    let mut bracket = 0usize;
    while i < bytes.len() {
        let skip = skip_rust_non_code(bytes, i);
        if skip > i {
            i = skip;
            continue;
        }
        let b = bytes.get(i).copied()?;
        if b == b'(' {
            paren += 1;
        } else if b == b')' && paren > 0 {
            paren -= 1;
        } else if b == b'[' {
            bracket += 1;
        } else if b == b']' && bracket > 0 {
            bracket -= 1;
        } else if paren == 0 && bracket == 0 {
            if b == target {
                return Some(i);
            }
            if stop_at == Some(b) {
                return None;
            }
        }
        i += 1;
    }
    None
}

pub(crate) fn match_balanced_rust(bytes: &[u8], open_idx: usize, open: u8, close: u8) -> usize {
    let mut depth = 0usize;
    let mut i = open_idx;
    while i < bytes.len() {
        let skip = skip_rust_non_code(bytes, i);
        if skip > i {
            i = skip;
            continue;
        }
        if bytes.get(i) == Some(&open) {
            depth += 1;
        } else if bytes.get(i) == Some(&close) {
            depth = depth.saturating_sub(1);
            if depth == 0 {
                return i + 1;
            }
        }
        i += 1;
    }
    bytes.len()
}

fn skip_ws_and_comments(bytes: &[u8], mut i: usize) -> usize {
    while let Some(&b) = bytes.get(i) {
        if matches!(b, b' ' | b'\t' | b'\n' | b'\r') {
            i += 1;
            continue;
        }
        if b == b'/' && matches!(bytes.get(i + 1), Some(b'/' | b'*')) {
            i = skip_rust_non_code(bytes, i);
            continue;
        }
        break;
    }
    i
}

/// Skips Rust comments, normal/raw/byte strings, and char literals.
pub(crate) fn skip_rust_non_code(bytes: &[u8], i: usize) -> usize {
    let Some(&b) = bytes.get(i) else { return i };
    if b == b'/' && bytes.get(i + 1) == Some(&b'/') {
        let mut j = i + 2;
        while bytes.get(j).is_some_and(|&c| c != b'\n') {
            j += 1;
        }
        return j;
    }
    if b == b'/' && bytes.get(i + 1) == Some(&b'*') {
        return skip_nested_block_comment(bytes, i + 2);
    }
    if b == b'r' || (matches!(b, b'b' | b'c') && bytes.get(i + 1) == Some(&b'r')) {
        let prev_ident = i > 0 && bytes.get(i - 1).is_some_and(|&c| is_ident_byte(c));
        if !prev_ident
            && let Some(end) = try_skip_raw_string(bytes, if b == b'r' { i + 1 } else { i + 2 })
        {
            return end;
        }
    }
    if b == b'"' {
        return skip_quoted_string(bytes, i + 1);
    }
    if b == b'\'' {
        return try_skip_char_literal(bytes, i);
    }
    i
}

fn skip_nested_block_comment(bytes: &[u8], mut j: usize) -> usize {
    let mut depth = 1usize;
    while j < bytes.len() && depth > 0 {
        if bytes.get(j) == Some(&b'/') && bytes.get(j + 1) == Some(&b'*') {
            depth += 1;
            j += 2;
        } else if bytes.get(j) == Some(&b'*') && bytes.get(j + 1) == Some(&b'/') {
            depth -= 1;
            j += 2;
        } else {
            j += 1;
        }
    }
    j
}

fn try_skip_raw_string(bytes: &[u8], mut j: usize) -> Option<usize> {
    let mut hashes = 0usize;
    while bytes.get(j) == Some(&b'#') {
        hashes += 1;
        j += 1;
    }
    if bytes.get(j) != Some(&b'"') {
        return None;
    }
    j += 1;
    while j < bytes.len() {
        if bytes.get(j) == Some(&b'"') {
            let mut matched = 0usize;
            while matched < hashes && bytes.get(j + 1 + matched) == Some(&b'#') {
                matched += 1;
            }
            if matched == hashes {
                return Some(j + 1 + hashes);
            }
        }
        j += 1;
    }
    Some(bytes.len())
}

fn skip_quoted_string(bytes: &[u8], mut j: usize) -> usize {
    while let Some(&c) = bytes.get(j) {
        if c == b'\\' {
            j += 2;
            continue;
        }
        if c == b'"' {
            return j + 1;
        }
        j += 1;
    }
    bytes.len()
}

fn try_skip_char_literal(bytes: &[u8], i: usize) -> usize {
    let Some(&next) = bytes.get(i + 1) else {
        return i;
    };
    if next == b'\\' {
        let limit = (i + 14).min(bytes.len());
        for j in (i + 2)..limit {
            if bytes.get(j) == Some(&b'\'') {
                return j + 1;
            }
            if bytes.get(j) == Some(&b'\n') {
                break;
            }
        }
        return i;
    }
    if next != b'\'' && next != b'\n' && bytes.get(i + 2) == Some(&b'\'') {
        return i + 3;
    }
    i
}

pub(crate) fn blank_preserving_newlines(buf: &mut [u8], start: usize, end: usize) {
    let limit = end.min(buf.len());
    if let Some(slice) = buf.get_mut(start..limit) {
        for b in slice {
            if *b != b'\n' && *b != b'\r' {
                *b = b' ';
            }
        }
    }
}

pub(crate) fn is_inside_line_comment(s: &str, pos: usize) -> bool {
    let prefix = s.get(..pos).unwrap_or("");
    let line_start = prefix.rfind('\n').map_or(0, |idx| idx + 1);
    s.get(line_start..pos)
        .unwrap_or("")
        .trim_start()
        .starts_with("//")
}

pub(crate) const fn is_ident_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}
