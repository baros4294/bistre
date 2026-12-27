//! Lightweight Dart lexical scanner and map-literal parser for i18n checks.

use std::collections::BTreeSet;

pub(super) struct ParsedMapLiteral {
    pub(super) unconditional: BTreeSet<String>,
    pub(super) conditional: BTreeSet<String>,
    pub(super) is_dynamic: bool,
}

impl ParsedMapLiteral {
    pub(super) fn all_keys(&self) -> BTreeSet<String> {
        self.unconditional
            .union(&self.conditional)
            .cloned()
            .collect()
    }
}

pub(super) fn strip_outer_parens(mut s: &str) -> &str {
    while s.starts_with('(') && s.ends_with(')') {
        let bytes = s.as_bytes();
        if find_matching_delim(bytes, 0, b'(', b')') == Some(bytes.len() - 1)
            && let Some(inner) = s.get(1..s.len() - 1)
        {
            s = inner.trim();
            continue;
        }
        break;
    }
    s
}

pub(super) fn split_top_level_ternary(s: &str) -> Option<(&str, &str, &str)> {
    let bytes = s.as_bytes();
    let mut i = 0;
    let mut depth: usize = 0;
    let mut q_pos: Option<usize> = None;
    let mut ternary_depth: usize = 0;
    while i < bytes.len() {
        let next = skip_comment_or_string(bytes, i);
        if next > i {
            i = next;
            continue;
        }
        match bytes.get(i).copied() {
            Some(b'(' | b'[' | b'{') => depth += 1,
            Some(b')' | b']' | b'}') => depth = depth.saturating_sub(1),
            Some(b'?')
                if depth == 0
                    && bytes.get(i + 1) != Some(&b'?')
                    && bytes.get(i + 1) != Some(&b'.') =>
            {
                if q_pos.is_none() {
                    q_pos = Some(i);
                } else {
                    ternary_depth += 1;
                }
            }
            Some(b':') if depth == 0 && q_pos.is_some() => {
                if ternary_depth == 0 {
                    let q = q_pos?;
                    return Some((s.get(..q)?, s.get(q + 1..i)?, s.get(i + 1..)?));
                }
                ternary_depth -= 1;
            }
            _ => {}
        }
        i += 1;
    }
    None
}

pub(super) fn parse_map_literal_at(src: &str, start: usize) -> Option<(ParsedMapLiteral, usize)> {
    let bytes = src.as_bytes();
    let mut pos = skip_ws_and_comments(bytes, start);
    if bytes.get(pos..pos + 5) == Some(b"const")
        && !bytes.get(pos + 5).is_some_and(|&c| is_ident_byte(c))
    {
        pos = skip_ws_and_comments(bytes, pos + 5);
    }
    if bytes.get(pos) == Some(&b'<') {
        let close_angle = find_matching_angle(bytes, pos)?;
        pos = skip_ws_and_comments(bytes, close_angle + 1);
    }
    if bytes.get(pos) != Some(&b'{') {
        return None;
    }
    let close_brace = find_matching_delim(bytes, pos, b'{', b'}')?;
    let inner = src.get(pos + 1..close_brace)?;

    let mut parsed = ParsedMapLiteral {
        unconditional: BTreeSet::new(),
        conditional: BTreeSet::new(),
        is_dynamic: false,
    };

    for entry in split_top_level_commas(inner) {
        parse_map_entry(entry, &mut parsed);
    }
    Some((parsed, close_brace + 1))
}

fn parse_map_entry(entry: &str, parsed: &mut ParsedMapLiteral) {
    let trimmed = entry.trim();
    if trimmed.is_empty() {
        return;
    }
    if trimmed.starts_with("...") || is_keyword_prefix(trimmed, "for") {
        parsed.is_dynamic = true;
        return;
    }

    let (body, mut is_cond) = if is_keyword_prefix(trimmed, "if") {
        let bytes = trimmed.as_bytes();
        let after_if = skip_ws_and_comments(bytes, 2);
        let Some(close_cond) = find_matching_delim(bytes, after_if, b'(', b')') else {
            parsed.is_dynamic = true;
            return;
        };
        let rest = trimmed.get(close_cond + 1..).unwrap_or("").trim();
        (rest, true)
    } else {
        (trimmed, false)
    };

    let Some((key, after_key)) = parse_dart_string_literal(body) else {
        parsed.is_dynamic = true;
        return;
    };
    let bytes = body.as_bytes();
    let colon = skip_ws_and_comments(bytes, after_key);
    if bytes.get(colon) != Some(&b':') {
        parsed.is_dynamic = true;
        return;
    }
    let val_start = skip_ws_and_comments(bytes, colon + 1);
    if bytes.get(val_start) == Some(&b'?') {
        is_cond = true;
    }
    if is_cond {
        parsed.conditional.insert(key);
    } else {
        parsed.unconditional.insert(key);
    }
}

