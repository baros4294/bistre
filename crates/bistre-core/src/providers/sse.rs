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
//! - Hard `64 MiB` cap on buffered, undispatched bytes (plus configurable line/event bounds).

mod parse;
mod text_norm;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

use parse::{EventBlock, SseField, is_complete_json, parse_sse_field, recycle_pending};

pub(crate) use text_norm::StreamingTextBuffer;

/// Maximum buffered, not-yet-dispatched bytes.
pub(crate) const MAX_SSE_BUFFER_BYTES: usize = 64 * 1024 * 1024;
const MAX_EVENT_ID_BYTES: usize = 4096;
const MAX_EVENT_NAME_BYTES: usize = 4096;
const MAX_RETAINED_UTF8_CARRY_BYTES: usize = 4 * 1024;

/// Configurable byte size bounds enforced by [`SseFramer`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct SseLimits {
    pub(crate) buffer: usize,
    pub(crate) line: usize,
    pub(crate) event: usize,
}

impl Default for SseLimits {
    fn default() -> Self {
        Self {
            buffer: MAX_SSE_BUFFER_BYTES,
            line: MAX_SSE_BUFFER_BYTES,
            event: MAX_SSE_BUFFER_BYTES,
        }
    }
}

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
    active: EventBlock,
    started: bool,
    saw_sse_field: bool,
    plain_body: String,
    /// Bytes at the start of `pending` already searched for a line ending, so each chunk is
    /// scanned once (linear in the line length, not quadratic).
    scanned: usize,
    /// Last valid SSE `id:` field value seen on this stream (for `Last-Event-ID` resumption).
    last_event_id: Option<String>,
    limits: SseLimits,
}

impl SseFramer {
    pub fn new() -> Self {
        Self::default()
    }

    #[cfg(test)]
    pub(crate) fn with_limits(limits: SseLimits) -> Self {
        Self {
            limits,
            ..Self::default()
        }
    }

    #[cfg(test)]
    pub(crate) fn retained_scratch_capacity(&self) -> usize {
        self.pending
            .capacity()
            .saturating_add(self.utf8_carry.capacity())
            .saturating_add(self.plain_body.capacity())
            .saturating_add(self.active.data.capacity())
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
        if self.buffered_bytes() > self.limits.buffer {
            return Err(BistreError::with_detail(
                DiagnosticKey::ProviderStreamInterrupted,
                "sse_buffer_cap",
            ));
        }
        Ok(())
    }

    /// Feeds network bytes and invokes `on_frame(event, id, data)` for every dispatchable frame
    /// without allocating a `Vec<SseFrame>` or owned per-frame `String`s.
    pub(crate) fn push_frames_with<F: FnMut(Option<&str>, Option<&str>, &str)>(
        &mut self,
        bytes: &[u8],
        mut on_frame: F,
    ) -> BistreResult<()> {
        if bytes.len() > self.limits.buffer {
            return Err(BistreError::with_detail(
                DiagnosticKey::ProviderStreamInterrupted,
                "sse_buffer_cap",
            ));
        }
        if self.utf8_carry.is_empty()
            && self.pending.is_empty()
            && let Ok(valid) = core::str::from_utf8(bytes)
        {
            let slice = if !self.started && !valid.is_empty() {
                self.started = true;
                valid.strip_prefix('\u{FEFF}').unwrap_or(valid)
            } else {
                valid
            };
            if self.buffered_bytes().saturating_add(slice.len()) > self.limits.buffer {
                return Err(BistreError::with_detail(
                    DiagnosticKey::ProviderStreamInterrupted,
                    "sse_buffer_cap",
                ));
            }
            self.process_borrowed_slice(slice, &mut on_frame)?;
            self.check_buffer_cap()?;
            return Ok(());
        }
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
        self.process_pending(false, &mut on_frame)?;
        self.check_buffer_cap()?;
        Ok(())
    }

    /// Feeds network bytes and returns every dispatchable typed SSE frame.
    pub fn push_frames(&mut self, bytes: &[u8]) -> BistreResult<Vec<SseFrame>> {
        let mut out = Vec::new();
        self.push_frames_with(bytes, |event, id, data| {
            out.push(SseFrame {
                event: event.map(str::to_owned),
                id: id.map(str::to_owned),
                data: data.to_owned(),
            });
        })?;
        Ok(out)
    }

