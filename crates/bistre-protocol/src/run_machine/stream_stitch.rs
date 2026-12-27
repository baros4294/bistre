//! Boundary-safe multi-hop continuation stitching, live-UI/WAL leading-edge buffering,
//! Markdown fence tracking (3+/4+ backticks and `~~~`), and canonicalized tool-cycle detection.

use std::borrow::Cow;
use std::collections::{BTreeMap, VecDeque};

use serde::Deserialize;
use serde_json::value::RawValue;

use crate::replay_types::StoredToolCall;

/// Minimum overlap length (in Unicode scalar values) required for suffix-prefix deduplication.
const MIN_STITCH_OVERLAP_CHARS: usize = 16;
/// Maximum leading-edge window inspected for suffix-prefix deduplication.
const MAX_STITCH_OVERLAP_CHARS: usize = 256;
/// Maximum prefix tail retained for overlap detection (2x overlap window).
const PREFIX_TAIL_CHARS: usize = MAX_STITCH_OVERLAP_CHARS * 2;
/// Maximum rolling window entries retained for tool-call cycle detection.
pub const TOOL_CYCLE_WINDOW: usize = 16;

/// An unclosed `CommonMark` fenced code block active at the end of a partial reply.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OpenFence {
    pub marker: char,
    pub len: usize,
}

fn parse_fence_line(line: &str) -> Option<(char, usize, &str)> {
    let line = line.strip_suffix('\r').unwrap_or(line);
    let spaces = line.bytes().take_while(|&b| b == b' ').count();
    if spaces > 3 {
        return None;
    }
    let trimmed = line.get(spaces..)?;
    let marker = trimmed.chars().next().filter(|&c| c == '`' || c == '~')?;
    let len = trimmed.chars().take_while(|&c| c == marker).count();
    if len < 3 {
        return None;
    }
    let rest = trimmed.get(len..).unwrap_or("");
    Some((marker, len, rest))
}

/// Computes whether `text` ends inside an unclosed `CommonMark` fenced code block.
/// Properly tracks nested 4+ backtick fences (a 3-backtick fence cannot close a 4-backtick block)
/// and tilde (`~~~`) fences.
#[must_use]
pub fn open_fence_at_end(text: &str) -> Option<OpenFence> {
    let mut open: Option<OpenFence> = None;
    for raw_line in text.split('\n') {
        let Some((marker, len, rest)) = parse_fence_line(raw_line) else {
            continue;
        };
        match open {
            None => {
                if marker != '`' || !rest.contains('`') {
                    open = Some(OpenFence { marker, len });
                }
            }
            Some(cur) if marker == cur.marker && len >= cur.len && rest.trim().is_empty() => {
                open = None;
            }
            Some(_) => {}
        }
    }
    open
}

/// Returns the last `max_chars` characters of `text` on a valid UTF-8 boundary.
#[must_use]
pub fn trailing_chars(text: &str, max_chars: usize) -> &str {
    let total = text.chars().count();
    if total <= max_chars {
        return text;
    }
    let skip = total.saturating_sub(max_chars);
    let byte_start = text.char_indices().nth(skip).map_or(0, |(idx, _)| idx);
    text.get(byte_start..).unwrap_or(text)
}

/// Byte offset past a redundant re-opened fence line at the start of `incoming` when `open_fence`
/// is already active at the end of the prior hop.
fn redundant_fence_opener_bytes(open_fence: Option<OpenFence>, incoming: &str) -> usize {
    let Some(fence) = open_fence else {
        return 0;
    };
    let lead_nl = incoming
        .bytes()
        .take_while(|&b| b == b'\n' || b == b'\r')
        .count();
    let Some(after_nl) = incoming.get(lead_nl..) else {
        return 0;
    };
    let Some((first_line, _)) = after_nl.split_once('\n') else {
        return 0;
    };
    let Some((marker, len, rest)) = parse_fence_line(first_line) else {
        return 0;
    };
    if marker == fence.marker && len >= fence.len && (marker != '`' || !rest.contains('`')) {
        lead_nl.saturating_add(first_line.len()).saturating_add(1)
    } else {
        0
    }
}

fn has_two_distinct_non_ws_chars(s: &str) -> bool {
    let mut first: Option<char> = None;
    for ch in s.chars().filter(|c| !c.is_whitespace()) {
        match first {
            None => first = Some(ch),
            Some(prev) if prev != ch => return true,
            Some(_) => {}
        }
    }
    false
}

