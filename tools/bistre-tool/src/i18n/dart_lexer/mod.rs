//! Lightweight Dart lexical scanner for i18n checks.

mod expr_parse;

pub(super) use crate::scan_util::line_number_at;
use crate::scan_util::{skip_c_comment, skip_dart_string};

pub(super) use expr_parse::{
    ParsedMapLiteral, extract_key_expr_idents, parse_map_literal_at, split_top_level_commas,
};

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
        let next = skip_c_comment(bytes, i);
        if next > i {
            i = next;
            continue;
        }
        break;
    }
    i
}

pub(super) fn skip_comment_or_string(bytes: &[u8], i: usize) -> usize {
    let after_comment = skip_c_comment(bytes, i);
    if after_comment > i {
        return after_comment;
    }
    skip_dart_string(bytes, i, true)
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