    /// Feeds network bytes and returns every dispatchable `data` payload.
    pub fn push_bytes(&mut self, bytes: &[u8]) -> BistreResult<Vec<String>> {
        let mut out = Vec::new();
        self.push_frames_with(bytes, |_event, _id, data| {
            out.push(data.to_owned());
        })?;
        Ok(out)
    }

    /// Flushes at EOF into `on_frame`, then releases all internal scratch buffers.
    pub(crate) fn finish_frames_with<F: FnMut(Option<&str>, Option<&str>, &str)>(
        &mut self,
        mut on_frame: F,
    ) {
        if !self.utf8_carry.is_empty() {
            let lossy = String::from_utf8_lossy(&self.utf8_carry);
            self.pending.push_str(&lossy);
            self.utf8_carry.clear();
        }
        self.strip_initial_bom_if_needed();
        if let Err(err) = self.process_pending(true, &mut on_frame) {
            tracing::warn!(key = err.key.as_key(), "sse EOF flush hit frame limit");
        }
        self.active.dispatch_with(&mut on_frame);
        if !self.saw_sse_field && is_complete_json(&self.plain_body) {
            on_frame(None, None, self.plain_body.trim());
        }
        self.pending = String::new();
        self.utf8_carry = Vec::new();
        self.plain_body = String::new();
        self.active.release_buffers();
        self.scanned = 0;
    }

    /// Flushes at EOF: a pending frame without its blank line, or the plain-JSON fallback body.
    pub fn finish_frames(&mut self) -> Vec<SseFrame> {
        let mut out = Vec::new();
        self.finish_frames_with(|event, id, data| {
            out.push(SseFrame {
                event: event.map(str::to_owned),
                id: id.map(str::to_owned),
                data: data.to_owned(),
            });
        });
        out
    }

    /// Flushes at EOF, returning only `data` payloads.
    pub fn finish(&mut self) -> Vec<String> {
        let mut out = Vec::new();
        self.finish_frames_with(|_event, _id, data| {
            out.push(data.to_owned());
        });
        out
    }

    fn strip_initial_bom_if_needed(&mut self) {
        if !self.started && !self.pending.is_empty() {
            self.started = true;
            if let Some(rest) = self.pending.strip_prefix('\u{FEFF}') {
                self.pending = rest.to_owned();
            }
        }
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
        if self.utf8_carry.is_empty() && self.utf8_carry.capacity() > MAX_RETAINED_UTF8_CARRY_BYTES
        {
            self.utf8_carry = Vec::new();
        }
        self.strip_initial_bom_if_needed();
    }

