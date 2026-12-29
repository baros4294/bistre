//! Pure WHATWG SSE field parser and single-line JSON completeness scanner.

/// Parsed SSE field from a single non-empty line.
pub(super) enum SseField<'a> {
    Comment,
    Data(&'a str),
    Event(&'a str),
    Id(&'a str),
    Retry,
}

/// Parses one non-empty SSE line into a typed field, or `None` for non-SSE lines.
pub(super) fn parse_sse_field(line: &str) -> Option<SseField<'_>> {
    if line.starts_with(':') {
        return Some(SseField::Comment);
    }
    let (name, rest) = match line.split_once(':') {
        Some((name, raw)) => (name, raw.strip_prefix(' ').unwrap_or(raw)),
        None => (line, ""),
    };
    match name {
        "data" => Some(SseField::Data(rest)),
        "event" => Some(SseField::Event(rest)),
        "id" => Some(SseField::Id(rest)),
        "retry" => Some(SseField::Retry),
        _ => None,
    }
}

/// Returns `true` when `text` is a complete JSON object or array (used for plain-JSON EOF fallback).
pub(super) fn is_complete_json(text: &str) -> bool {
    let t = text.trim();
    ((t.starts_with('{') && t.ends_with('}')) || (t.starts_with('[') && t.ends_with(']')))
        && serde_json::from_str::<serde::de::IgnoredAny>(t).is_ok()
}

/// Single-pass byte scanner checking whether a single-line SSE `data:` payload is `[DONE]` or
/// has balanced outer `{}` or `[]` delimiters (tracking string quotes and backslash escapes)
/// without running a full `serde_json` parse.
pub(super) fn is_complete_single_line_payload(text: &str) -> bool {
    if text == "[DONE]" {
        return true;
    }
    let bytes = text.trim().as_bytes();
    let (Some(&first), Some(&last)) = (bytes.first(), bytes.last()) else {
        return false;
    };
    if bytes.len() < 2 || !((first == b'{' && last == b'}') || (first == b'[' && last == b']')) {
        return false;
    }
    let mut in_string = false;
    let mut escaped = false;
    let mut depth = 0_usize;
    for (idx, &b) in bytes.iter().enumerate() {
        if in_string {
            if escaped {
                escaped = false;
            } else if b == b'\\' {
                escaped = true;
            } else if b == b'"' {
                in_string = false;
            }
            continue;
        }
        match b {
            b'"' => in_string = true,
            b'{' | b'[' => depth = depth.saturating_add(1),
            b'}' | b']' => {
                let Some(next_depth) = depth.checked_sub(1) else {
                    return false;
                };
                depth = next_depth;
                if depth == 0 && idx + 1 < bytes.len() {
                    return false;
                }
            }
            _ => {}
        }
    }
    !in_string && depth == 0
}
