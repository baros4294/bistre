//! `SseFramer` and `StreamingTextBuffer` (Spec 02 streaming invariants).
//!
//! - UTF-8 carry-over across network chunks; BOM stripped at stream start only.
//! - A single-line `data:` frame holding complete JSON is dispatched immediately (proxies that
//!   buffer the blank separator line no longer stall the stream); multi-line frames still wait
//!   for the blank line per the SSE spec.
//! - `\r\n`, `\n`, and lone `\r` line endings; a trailing `\r` is held back until the next chunk
//!   so a split `\r` + `\n` never produces a phantom blank line.
//! - Plain-JSON fallback: when the upstream ignores `stream: true` and returns one JSON body, the
//!   whole body is yielded once at EOF.
//! - Hard `64 MiB` cap on buffered, undispatched bytes.

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

/// Maximum buffered, not-yet-dispatched bytes.
pub(crate) const MAX_SSE_BUFFER_BYTES: usize = 64 * 1024 * 1024;
/// Default first-delta stream timeout alias used by provider HTTP client read budgets.
pub(crate) use crate::providers::idle_timeout::IDLE_AWAITING_DEFAULT as INITIAL_LINE_TIMEOUT;

/// Typed Server-Sent Events frame preserving optional `event:` and `id:` headers alongside `data:`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SseFrame {
    pub event: Option<String>,
    pub id: Option<String>,
    pub data: String,
}

/// Incremental Server-Sent Events framer.
#[derive(Debug, Default)]
pub struct SseFramer {
    utf8_carry: Vec<u8>,
    pending: String,
    pending_event: Option<String>,
    pending_id: Option<String>,
    data_lines: Vec<String>,
    data_lines_bytes: usize,
    started: bool,
    saw_sse_field: bool,
    plain_body: String,
    /// Bytes at the start of `pending` already searched for a line ending, so each chunk is
    /// scanned once (linear in the line length, not quadratic).
    scanned: usize,
}

fn is_complete_json(text: &str) -> bool {
    let t = text.trim();
    ((t.starts_with('{') && t.ends_with('}')) || (t.starts_with('[') && t.ends_with(']')))
        && serde_json::from_str::<serde::de::IgnoredAny>(t).is_ok()
}

