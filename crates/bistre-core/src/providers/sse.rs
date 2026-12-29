//! `SseFramer` and `StreamingTextBuffer` (Spec 02 streaming invariants).
//!
//! - UTF-8 carry-over across network chunks; BOM stripped at stream start only.
//! - WHATWG SSE event-block framing: `event:` and `id:` fields may appear before or after `data:`
//!   within the same event block without being dropped or leaked onto subsequent frames.
//! - Proxy-coalesced single-line JSON `data:` frames without intervening blank lines flush the
//!   completed JSON frame as soon as the next `data:` line arrives, while multi-line frames wait
//!   for the blank separator line.
//! - `\r\n`, `\n`, and lone `\r` line endings; a trailing `\r` is held back until the next chunk
//!   so a split `\r` + `\n` never produces a phantom blank line.
//! - Plain-JSON fallback: when the upstream ignores `stream: true` and returns one JSON body, the
//!   whole body is yielded once at EOF.
//! - Hard `64 MiB` cap on buffered, undispatched bytes.

use std::borrow::Cow;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

/// Maximum buffered, not-yet-dispatched bytes.
pub(crate) const MAX_SSE_BUFFER_BYTES: usize = 64 * 1024 * 1024;
const MAX_EVENT_ID_BYTES: usize = 4096;

/// Typed Server-Sent Events frame preserving optional `event:` and `id:` headers alongside `data:`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SseFrame {
    pub event: Option<String>,
    pub id: Option<String>,
    pub data: String,
}

/// Active event block being assembled between blank-line separators.
#[derive(Debug, Default)]
struct EventBlock {
    event: Option<String>,
    id: Option<String>,
    data_lines: Vec<String>,
    data_bytes: usize,
}

impl EventBlock {
    fn buffered_bytes(&self) -> usize {
        self.data_bytes
            .saturating_add(self.event.as_ref().map_or(0, String::len))
            .saturating_add(self.id.as_ref().map_or(0, String::len))
    }

    fn has_single_complete_json(&self) -> bool {
        self.data_lines.len() == 1
            && self
                .data_lines
                .first()
                .is_some_and(|line| is_complete_single_line_payload(line))
    }

    fn push_data(&mut self, value: &str) {
        self.data_bytes = self.data_bytes.saturating_add(value.len() + 1);
        self.data_lines.push(value.to_owned());
    }

    fn dispatch(&mut self, out: &mut Vec<SseFrame>) {
        let event = self.event.take();
        let id = self.id.take();
        if self.data_lines.is_empty() {
            return;
        }
        let data = if self.data_lines.len() == 1 {
            self.data_lines.pop().unwrap_or_default()
        } else {
            let joined = self.data_lines.join("\n");
            self.data_lines.clear();
            joined
        };
        self.data_bytes = 0;
        out.push(SseFrame { event, id, data });
    }
}

/// Incremental Server-Sent Events framer.
#[derive(Debug, Default)]
pub struct SseFramer {
    utf8_carry: Vec<u8>,
    pending: String,
    active: EventBlock,
    started: bool,
    saw_sse_field: bool,
    plain_body: String,
    /// Bytes at the start of `pending` already searched for a line ending, so each chunk is
    /// scanned once (linear in the line length, not quadratic).
    scanned: usize,
    /// Last valid SSE `id:` field value seen on this stream (for `Last-Event-ID` resumption).
    last_event_id: Option<String>,
}

fn is_complete_json(text: &str) -> bool {
    let t = text.trim();
    ((t.starts_with('{') && t.ends_with('}')) || (t.starts_with('[') && t.ends_with(']')))
        && serde_json::from_str::<serde::de::IgnoredAny>(t).is_ok()
}