/// Computes suffix-prefix overlap bytes between `prefix_tail` and `rem`, enforcing the minimum
/// overlap length and structural word/character guards.
fn suffix_prefix_overlap_bytes(prefix_tail: &str, rem: &str) -> usize {
    if prefix_tail.is_empty() || rem.is_empty() {
        return 0;
    }
    let rem_bounds: Vec<usize> = rem
        .char_indices()
        .take(MAX_STITCH_OVERLAP_CHARS)
        .map(|(i, c)| i.saturating_add(c.len_utf8()))
        .collect();
    if rem_bounds.len() < MIN_STITCH_OVERLAP_CHARS {
        return 0;
    }
    for k in (MIN_STITCH_OVERLAP_CHARS..=rem_bounds.len()).rev() {
        let Some(&byte_len) = rem_bounds.get(k - 1) else {
            continue;
        };
        let Some(cand) = rem.get(..byte_len) else {
            continue;
        };
        if !prefix_tail.ends_with(cand) || !has_two_distinct_non_ws_chars(cand) {
            continue;
        }
        let before_idx = prefix_tail.len().saturating_sub(byte_len);
        let char_before = prefix_tail
            .get(..before_idx)
            .and_then(|s| s.chars().next_back());
        let first_char = cand.chars().next();
        if char_before.is_some_and(char::is_alphanumeric)
            && first_char.is_some_and(char::is_alphanumeric)
        {
            continue;
        }
        let last_char = cand.chars().next_back();
        let char_after = rem.get(byte_len..).and_then(|s| s.chars().next());
        let mid_word_end = last_char.is_some_and(char::is_alphanumeric)
            && char_after.is_some_and(char::is_alphanumeric);
        if mid_word_end && k < 24 {
            continue;
        }
        return byte_len;
    }
    0
}

/// Computes the byte offset in `incoming` to trim so `prefix` + `incoming[offset..]` avoids
/// redundant re-opened fences and duplicated overlap spans.
#[must_use]
pub fn compute_stitch_trim_bytes(prefix: &str, incoming: &str) -> usize {
    if prefix.is_empty() || incoming.is_empty() {
        return 0;
    }
    let fence = open_fence_at_end(prefix);
    let tail = trailing_chars(prefix, PREFIX_TAIL_CHARS);
    compute_stitch_trim_bytes_with_fence(fence, tail, incoming)
}

/// Same as [`compute_stitch_trim_bytes`] using precomputed `open_fence` and `prefix_tail`.
#[must_use]
pub fn compute_stitch_trim_bytes_with_fence(
    open_fence: Option<OpenFence>,
    prefix_tail: &str,
    incoming: &str,
) -> usize {
    let fence_skip = redundant_fence_opener_bytes(open_fence, incoming);
    let rem = incoming.get(fence_skip..).unwrap_or("");
    let overlap_skip = suffix_prefix_overlap_bytes(prefix_tail, rem);
    fence_skip.saturating_add(overlap_skip)
}

fn could_be_incomplete_fence_opener(open_fence: Option<OpenFence>, buf: &str) -> bool {
    let Some(fence) = open_fence else {
        return false;
    };
    let lead_nl = buf
        .bytes()
        .take_while(|&b| b == b'\n' || b == b'\r')
        .count();
    let Some(after_nl) = buf.get(lead_nl..) else {
        return false;
    };
    if after_nl.contains('\n') {
        return false;
    }
    let spaces = after_nl.bytes().take_while(|&b| b == b' ').count();
    if spaces > 3 {
        return false;
    }
    let rest = after_nl.get(spaces..).unwrap_or("");
    rest.is_empty()
        || rest.chars().all(|c| c == fence.marker)
        || (rest.starts_with(fence.marker)
            && rest.chars().take_while(|&c| c == fence.marker).count() >= fence.len)
}

/// Leading-edge buffer for continuation hop `k >= 1` ensuring live UI deltas, WAL chunks, and
/// final `stitch_outcome` emit byte-identical stitched output.
#[derive(Debug, Default)]
pub struct HopLeadingEdgeBuffer {
    active: bool,
    open_fence: Option<OpenFence>,
    prefix_tail: String,
    buf: String,
    resolved: bool,
}

