//! Single-pass O(N) byte scanner for secret, credential, home-path, and email redaction.
//!
//! Replaces 18 sequential `regex-lite` passes with one deterministic left-to-right byte pass.
//! When no sensitive span is present, [`redact_preserving_layout_cow`] borrows the input with
//! zero heap allocations; when redaction occurs, at most one output `String` is allocated.

use std::borrow::Cow;

use super::redact_matchers::{
    match_email, match_home_path, match_kv_secret, match_prefix_token, match_scheme_or_query,
    match_share_code_end,
};

pub(super) const REDACTED: &str = "[REDACTED]";
pub(super) const REDACTED_EMAIL: &str = "[REDACTED_EMAIL]";
pub(super) const SHARE_CODE_PREFIX: &str = "ai-provider:v1:";

pub(super) struct ScanMatch {
    /// Bytes in `start..keep_end` are copied verbatim before `replacement`.
    pub(super) keep_end: usize,
    /// Exclusive end byte offset of the matched span.
    pub(super) end: usize,
    pub(super) replacement: &'static str,
}

#[inline]
pub(super) fn is_word_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

#[inline]
pub(super) fn is_word_boundary_before(bytes: &[u8], i: usize) -> bool {
    i == 0 || bytes.get(i - 1).is_none_or(|&b| !is_word_byte(b))
}

#[inline]
pub(super) fn is_word_boundary_after(bytes: &[u8], end: usize) -> bool {
    bytes.get(end).is_none_or(|&b| !is_word_byte(b))
}

#[inline]
pub(super) fn is_ascii_ws(b: u8) -> bool {
    matches!(b, b' ' | b'\t' | b'\n' | b'\r' | 0x0B | 0x0C)
}

#[inline]
pub(super) fn is_token_dash(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_' || b == b'-'
}

#[inline]
pub(super) fn is_share_code_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'+' | b'/' | b'=' | b'_' | b'-')
}

#[inline]
pub(super) fn is_bearer_token_byte(b: u8) -> bool {
    is_share_code_byte(b) || b == b'.'
}

#[inline]
pub(super) fn is_basic_token_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'+' | b'/' | b'=')
}

#[inline]
pub(super) fn is_kv_value_byte(b: u8) -> bool {
    !is_ascii_ws(b) && !matches!(b, b'&' | b';' | b',' | b'"' | b'\'' | b'}')
}

#[inline]
pub(super) fn is_email_local_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'%' | b'+' | b'-')
}

#[inline]
pub(super) fn is_email_domain_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-')
}

#[inline]
pub(super) fn count_while(bytes: &[u8], start: usize, pred: impl Fn(u8) -> bool) -> usize {
    bytes
        .get(start..)
        .map_or(0, |tail| tail.iter().take_while(|&&b| pred(b)).count())
}

#[inline]
pub(super) fn starts_with_bytes(bytes: &[u8], start: usize, needle: &[u8]) -> bool {
    bytes
        .get(start..start.saturating_add(needle.len()))
        .is_some_and(|slice| slice == needle)
}

#[inline]
pub(super) fn starts_with_ignore_ascii_case(bytes: &[u8], start: usize, needle: &[u8]) -> bool {
    bytes
        .get(start..start.saturating_add(needle.len()))
        .is_some_and(|slice| slice.eq_ignore_ascii_case(needle))
}

fn try_match_at(bytes: &[u8], i: usize, b: u8, no_email_before: &mut usize) -> Option<ScanMatch> {
    if let Some(m) = match_prefix_token(bytes, i, b) {
        return Some(m);
    }
    if let Some(m) = match_scheme_or_query(bytes, i, b) {
        return Some(m);
    }
    if let Some(m) = match_kv_secret(bytes, i, b) {
        return Some(m);
    }
    if let Some(m) = match_home_path(bytes, i, b) {
        return Some(m);
    }
    match_email(bytes, i, b, no_email_before)
}

/// Applies all 18 redaction classes in one O(N) pass while preserving layout and whitespace.
/// Borrows `raw` with zero allocations when no sensitive span is detected.
#[must_use]
pub(crate) fn redact_preserving_layout_cow(raw: &str) -> Cow<'_, str> {
    let bytes = raw.as_bytes();
    let mut out: Option<String> = None;
    let mut copied = 0_usize;
    let mut i = 0_usize;
    let mut no_email_before = 0_usize;

    while let Some(&b) = bytes.get(i) {
        if b < 0x80
            && let Some(m) = try_match_at(bytes, i, b, &mut no_email_before)
        {
            let buf = out.get_or_insert_with(|| String::with_capacity(raw.len()));
            if let Some(prefix) = raw.get(copied..m.keep_end) {
                buf.push_str(prefix);
            }
            buf.push_str(m.replacement);
            copied = m.end;
            i = m.end;
            continue;
        }
        i += 1;
    }

    match out {
        Some(mut buf) => {
            if let Some(tail) = raw.get(copied..) {
                buf.push_str(tail);
            }
            Cow::Owned(buf)
        }
        None => Cow::Borrowed(raw),
    }
}

/// Applies all 18 redaction classes in one O(N) pass while preserving layout and whitespace.
#[cfg(any(test, feature = "replay-harness"))]
#[must_use]
pub(crate) fn redact_preserving_layout(raw: &str) -> String {
    redact_preserving_layout_cow(raw).into_owned()
}

/// Applies all 18 redaction classes and collapses control characters and whitespace runs to single spaces.
#[must_use]
pub(crate) fn redact_and_normalize(raw: &str) -> String {
    let scrubbed = redact_preserving_layout_cow(raw);
    let mut out = String::with_capacity(scrubbed.len());
    let mut pending_space = false;
    for ch in scrubbed.chars() {
        if ch.is_control() || ch.is_whitespace() {
            pending_space = !out.is_empty();
        } else {
            if pending_space {
                out.push(' ');
                pending_space = false;
            }
            out.push(ch);
        }
    }
    out
}

/// Scrubs `ai-provider:v1:<token>` share codes in one O(N) pass with zero `regex-lite` usage.
#[must_use]
pub(crate) fn scrub_share_codes(raw: &str) -> String {
    let bytes = raw.as_bytes();
    let mut out: Option<String> = None;
    let mut copied = 0_usize;
    let mut search_from = 0_usize;

    while let Some(rel) = raw
        .get(search_from..)
        .and_then(|s| s.find(SHARE_CODE_PREFIX))
    {
        let start = search_from + rel;
        if let Some(end) = match_share_code_end(bytes, start) {
            let buf = out.get_or_insert_with(|| String::with_capacity(raw.len()));
            if let Some(seg) = raw.get(copied..start) {
                buf.push_str(seg);
            }
            buf.push_str(REDACTED);
            copied = end;
            search_from = end;
        } else {
            search_from = start + SHARE_CODE_PREFIX.len();
        }
    }

    match out {
        Some(mut buf) => {
            if let Some(tail) = raw.get(copied..) {
                buf.push_str(tail);
            }
            buf
        }
        None => raw.to_owned(),
    }
}

#[cfg(test)]
#[path = "redact_scan_tests.rs"]
mod tests;