    fn scan_lines<F: FnMut(Option<&str>, Option<&str>, &str)>(
        &mut self,
        text: &str,
        initial_search_from: usize,
        at_eof: bool,
        on_frame: &mut F,
    ) -> Result<usize, (usize, BistreError)> {
        let bytes = text.as_bytes();
        let mut cursor = 0_usize;
        let mut search_from = initial_search_from.min(bytes.len());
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
            if let Some(line) = text.get(cursor..idx)
                && let Err(err) = self.handle_line(line, on_frame)
            {
                return Err((idx + terminator_len, err));
            }
            cursor = idx + terminator_len;
            search_from = cursor;
        }
        if at_eof
            && cursor < bytes.len()
            && let Some(tail) = text.get(cursor..)
        {
            if let Err(err) = self.handle_line(tail, on_frame) {
                return Err((bytes.len(), err));
            }
            cursor = bytes.len();
        }
        Ok(cursor)
    }

    fn process_borrowed_slice<F: FnMut(Option<&str>, Option<&str>, &str)>(
        &mut self,
        slice: &str,
        on_frame: &mut F,
    ) -> BistreResult<()> {
        let cursor = match self.scan_lines(slice, 0, false, on_frame) {
            Ok(cursor) => cursor,
            Err((next_cursor, err)) => {
                if let Some(tail) = slice.get(next_cursor..)
                    && !tail.is_empty()
                {
                    self.pending.push_str(tail);
                }
                self.scanned = 0;
                return Err(err);
            }
        };
        let left = slice.len() - cursor.min(slice.len());
        if left > self.limits.line {
            self.scanned = 0;
            return Err(BistreError::with_detail(
                DiagnosticKey::ProviderStreamInterrupted,
                "sse_line_cap",
            ));
        }
        if left > 0
            && let Some(tail) = slice.get(cursor..)
        {
            self.pending.push_str(tail);
            self.scanned = left - usize::from(tail.as_bytes().last() == Some(&b'\r'));
        } else {
            self.scanned = 0;
        }
        Ok(())
    }

    fn process_pending<F: FnMut(Option<&str>, Option<&str>, &str)>(
        &mut self,
        at_eof: bool,
        on_frame: &mut F,
    ) -> BistreResult<()> {
        // Scan `pending` with a single read cursor so multi-line chunks never allocate a
        // temporary `String` per line or memmove the tail buffer via `drain` on every line.
        let pending = core::mem::take(&mut self.pending);
        let initial_search_from = if at_eof { 0 } else { self.scanned };
        let cursor = match self.scan_lines(&pending, initial_search_from, at_eof, on_frame) {
            Ok(cursor) => cursor,
            Err((next_cursor, err)) => {
                self.pending = recycle_pending(pending, next_cursor);
                self.scanned = 0;
                return Err(err);
            }
        };
        // What is left has no line ending, except perhaps one held-back trailing `\r`.
        let bytes = pending.as_bytes();
        let left = bytes.len() - cursor.min(bytes.len());
        if !at_eof && left > self.limits.line {
            self.pending.clear();
            self.scanned = 0;
            return Err(BistreError::with_detail(
                DiagnosticKey::ProviderStreamInterrupted,
                "sse_line_cap",
            ));
        }
        self.scanned = left - usize::from(bytes.last() == Some(&b'\r') && left > 0);
        self.pending = recycle_pending(pending, cursor);
        Ok(())
    }

    fn handle_line<F: FnMut(Option<&str>, Option<&str>, &str)>(
        &mut self,
        line: &str,
        on_frame: &mut F,
    ) -> BistreResult<()> {
        if line.len() > self.limits.line {
            return Err(BistreError::with_detail(
                DiagnosticKey::ProviderStreamInterrupted,
                "sse_line_cap",
            ));
        }
        if line.is_empty() {
            self.active.dispatch_with(on_frame);
            return Ok(());
        }
        let Some(field) = parse_sse_field(line) else {
            if !self.saw_sse_field {
                self.plain_body.push_str(line);
                self.plain_body.push('\n');
            }
            return Ok(());
        };
        self.saw_sse_field = true;
        match field {
            SseField::Data(value) => {
                // Proxy-coalesced single-line JSON frames without blank separators cannot be
                // part of one JSON value, so flush the completed frame before starting the next.
                if self.active.has_single_complete_json() {
                    self.active.dispatch_with(on_frame);
                }
                self.active.push_data(value);
                if self.active.buffered_bytes() > self.limits.event {
                    self.active.release_buffers();
                    return Err(BistreError::with_detail(
                        DiagnosticKey::ProviderStreamInterrupted,
                        "sse_event_cap",
                    ));
                }
            }
            SseField::Event(value)
                if !value.contains('\0') && value.len() <= MAX_EVENT_NAME_BYTES =>
            {
                let trimmed = value.trim();
                self.active.event = (!trimmed.is_empty()).then(|| trimmed.to_owned());
            }
            SseField::Id(value) if !value.contains('\0') && value.len() <= MAX_EVENT_ID_BYTES => {
                if let Some(existing) = self.last_event_id.as_mut() {
                    value.clone_into(existing);
                } else {
                    self.last_event_id = Some(value.to_owned());
                }
                let trimmed = value.trim();
                self.active.id = (!trimmed.is_empty()).then(|| trimmed.to_owned());
            }
            SseField::Event(_) | SseField::Id(_) | SseField::Comment | SseField::Retry => {}
        }
        Ok(())
    }
}

#[cfg(test)]
#[expect(
    clippy::disallowed_methods,
    reason = "tests map errors to empty values that the following assertions reject"
)]
#[path = "../tests/sse_tests.rs"]
mod tests;