/// Single-pass byte scanner checking whether a single-line SSE `data:` payload has balanced
/// outer `{}` or `[]` delimiters (tracking string quotes and backslash escapes) without running
/// a full `serde_json` parse.
fn is_balanced_json_frame(text: &str) -> bool {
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

impl SseFramer {
    pub fn new() -> Self {
        Self::default()
    }

    fn buffered_bytes(&self) -> usize {
        self.pending
            .len()
            .saturating_add(self.plain_body.len())
            .saturating_add(self.utf8_carry.len())
            .saturating_add(self.data_lines_bytes)
            .saturating_add(self.pending_event.as_ref().map_or(0, String::len))
            .saturating_add(self.pending_id.as_ref().map_or(0, String::len))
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

    fn flush_data_lines(&mut self, out: &mut Vec<SseFrame>) {
        if self.data_lines.is_empty() {
            self.pending_event = None;
            self.pending_id = None;
        } else {
            out.push(SseFrame {
                event: self.pending_event.take(),
                id: self.pending_id.take(),
                data: self.data_lines.join("\n"),
            });
            self.data_lines.clear();
            self.data_lines_bytes = 0;
        }
    }

    /// Feeds network bytes and returns every dispatchable typed SSE frame.
    pub fn push_frames(&mut self, bytes: &[u8]) -> BistreResult<Vec<SseFrame>> {
        self.utf8_carry.extend_from_slice(bytes);
        self.drain_valid_utf8();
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
        self.flush_data_lines(&mut out);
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
            let Some(rel_idx) = pending
                .get(search_from..)
                .and_then(|s| s.find(['\n', '\r']))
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
        if cursor == 0 {
            self.pending = pending;
        } else if cursor >= bytes.len() {
            let mut reused = pending;
            reused.clear();
            if reused.capacity() > 64 * 1024 {
                reused.shrink_to(64 * 1024);
            }
            self.pending = reused;
        } else {
            let mut reused = pending;
            reused.drain(..cursor);
            if reused.len() <= 16 * 1024 && reused.capacity() > 64 * 1024 {
                reused.shrink_to(64 * 1024);
            }
            self.pending = reused;
        }
    }

    fn handle_line(&mut self, line: &str, out: &mut Vec<SseFrame>) {
        if line.is_empty() {
            self.flush_data_lines(out);
            return;
        }
        if let Some(value) = line.strip_prefix("data:") {
            self.saw_sse_field = true;
            let value = value.strip_prefix(' ').unwrap_or(value);
            if self.data_lines.is_empty() && (value == "[DONE]" || is_balanced_json_frame(value)) {
                out.push(SseFrame {
                    event: self.pending_event.take(),
                    id: self.pending_id.take(),
                    data: value.to_owned(),
                });
            } else {
                self.data_lines_bytes = self.data_lines_bytes.saturating_add(value.len() + 1);
                self.data_lines.push(value.to_owned());
            }
            return;
        }
        if let Some(value) = line.strip_prefix("event:") {
            self.saw_sse_field = true;
            let trimmed = value.strip_prefix(' ').unwrap_or(value).trim();
            self.pending_event = (!trimmed.is_empty()).then(|| trimmed.to_owned());
            return;
        }
        if let Some(value) = line.strip_prefix("id:") {
            self.saw_sse_field = true;
            let trimmed = value.strip_prefix(' ').unwrap_or(value).trim();
            if !trimmed.is_empty() && !trimmed.contains('\0') {
                self.pending_id = Some(trimmed.to_owned());
            }
            return;
        }
        if line.starts_with(':') || line.starts_with("retry:") {
            self.saw_sse_field = true;
            return;
        }
        if !self.saw_sse_field {
            self.plain_body.push_str(line);
            self.plain_body.push('\n');
        }
    }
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
    pub(crate) fn push(&mut self, delta: &str) -> String {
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
        out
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
mod tests {
    use super::*;

    fn frames(chunks: &[&[u8]]) -> Vec<String> {
        let mut framer = SseFramer::new();
        let mut out = Vec::new();
        for c in chunks {
            out.extend(framer.push_bytes(c).unwrap_or_default());
        }
        out.extend(framer.finish());
        out
    }

    /// A long line arriving in many chunks is scanned once, not once per chunk (a quadratic
    /// rescan made a 64 MiB line take minutes). 16 MiB in 16 KiB chunks must take well under
    /// two seconds even in a debug build.
    #[test]
    fn a_long_line_in_many_chunks_is_scanned_in_linear_time() -> BistreResult<()> {
        let mut framer = SseFramer::new();
        framer.push_bytes(b"data: ")?;
        let chunk = vec![b'a'; 16 * 1024];
        for _ in 0..1024 {
            framer.push_bytes(&chunk)?;
            // The next search starts after every byte already searched, so each byte is
            // scanned once and the whole line costs time linear in its length.
            assert_eq!(framer.scanned, framer.pending.len());
        }
        let got = framer.push_bytes(b"\n\n")?;
        assert_eq!(got.len(), 1);
        assert_eq!(got.first().map(String::len), Some(16 * 1024 * 1024));
        Ok(())
    }

    #[test]
    fn single_line_json_dispatches_without_blank_separator() {
        let mut framer = SseFramer::new();
        let got = framer.push_bytes(b"data: {\"a\":1}\n").unwrap_or_default();
        assert_eq!(got, vec!["{\"a\":1}".to_owned()]);
        let arr = framer
            .push_bytes(b"data: [1,{\"b\":2}]\n")
            .unwrap_or_default();
        assert_eq!(arr, vec!["[1,{\"b\":2}]".to_owned()]);
    }

    #[test]
    fn unbalanced_multiline_json_with_outer_braces_buffers_until_blank_line() {
        let mut framer = SseFramer::new();
        // Line 1 starts with `{` and ends with `}`, but nesting depth is still 1.
        let first = framer
            .push_bytes(b"data: {\"nested\":{\"k\":1}\n")
            .unwrap_or_default();
        assert_eq!(first, Vec::<String>::new());
        let second = framer
            .push_bytes(b"data: ,\"tail\":2}\n\n")
            .unwrap_or_default();
        assert_eq!(
            second,
            vec!["{\"nested\":{\"k\":1}\n,\"tail\":2}".to_owned()]
        );
    }

    #[test]
    fn escaped_quotes_and_braces_in_strings_dispatch_immediately() {
        let mut framer = SseFramer::new();
        let payload = r#"{"t":"quote \" and brace } and slash \\","ok":true}"#;
        let line = format!("data: {payload}\n");
        let got = framer.push_bytes(line.as_bytes()).unwrap_or_default();
        assert_eq!(got, vec![payload.to_owned()]);
        // Unterminated string ending with `}` must not dispatch early.
        let partial = framer
            .push_bytes(b"data: {\"t\":\"unterminated}\n")
            .unwrap_or_default();
        assert_eq!(partial, Vec::<String>::new());
        let rest = framer
            .push_bytes(b"data: still_str\"}\n\n")
            .unwrap_or_default();
        assert_eq!(
            rest,
            vec!["{\"t\":\"unterminated}\nstill_str\"}".to_owned()]
        );
    }

    #[test]
    fn multi_line_frames_wait_for_blank_line_and_bom_is_stripped_once() {
        let got = frames(&[
            b"\xEF\xBB\xBFdata: {\"a\":\n",
            b"data: 1}\n\n",
            b"data: [DONE]\n\n",
        ]);
        assert_eq!(got, vec!["{\"a\":\n1}".to_owned(), "[DONE]".to_owned()]);
    }

    #[test]
    fn split_crlf_and_split_utf8_never_corrupt_frames() {
        let got = frames(&[
            b"data: {\"t\":\"\xE1",
            b"\xBA\xA1\"}\r",
            b"\n\r\n",
            b": ping\r\n",
        ]);
        assert_eq!(got, vec!["{\"t\":\"\u{1EA1}\"}".to_owned()]);
    }

    #[test]
    fn plain_json_body_fallback_when_stream_is_ignored() {
        let got = frames(&[b"{\"choices\":[{\"message\":", b"{\"content\":\"hi\"}}]}\n"]);
        assert_eq!(got.len(), 1);
        assert!(got.first().is_some_and(|s| s.contains("\"hi\"")));
    }

    #[test]
    fn buffer_cap_is_enforced() {
        let mut framer = SseFramer::new();
        let big = vec![b'x'; MAX_SSE_BUFFER_BYTES + 1];
        assert!(framer.push_bytes(&big).is_err());
    }

    #[test]
    fn typed_sse_frames_preserve_event_id_and_ignore_non_json_eof() -> BistreResult<()> {
        let mut framer = SseFramer::new();
        let emitted = framer.push_frames(
            b"event: error\nid: evt-1\ndata: {\"ok\":false}\n\n\
              event: error\nevent:   \nid:   \ndata: {\"ok\":true}\n\n\
              id: bad\0id\ndata: {\"n\":3}\n\n",
        )?;
        assert_eq!(emitted.len(), 3);
        assert_eq!(
            emitted.first().and_then(|f| f.event.as_deref()),
            Some("error")
        );
        assert_eq!(emitted.first().and_then(|f| f.id.as_deref()), Some("evt-1"));
        assert_eq!(emitted.get(1).and_then(|f| f.event.as_deref()), None);
        assert_eq!(emitted.get(1).and_then(|f| f.id.as_deref()), None);
        assert_eq!(emitted.get(2).and_then(|f| f.id.as_deref()), None);

        let mut plain = SseFramer::new();
        assert_eq!(plain.push_frames(b"not json\n")?, Vec::<SseFrame>::new());
        assert_eq!(plain.finish_frames(), Vec::<SseFrame>::new());

        let mut comment = SseFramer::new();
        assert_eq!(
            comment.push_frames(b": keepalive\n")?,
            Vec::<SseFrame>::new()
        );
        assert!(comment.saw_sse_field);
        assert_eq!(comment.plain_body, "");

        let mut retry = SseFramer::new();
        assert_eq!(retry.push_frames(b"retry: 1000\n")?, Vec::<SseFrame>::new());
        assert!(retry.saw_sse_field);
        assert_eq!(retry.plain_body, "");
        Ok(())
    }

    #[test]
    fn streaming_text_buffer_holds_back_split_crlf() {
        let mut buf = StreamingTextBuffer::new();
        let mut text = String::new();
        for d in ["line one\r", "\nline two\r", "line three\r"] {
            text.push_str(&buf.push(d));
        }
        text.push_str(&buf.finish());
        assert_eq!(text, "line one\nline two\nline three\n");
    }

    proptest::proptest! {
        /// However the network splits the bytes, the framer yields the same events.
        #[test]
        fn chunk_boundaries_never_change_the_events(
            events in proptest::collection::vec("[a-z0-9 ]{0,24}", 1..8),
            cuts in proptest::collection::vec(0_usize..400, 0..12),
        ) {
            let stream = events
                .iter()
                .map(|e| format!("data: {{\"t\":\"{e}\"}}\n\n"))
                .collect::<Vec<_>>()
                .concat();
            let bytes = stream.as_bytes();
            let whole = frames(&[bytes]);
            let mut points: Vec<usize> = cuts.into_iter().map(|c| c % (bytes.len() + 1)).collect();
            points.sort_unstable();
            points.dedup();
            let mut pieces: Vec<&[u8]> = Vec::new();
            let mut start = 0;
            for p in points {
                if let Some(slice) = bytes.get(start..p) {
                    pieces.push(slice);
                }
                start = p;
            }
            if let Some(tail) = bytes.get(start..) {
                pieces.push(tail);
            }
            proptest::prop_assert_eq!(frames(&pieces), whole.clone());
            proptest::prop_assert_eq!(whole.len(), events.len());
        }
    }
}