impl HopLeadingEdgeBuffer {
    /// Pass-through buffer for hop `k == 0` (zero buffering latency).
    #[must_use]
    pub fn passthrough() -> Self {
        Self {
            active: false,
            open_fence: None,
            prefix_tail: String::new(),
            buf: String::new(),
            resolved: true,
        }
    }

    /// Buffering stitcher for hop `k >= 1`, anchored to the accumulated prefix text.
    #[must_use]
    pub fn for_continuation(accumulated_prefix: &str) -> Self {
        if accumulated_prefix.is_empty() {
            return Self::passthrough();
        }
        Self {
            active: true,
            open_fence: open_fence_at_end(accumulated_prefix),
            prefix_tail: trailing_chars(accumulated_prefix, PREFIX_TAIL_CHARS).to_owned(),
            buf: String::new(),
            resolved: false,
        }
    }

    /// Feeds a streamed text delta and returns any text now guaranteed safe to emit to UI + WAL.
    pub fn push(&mut self, delta: &str) -> String {
        if !self.active || self.resolved {
            return delta.to_owned();
        }
        self.buf.push_str(delta);
        if self.can_resolve_now() {
            self.drain_resolved()
        } else {
            String::new()
        }
    }

    /// Flushes any remaining buffered leading-edge bytes at hop end.
    pub fn finish(&mut self) -> String {
        if !self.active || self.resolved {
            return String::new();
        }
        self.drain_resolved()
    }

    fn can_resolve_now(&self) -> bool {
        if could_be_incomplete_fence_opener(self.open_fence, &self.buf) {
            return self.buf.chars().count() > MAX_STITCH_OVERLAP_CHARS;
        }
        let fence_skip = redundant_fence_opener_bytes(self.open_fence, &self.buf);
        let rem = self.buf.get(fence_skip..).unwrap_or("");
        let rem_chars = rem.chars().count();
        if rem_chars > MAX_STITCH_OVERLAP_CHARS {
            return true;
        }
        rem_chars >= MIN_STITCH_OVERLAP_CHARS && !self.prefix_tail.contains(rem)
    }

    fn drain_resolved(&mut self) -> String {
        self.resolved = true;
        let skip =
            compute_stitch_trim_bytes_with_fence(self.open_fence, &self.prefix_tail, &self.buf);
        let emitted = self.buf.get(skip..).unwrap_or("").to_owned();
        self.buf.clear();
        emitted
    }
}

#[derive(Deserialize, PartialEq, Eq, PartialOrd, Ord)]
#[serde(transparent)]
struct BorrowedKey<'a>(#[serde(borrow)] Cow<'a, str>);

#[derive(Deserialize)]
#[serde(transparent)]
struct BorrowedStr<'a>(#[serde(borrow)] Cow<'a, str>);

fn push_json_str(out: &mut String, s: &str) {
    if !s.bytes().any(|b| b < 0x20 || b == b'"' || b == b'\\') {
        out.push('"');
        out.push_str(s);
        out.push('"');
    } else if let Ok(encoded) = serde_json::to_string(s) {
        out.push_str(&encoded);
    }
}

fn write_canonical_raw_json(raw: &RawValue, out: &mut String) {
    let s = raw.get().trim();
    match s.as_bytes().first() {
        Some(b'{') => {
            let Ok(map) = serde_json::from_str::<BTreeMap<BorrowedKey<'_>, &RawValue>>(s) else {
                out.push_str(s);
                return;
            };
            out.push('{');
            for (idx, (k, v)) in map.into_iter().enumerate() {
                if idx > 0 {
                    out.push(',');
                }
                push_json_str(out, k.0.as_ref());
                out.push(':');
                write_canonical_raw_json(v, out);
            }
            out.push('}');
        }
        Some(b'[') => {
            let Ok(items) = serde_json::from_str::<Vec<&RawValue>>(s) else {
                out.push_str(s);
                return;
            };
            out.push('[');
            for (idx, item) in items.into_iter().enumerate() {
                if idx > 0 {
                    out.push(',');
                }
                write_canonical_raw_json(item, out);
            }
            out.push(']');
        }
        Some(b'"') => {
            if !s.contains('\\') {
                out.push_str(s);
            } else if let Ok(decoded) = serde_json::from_str::<BorrowedStr<'_>>(s) {
                push_json_str(out, decoded.0.as_ref());
            } else {
                out.push_str(s);
            }
        }
        Some(b'-' | b'0'..=b'9') => {
            if let Ok(num) = serde_json::from_str::<serde_json::Number>(s)
                && let Ok(encoded) = serde_json::to_string(&num)
            {
                out.push_str(&encoded);
            } else {
                out.push_str(s);
            }
        }
        _ => out.push_str(s),
    }
}