fn is_keyword_prefix(s: &str, kw: &str) -> bool {
    s.starts_with(kw)
        && s.as_bytes()
            .get(kw.len())
            .is_some_and(|&b| !is_ident_byte(b))
}

fn parse_dart_string_literal(s: &str) -> Option<(String, usize)> {
    let bytes = s.as_bytes();
    let (raw, q_pos) = if bytes.first() == Some(&b'r') && matches!(bytes.get(1), Some(b'\'' | b'"'))
    {
        (true, 1)
    } else if matches!(bytes.first(), Some(b'\'' | b'"')) {
        (false, 0)
    } else {
        return None;
    };
    let quote = *bytes.get(q_pos)?;
    if bytes.get(q_pos + 1) == Some(&quote) && bytes.get(q_pos + 2) == Some(&quote) {
        return None;
    }
    let mut i = q_pos + 1;
    let mut out = String::new();
    while let Some(&b) = bytes.get(i) {
        if b == quote {
            return Some((out, i + 1));
        }
        if !raw && b == b'$' {
            return None;
        }
        if !raw && b == b'\\' {
            let escaped = *bytes.get(i + 1)?;
            out.push(char::from(escaped));
            i += 2;
            continue;
        }
        let ch = s.get(i..)?.chars().next()?;
        out.push(ch);
        i += ch.len_utf8();
    }
    None
}

pub(super) fn split_top_level_commas(s: &str) -> Vec<&str> {
    let bytes = s.as_bytes();
    let mut out = Vec::new();
    let mut depth: usize = 0;
    let mut start = 0;
    let mut i = 0;
    while i < bytes.len() {
        let next = skip_comment_or_string(bytes, i);
        if next > i {
            i = next;
            continue;
        }
        match bytes.get(i).copied() {
            Some(b'(' | b'[' | b'{') => depth += 1,
            Some(b')' | b']' | b'}') => depth = depth.saturating_sub(1),
            Some(b',') if depth == 0 => {
                if let Some(part) = s.get(start..i) {
                    let trimmed = part.trim();
                    if !trimmed.is_empty() {
                        out.push(trimmed);
                    }
                }
                start = i + 1;
            }
            _ => {}
        }
        i += 1;
    }
    if let Some(tail) = s.get(start..) {
        let trimmed = tail.trim();
        if !trimmed.is_empty() {
            out.push(trimmed);
        }
    }
    out
}

pub(super) fn find_matching_delim(
    bytes: &[u8],
    open_pos: usize,
    open: u8,
    close: u8,
) -> Option<usize> {
    if bytes.get(open_pos) != Some(&open) {
        return None;
    }
    let mut depth: usize = 0;
    let mut i = open_pos;
    while i < bytes.len() {
        let next = skip_comment_or_string(bytes, i);
        if next > i {
            i = next;
            continue;
        }
        let b = *bytes.get(i)?;
        if b == open {
            depth += 1;
        } else if b == close {
            depth -= 1;
            if depth == 0 {
                return Some(i);
            }
        }
        i += 1;
    }
    None
}

fn find_matching_angle(bytes: &[u8], open_pos: usize) -> Option<usize> {
    if bytes.get(open_pos) != Some(&b'<') {
        return None;
    }
    let mut depth: usize = 0;
    let mut i = open_pos;
    while let Some(&b) = bytes.get(i) {
        if b == b'<' {
            depth += 1;
        } else if b == b'>' {
            depth -= 1;
            if depth == 0 {
                return Some(i);
            }
        } else if matches!(b, b';' | b'{' | b'}') {
            return None;
        }
        i += 1;
    }
    None
}

pub(super) fn skip_ws_and_comments(bytes: &[u8], mut i: usize) -> usize {
    while i < bytes.len() {
        if bytes.get(i).is_some_and(u8::is_ascii_whitespace) {
            i += 1;
            continue;
        }
        let next = skip_comment(bytes, i);
        if next > i {
            i = next;
            continue;
        }
        break;
    }
    i
}

pub(super) fn skip_comment_or_string(bytes: &[u8], i: usize) -> usize {
    let after_comment = skip_comment(bytes, i);
    if after_comment > i {
        return after_comment;
    }
    skip_dart_string(bytes, i)
}

