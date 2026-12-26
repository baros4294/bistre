//! Diagnostic key, detail, and reason parsing for shell state errors.

use super::types::ShellDiagnostic;

const DEFAULT_DIAGNOSTIC_KEY: &str = "diag.internal.error";

/// Extracts `(diagnostic_key, detail, reason)` from a raw error or diagnostic string.
#[must_use]
pub fn extract_diagnostic_fields(raw: &str) -> (String, Option<String>, Option<String>) {
    let Some((start, end)) = find_diag_key_span(raw) else {
        return (DEFAULT_DIAGNOSTIC_KEY.to_owned(), None, None);
    };
    let Some(key_slice) = raw.get(start..end) else {
        return (DEFAULT_DIAGNOSTIC_KEY.to_owned(), None, None);
    };
    let diagnostic_key = key_slice.to_owned();
    let detail = extract_diag_detail(raw, start, end);
    let reason = detail.as_deref().and_then(extract_diag_reason);
    (diagnostic_key, detail, reason)
}

pub(super) fn build_diagnostic(
    raw_error: &str,
    explicit_detail: Option<String>,
    explicit_reason: Option<String>,
) -> ShellDiagnostic {
    let (diagnostic_key, parsed_detail, parsed_reason) = extract_diagnostic_fields(raw_error);
    let detail = explicit_detail.or(parsed_detail);
    let reason = explicit_reason
        .or(parsed_reason)
        .or_else(|| detail.as_deref().and_then(extract_diag_reason));
    ShellDiagnostic {
        diagnostic_key,
        detail,
        reason,
    }
}

fn is_diag_char(b: u8) -> bool {
    b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_' || b == b'.'
}

fn is_word_char(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

fn find_diag_key_span(raw: &str) -> Option<(usize, usize)> {
    let bytes = raw.as_bytes();
    let mut idx = 0;
    while let Some(rel) = raw.get(idx..).and_then(|s| s.find("diag.")) {
        let start = idx + rel;
        let boundary_ok = start == 0 || bytes.get(start - 1).is_none_or(|&b| !is_word_char(b));
        let mut end = start + 5;
        while bytes.get(end).is_some_and(|&b| is_diag_char(b)) {
            end += 1;
        }
        if boundary_ok && end > start + 5 {
            return Some((start, end));
        }
        idx = start + 5;
    }
    None
}

fn extract_diag_detail(raw: &str, key_start: usize, key_end: usize) -> Option<String> {
    let rest = raw.get(key_end..)?;
    let (after_delim, open_paren_delim) = if let Some(s) = rest.strip_prefix(':') {
        (s, false)
    } else if let Some(s) = rest.strip_prefix(" (") {
        (s, true)
    } else {
        let s = rest.strip_prefix("\t(")?;
        (s, true)
    };
    let line = after_delim.split(['\r', '\n']).next().unwrap_or_default();
    let wrapped =
        open_paren_delim || (key_start > 0 && raw.as_bytes().get(key_start - 1) == Some(&b'('));
    let mut trimmed = line.trim();
    if wrapped && let Some(stripped) = trimmed.strip_suffix(')') {
        trimmed = stripped.trim();
    }
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_owned())
    }
}

fn extract_diag_reason(detail: &str) -> Option<String> {
    for part in detail.split(';') {
        if let Some(val) = part.strip_prefix("reason=") {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_owned());
            }
        }
    }
    None
}