/// Canonicalizes a batch of tool calls (sorting JSON argument keys deterministically) so
/// whitespace or key-order jitter cannot evade cycle detection.
#[must_use]
pub fn canonical_tool_batch_signature(calls: &[StoredToolCall]) -> String {
    let cap: usize = calls
        .iter()
        .map(|c| {
            c.name
                .len()
                .saturating_add(c.arguments_json.len())
                .saturating_add(2)
        })
        .sum();
    let mut out = String::with_capacity(cap);
    for (idx, c) in calls.iter().enumerate() {
        if idx > 0 {
            out.push('|');
        }
        out.push_str(&c.name);
        out.push(':');
        match serde_json::from_str::<&RawValue>(&c.arguments_json) {
            Ok(raw) => write_canonical_raw_json(raw, &mut out),
            Err(_) => out.push_str(c.arguments_json.trim()),
        }
    }
    out
}

/// Detects period-1 repeats (4 identical batches in a row) and period-2 alternating cycles
/// (`A -> B -> A -> B -> A`) before committing the offending tool turn.
#[must_use]
pub fn detect_tool_cycle(history: &VecDeque<String>, next_sig: &str) -> bool {
    let n = history.len();
    // Period-1: 3 consecutive prior occurrences of `next_sig` (making 4 total).
    if n >= 3
        && history.get(n - 1).map(String::as_str) == Some(next_sig)
        && history.get(n - 2).map(String::as_str) == Some(next_sig)
        && history.get(n - 3).map(String::as_str) == Some(next_sig)
    {
        return true;
    }
    // Period-2: `A, B, A, B` followed by `A` (with `A != B`).
    if n >= 4
        && let (Some(h4), Some(h3), Some(h2), Some(h1)) = (
            history.get(n - 4).map(String::as_str),
            history.get(n - 3).map(String::as_str),
            history.get(n - 2).map(String::as_str),
            history.get(n - 1).map(String::as_str),
        )
        && h4 == next_sig
        && h2 == next_sig
        && h3 == h1
        && h1 != next_sig
    {
        return true;
    }
    false
}

/// Records `sig` into the bounded rolling window after cycle detection passes.
pub fn record_tool_batch_signature(history: &mut VecDeque<String>, sig: String) {
    if history.len() >= TOOL_CYCLE_WINDOW {
        history.pop_front();
    }
    history.push_back(sig);
}

#[cfg(test)]
mod tests {
    use super::canonical_tool_batch_signature;
    use crate::replay_types::StoredToolCall;

    fn call(name: &str, args: &str) -> StoredToolCall {
        StoredToolCall {
            call_id: "c1".to_owned(),
            name: name.to_owned(),
            arguments_json: args.to_owned(),
            thought_signature: None,
        }
    }

    #[test]
    fn canonical_tool_batch_signature_matches_serde_dom_for_objects_arrays_escapes_and_numbers()
    -> Result<(), serde_json::Error> {
        let raw =
            r#" { "b": [ { "y": 1e2, "x": "\u0041\/b" }, true, null ], "a\"k": "v\n1", "a": -0 } "#;
        let dom_val: serde_json::Value = serde_json::from_str(raw)?;
        let dom_expected = format!("read:{dom_val}");
        let a = canonical_tool_batch_signature(&[call("read", raw)]);
        let b = canonical_tool_batch_signature(&[call(
            "read",
            r#"{"a":-0.0,"a\"k":"v\n1","b":[{"x":"A/b","y":100.0},true,null]}"#,
        )]);
        assert_eq!(a, dom_expected);
        assert_eq!(a, b);

        let batch = canonical_tool_batch_signature(&[
            call("read", r#"{"b":2,"a":1}"#),
            call("broken", "  {not json  "),
        ]);
        assert_eq!(batch, r#"read:{"a":1,"b":2}|broken:{not json"#);
        Ok(())
    }
}