/// Single-pass byte scanner checking whether a single-line SSE `data:` payload is `[DONE]` or
/// has balanced outer `{}` or `[]` delimiters (tracking string quotes and backslash escapes)
/// without running a full `serde_json` parse.
fn is_complete_single_line_payload(text: &str) -> bool {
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

enum SseField<'a> {
    Comment,
    Data(&'a str),
    Event(&'a str),
    Id(&'a str),
    Retry,
}

fn parse_sse_field(line: &str) -> Option<SseField<'_>> {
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

impl SseFramer {
    pub fn new() -> Self {
        Self::default()
    }

    /// Returns the most recent SSE `id:` field value seen on this stream, if any.
    #[must_use]
    pub fn last_event_id(&self) -> Option<&str> {
        self.last_event_id.as_deref()
    }

    fn buffered_bytes(&self) -> usize {
        self.pending
            .len()
            .saturating_add(self.plain_body.len())
            .saturating_add(self.utf8_carry.len())
            .saturating_add(self.active.buffered_bytes())
    }

    fn check_buffer_cap(&self) -> BistreResult<()> {
        if self.buffered_bytes() > MAX_SSE_BUFFER_BYTES {
            return Err(BistreError::with_detail(
                DiagnosticKey::ProviderStreamInterrupted,
                "sse_buffer_cap",
            ));
        }
        Ok(())
    }

    /// Feeds network bytes and returns every dispatchable typed SSE frame.
    pub fn push_frames(&mut self, bytes: &[u8]) -> BistreResult<Vec<SseFrame>> {
        if self.utf8_carry.is_empty()
            && let Ok(valid) = core::str::from_utf8(bytes)
        {
            if !self.started && !valid.is_empty() {
                self.started = true;
                self.pending
                    .push_str(valid.strip_prefix('\u{FEFF}').unwrap_or(valid));
            } else {
                self.pending.push_str(valid);
            }
        } else {
            self.utf8_carry.extend_from_slice(bytes);
            self.drain_valid_utf8();
        }
        self.check_buffer_cap()?;
        let mut out = Vec::new();
        self.process_lines(false, &mut out);
        self.check_buffer_cap()?;
        Ok(out)
    }

    /// Feeds network bytes and returns every dispatchable `data` payload.
    pub fn push_bytes(&mut self, bytes: &[u8]) -> BistreResult<Vec<String>> {
        Ok(self
            .push_frames(bytes)?
            .into_iter()
            .map(|f| f.data)
            .collect())
    }

    /// Flushes at EOF: a pending frame without its blank line, or the plain-JSON fallback body.
    pub fn finish_frames(&mut self) -> Vec<SseFrame> {
        if !self.utf8_carry.is_empty() {
            let lossy = String::from_utf8_lossy(&self.utf8_carry).into_owned();
            self.pending.push_str(&lossy);
            self.utf8_carry.clear();
        }
        let mut out = Vec::new();
        self.process_lines(true, &mut out);
        self.active.dispatch(&mut out);
        if !self.saw_sse_field && is_complete_json(&self.plain_body) {
            out.push(SseFrame {
                event: None,
                id: None,
                data: core::mem::take(&mut self.plain_body).trim().to_owned(),
            });
        }
        out
    }

    /// Flushes at EOF, returning only `data` payloads.
    pub fn finish(&mut self) -> Vec<String> {
        self.finish_frames().into_iter().map(|f| f.data).collect()
    }

    fn drain_valid_utf8(&mut self) {
        loop {
            match core::str::from_utf8(&self.utf8_carry) {
                Ok(valid) => {
                    self.pending.push_str(valid);
                    self.utf8_carry.clear();
                    break;
                }
                Err(err) => {
                    let valid_up_to = err.valid_up_to();
                    if let Some(raw_prefix) = self.utf8_carry.get(..valid_up_to)
                        && let Ok(prefix) = core::str::from_utf8(raw_prefix)
                    {
                        self.pending.push_str(prefix);
                    }
                    self.utf8_carry.drain(..valid_up_to);
                    if let Some(bad_len) = err.error_len() {
                        self.pending.push('\u{FFFD}');
                        let end = bad_len.min(self.utf8_carry.len());
                        self.utf8_carry.drain(..end);
                    } else {
                        break;
                    }
                }
            }
        }
        if !self.started && !self.pending.is_empty() {
            self.started = true;
            if let Some(rest) = self.pending.strip_prefix('\u{FEFF}') {
                self.pending = rest.to_owned();
            }
        }
    }

    fn process_lines(&mut self, at_eof: bool, out: &mut Vec<SseFrame>) {
        // Scan `pending` with a single read cursor so multi-line chunks never allocate a
        // temporary `String` per line or memmove the tail buffer via `drain` on every line.
        let mut cursor = 0_usize;
        let pending = core::mem::take(&mut self.pending);
        let bytes = pending.as_bytes();
        // `scanned` never splits a char: it only ever ends before an ASCII `\r` or at the end.
        let mut search_from = if at_eof {
            0
        } else {
            self.scanned.min(bytes.len())
        };
        while cursor < bytes.len() {
            let Some(rel_idx) = bytes
                .get(search_from..)
                .and_then(|s| s.iter().position(|&b| b == b'\n' || b == b'\r'))
            else {
                break;
            };
            let idx = search_from + rel_idx;
            let is_cr = bytes.get(idx) == Some(&b'\r');
            if is_cr && idx + 1 == bytes.len() && !at_eof {
                // Hold back a trailing `\r`: the matching `\n` may arrive in the next chunk.
                break;
            }
            let terminator_len = if is_cr && bytes.get(idx + 1) == Some(&b'\n') {
                2
            } else {
                1
            };
            if let Some(line) = pending.get(cursor..idx) {
                self.handle_line(line, out);
            }
            cursor = idx + terminator_len;
            search_from = cursor;
        }
        if at_eof
            && cursor < bytes.len()
            && let Some(tail) = pending.get(cursor..)
        {
            self.handle_line(tail, out);
            cursor = bytes.len();
        }
        // What is left has no line ending, except perhaps one held-back trailing `\r`.
        let left = bytes.len() - cursor.min(bytes.len());
        self.scanned = left - usize::from(bytes.last() == Some(&b'\r') && left > 0);
        self.pending = recycle_pending(pending, cursor);
    }

    fn handle_line(&mut self, line: &str, out: &mut Vec<SseFrame>) {
        if line.is_empty() {
            self.active.dispatch(out);
            return;
        }
        let Some(field) = parse_sse_field(line) else {
            if !self.saw_sse_field {
                self.plain_body.push_str(line);
                self.plain_body.push('\n');
            }
            return;
        };
        self.saw_sse_field = true;
        match field {
            SseField::Data(value) => {
                // Proxy-coalesced single-line JSON frames without blank separators cannot be
                // part of one JSON value, so flush the completed frame before starting the next.
                if self.active.has_single_complete_json() {
                    self.active.dispatch(out);
                }
                self.active.push_data(value);
            }
            SseField::Event(value) => {
                let trimmed = value.trim();
                self.active.event = (!trimmed.is_empty()).then(|| trimmed.to_owned());
            }
            SseField::Id(value) if !value.contains('\0') && value.len() <= MAX_EVENT_ID_BYTES => {
                self.last_event_id = Some(value.to_owned());
                let trimmed = value.trim();
                self.active.id = (!trimmed.is_empty()).then(|| trimmed.to_owned());
            }
            SseField::Id(_) | SseField::Comment | SseField::Retry => {}
        }
    }
}

fn recycle_pending(mut pending: String, cursor: usize) -> String {
    if cursor == 0 {
        return pending;
    }
    if cursor >= pending.len() {
        pending.clear();
        if pending.capacity() > 64 * 1024 {
            pending.shrink_to(64 * 1024);
        }
        return pending;
    }
    pending.drain(..cursor);
    if pending.len() <= 16 * 1024 && pending.capacity() > 64 * 1024 {
        pending.shrink_to(64 * 1024);
    }
    pending
}

/// Normalizes streamed text deltas to `\n` line endings across chunk boundaries.
///
/// A delta ending in `\r` is held back until the next delta shows whether it was `\r\n`, so the
/// emitted text grows monotonically and never contains a stray `\r`.
#[derive(Debug, Default)]
pub(crate) struct StreamingTextBuffer {
    held_cr: bool,
}

impl StreamingTextBuffer {
    #[cfg(test)]
    pub(crate) fn new() -> Self {
        Self::default()
    }

    /// Returns the normalized text that is safe to emit now.
    pub(crate) fn push<'a>(&mut self, delta: &'a str) -> Cow<'a, str> {
        if !self.held_cr && !delta.as_bytes().contains(&b'\r') {
            return Cow::Borrowed(delta);
        }
        let mut out = String::with_capacity(delta.len() + 1);
        let mut chars = delta.chars().peekable();
        if self.held_cr {
            self.held_cr = false;
            out.push('\n');
            if chars.peek() == Some(&'\n') {
                chars.next();
            }
        }
        while let Some(c) = chars.next() {
            if c == '\r' {
                match chars.peek() {
                    Some('\n') => {
                        chars.next();
                        out.push('\n');
                    }
                    Some(_) => out.push('\n'),
                    None => self.held_cr = true,
                }
            } else {
                out.push(c);
            }
        }
        Cow::Owned(out)
    }

    /// Flushes a held `\r` at end of stream.
    pub(crate) fn finish(&mut self) -> String {
        if self.held_cr {
            self.held_cr = false;
            "\n".to_owned()
        } else {
            String::new()
        }
    }
}

#[cfg(test)]
#[expect(
    clippy::disallowed_methods,
    reason = "tests map errors to empty values that the following assertions reject"
)]
#[path = "../tests/sse_tests.rs"]
mod tests;
