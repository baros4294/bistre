//! Pure WHATWG SSE field parser, event-block accumulator, and single-line JSON completeness scanner.

const MAX_RETAINED_PENDING_BYTES: usize = 16 * 1024;
const PENDING_SHRINK_THRESHOLD_BYTES: usize = 4 * 1024;
const MAX_RETAINED_EVENT_DATA_BYTES: usize = 16 * 1024;

/// Active event block being assembled between blank-line separators.
#[derive(Debug, Default)]
pub(super) struct EventBlock {
    pub(super) event: Option<String>,
    pub(super) id: Option<String>,
    pub(super) data: String,
    data_line_count: usize,
    data_bytes: usize,
}

impl EventBlock {
    pub(super) fn buffered_bytes(&self) -> usize {
        self.data_bytes
            .saturating_add(self.event.as_ref().map_or(0, String::len))
            .saturating_add(self.id.as_ref().map_or(0, String::len))
    }

    pub(super) fn has_single_complete_json(&self) -> bool {
        self.data_line_count == 1 && is_complete_single_line_payload(&self.data)
    }

    pub(super) fn push_data(&mut self, value: &str) {
        if self.data_line_count > 0 {
            self.data.push('\n');
        }
        self.data.push_str(value);
        self.data_line_count = self.data_line_count.saturating_add(1);
        self.data_bytes = self.data_bytes.saturating_add(value.len() + 1);
    }

    pub(super) fn dispatch_with<F: FnMut(Option<&str>, Option<&str>, &str)>(
        &mut self,
        on_frame: &mut F,
    ) {
        let event = self.event.take();
        let id = self.id.take();
        if self.data_line_count == 0 {
            return;
        }
        on_frame(event.as_deref(), id.as_deref(), &self.data);
        self.data.clear();
        if self.data.capacity() > MAX_RETAINED_EVENT_DATA_BYTES {
            self.data.shrink_to(MAX_RETAINED_EVENT_DATA_BYTES);
        }
        self.data_line_count = 0;
        self.data_bytes = 0;
    }

    pub(super) fn release_buffers(&mut self) {
        *self = Self::default();
    }
}

pub(super) fn recycle_pending(mut pending: String, cursor: usize) -> String {
    if cursor == 0 {
        return pending;
    }
    if cursor >= pending.len() {
        pending.clear();
        if pending.capacity() > MAX_RETAINED_PENDING_BYTES {
            pending.shrink_to(MAX_RETAINED_PENDING_BYTES);
        }
        return pending;
    }
    pending.drain(..cursor);
    if pending.len() <= PENDING_SHRINK_THRESHOLD_BYTES
        && pending.capacity() > MAX_RETAINED_PENDING_BYTES
    {
        pending.shrink_to(MAX_RETAINED_PENDING_BYTES);
    }
    pending
}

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