fn skip_comment(bytes: &[u8], i: usize) -> usize {
    if bytes.get(i) == Some(&b'/') && bytes.get(i + 1) == Some(&b'/') {
        let mut j = i + 2;
        while bytes.get(j).is_some_and(|&b| b != b'\n') {
            j += 1;
        }
        return j;
    }
    if bytes.get(i) == Some(&b'/') && bytes.get(i + 1) == Some(&b'*') {
        let mut j = i + 2;
        while j + 1 < bytes.len() {
            if bytes.get(j) == Some(&b'*') && bytes.get(j + 1) == Some(&b'/') {
                return j + 2;
            }
            j += 1;
        }
        return bytes.len();
    }
    i
}

fn skip_dart_string(bytes: &[u8], i: usize) -> usize {
    let (raw, q_pos) =
        if bytes.get(i) == Some(&b'r') && matches!(bytes.get(i + 1), Some(b'\'' | b'"')) {
            (true, i + 1)
        } else if matches!(bytes.get(i), Some(b'\'' | b'"')) {
            (false, i)
        } else {
            return i;
        };
    let Some(&quote) = bytes.get(q_pos) else {
        return i;
    };
    let triple = bytes.get(q_pos + 1) == Some(&quote) && bytes.get(q_pos + 2) == Some(&quote);
    let mut j = if triple { q_pos + 3 } else { q_pos + 1 };
    while let Some(&b) = bytes.get(j) {
        if !raw && b == b'\\' {
            j += 2;
            continue;
        }
        if triple {
            if b == quote && bytes.get(j + 1) == Some(&quote) && bytes.get(j + 2) == Some(&quote) {
                return j + 3;
            }
        } else if b == quote {
            return j + 1;
        }
        j += 1;
    }
    bytes.len()
}

pub(super) fn scan_ident_end(bytes: &[u8], start: usize) -> usize {
    let mut i = start;
    while bytes.get(i).is_some_and(|&b| is_ident_byte(b)) {
        i += 1;
    }
    i
}

pub(super) fn is_ident_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

pub(super) fn line_number_at(src: &str, offset: usize) -> usize {
    src.get(..offset).map_or(1, |prefix| {
        prefix.bytes().filter(|&b| b == b'\n').count() + 1
    })
}

pub(super) fn match_direct_t_call(bytes: &[u8], i: usize) -> Option<usize> {
    if *bytes.get(i)? != b't' {
        return None;
    }
    let prev = i.checked_sub(1).and_then(|p| bytes.get(p).copied());
    let name_end = if prev == Some(b'.') {
        i + 1
    } else if prev.is_some_and(is_ident_byte) {
        return None;
    } else if bytes.get(i + 1) == Some(&b'r') {
        i + 2
    } else {
        i + 1
    };
    if bytes.get(name_end).is_some_and(|&c| is_ident_byte(c)) {
        return None;
    }
    let after = skip_ws_and_comments(bytes, name_end);
    (bytes.get(after) == Some(&b'(')).then_some(after)
}

pub(super) fn strip_named_args_prefix(bytes: &[u8], i: usize) -> Option<usize> {
    if bytes.get(i..i + 4) != Some(b"args") || bytes.get(i + 4).is_some_and(|&c| is_ident_byte(c)) {
        return None;
    }
    let after = skip_ws_and_comments(bytes, i + 4);
    (bytes.get(after) == Some(&b':')).then_some(after + 1)
}

pub(super) fn is_show_toast_call(src: &str, key_pos: usize) -> bool {
    let start = key_pos.saturating_sub(64);
    src.get(start..key_pos)
        .is_some_and(|prefix| prefix.contains("showToast("))
}

pub(super) fn extract_key_expr_idents(expr: &str) -> Option<Vec<String>> {
    let mut out = Vec::new();
    collect_key_expr_idents(expr, &mut out).then_some(out)
}

fn collect_key_expr_idents(expr: &str, out: &mut Vec<String>) -> bool {
    let trimmed = strip_outer_parens(expr.trim());
    if let Some(ident) = trimmed.strip_prefix("L10nKey.")
        && !ident.is_empty()
        && !matches!(ident, "tryFromKey" | "values")
        && ident.bytes().all(is_ident_byte)
    {
        out.push(ident.to_owned());
        return true;
    }
    let Some((_cond, then_branch, else_branch)) = split_top_level_ternary(trimmed) else {
        return false;
    };
    collect_key_expr_idents(then_branch, out) && collect_key_expr_idents(else_branch, out)
}
