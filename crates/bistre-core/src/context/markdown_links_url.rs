//! Label unescaping and balanced-parenthesis `http(s)` URL parsing for `markdown_links`.

use std::borrow::Cow;

use super::markdown_links::{MAX_LABEL_CHARS, MAX_URL_BYTES, is_label_escapable};

pub(super) fn build_label(
    region: &str,
    start: usize,
    end: usize,
    has_escape: bool,
) -> Option<Cow<'_, str>> {
    let raw = region.get(start..end).filter(|s| !s.is_empty())?;
    let label = if has_escape {
        Cow::Owned(unescape_label(raw))
    } else {
        Cow::Borrowed(raw)
    };
    if label.trim().is_empty()
        || (label.len() > MAX_LABEL_CHARS && label.chars().count() > MAX_LABEL_CHARS)
    {
        return None;
    }
    Some(label)
}

fn unescape_label(raw: &str) -> String {
    let bytes = raw.as_bytes();
    let mut out = String::with_capacity(raw.len());
    let mut i = 0_usize;
    while i < bytes.len() {
        if bytes.get(i) == Some(&b'\\')
            && let Some(&next) = bytes.get(i + 1)
            && is_label_escapable(next)
        {
            out.push(char::from(next));
            i += 2;
            continue;
        }
        let Some(ch) = raw.get(i..).and_then(|s| s.chars().next()) else {
            break;
        };
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

pub(super) fn parse_url(
    region: &str,
    url_start: usize,
    next_rparen: usize,
) -> Option<(Cow<'_, str>, usize)> {
    let bytes = region.as_bytes();
    let tail = bytes.get(url_start..)?;
    let prefix_len = if tail.starts_with(b"https://") {
        8_usize
    } else if tail.starts_with(b"http://") {
        7_usize
    } else {
        return None;
    };
    if next_rparen > url_start.saturating_add(MAX_URL_BYTES * 2) {
        return None;
    }

    // Zero-allocation fast path when no `(` or `\` precedes the first `)`.
    if next_rparen <= url_start.saturating_add(MAX_URL_BYTES)
        && let Some(candidate) = bytes.get(url_start..next_rparen)
        && !candidate.contains(&b'(')
        && !candidate.contains(&b'\\')
    {
        if candidate.iter().any(|&b| is_forbidden_url_byte(b))
            || !has_valid_host(candidate, prefix_len)
        {
            return None;
        }
        return Some((
            Cow::Borrowed(region.get(url_start..next_rparen)?),
            next_rparen,
        ));
    }

    parse_url_balanced(region, url_start, prefix_len)
}

fn push_url_byte(url: &mut String, byte: u8) -> Option<()> {
    if url.len() >= MAX_URL_BYTES {
        return None;
    }
    url.push(char::from(byte));
    Some(())
}

fn parse_url_balanced(
    region: &str,
    url_start: usize,
    prefix_len: usize,
) -> Option<(Cow<'_, str>, usize)> {
    let bytes = region.as_bytes();
    let scan_limit = url_start.saturating_add(MAX_URL_BYTES * 2).min(bytes.len());
    let mut url = String::with_capacity(64);
    let mut depth = 0_usize;
    let mut p = url_start;

    while p < scan_limit {
        let b = *bytes.get(p)?;
        if is_forbidden_url_byte(b) {
            return None;
        }
        match b {
            b'\\' => {
                if let Some(&next) = bytes.get(p + 1)
                    && matches!(next, b'\\' | b'(' | b')')
                {
                    push_url_byte(&mut url, next)?;
                    p += 2;
                } else {
                    push_url_byte(&mut url, b'\\')?;
                    p += 1;
                }
            }
            b'(' => {
                depth = depth.saturating_add(1);
                push_url_byte(&mut url, b'(')?;
                p += 1;
            }
            b')' if depth == 0 => {
                return has_valid_host(url.as_bytes(), prefix_len).then_some((Cow::Owned(url), p));
            }
            b')' => {
                depth -= 1;
                push_url_byte(&mut url, b')')?;
                p += 1;
            }
            _ => {
                let ch = region.get(p..)?.chars().next()?;
                if url.len().saturating_add(ch.len_utf8()) > MAX_URL_BYTES {
                    return None;
                }
                url.push(ch);
                p += ch.len_utf8();
            }
        }
    }
    None
}

const fn is_forbidden_url_byte(b: u8) -> bool {
    b <= 0x20 || b == 0x7F
}

fn has_valid_host(url_bytes: &[u8], prefix_len: usize) -> bool {
    let Some(after_scheme) = url_bytes.get(prefix_len..) else {
        return false;
    };
    let host_end = after_scheme
        .iter()
        .position(|&b| matches!(b, b'/' | b'?' | b'#'))
        .unwrap_or(after_scheme.len());
    after_scheme
        .get(..host_end)
        .is_some_and(|host| !host.is_empty() && !host.starts_with(b":"))
}
