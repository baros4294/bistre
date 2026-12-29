//! Inline Markdown and LaTeX stripping helpers for search snippets.

use super::SnippetWriter;
use crate::snippet_latex::{match_backslash_math, match_dollar_math, normalize_latex_into};

enum InlineMatch<'a> {
    Markdown(&'a str, usize, bool),
    Latex(&'a str, usize),
}

pub(super) fn strip_inline_markdown(s: &str, depth: u8, w: &mut SnippetWriter) {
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
