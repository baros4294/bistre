//! Deterministic bounded summary formatting for Content-Addressed Node DAG branch folds.

use crate::NodeRole;

use super::super::encoding::{
    is_clean_json_ascii, push_json_str_content, write_branch_fold_json_prefix,
};
use super::super::{DagNode, InMemoryDag, NodeId, NodePayload};
use super::FoldBudget;
use super::plan::cumulative_folded_count;

/// Default character cap for a deterministic branch fold summary.
pub const DEFAULT_FOLD_SUMMARY_CHARS: usize = 6_000;
/// Minimum character budget reserved for a fold summary when squeezing into a tight window.
pub const MIN_FOLD_SUMMARY_CHARS: usize = 64;

const MAX_SUMMARY_PREALLOC: usize = 4_096;

/// Truncates `text` to at most `max_chars` Unicode scalar values without splitting UTF-8 codepoints.
#[must_use]
pub fn truncate_summary_chars(text: &str, max_chars: usize) -> String {
    let trimmed = text.trim();
    if trimmed.len() <= max_chars || trimmed.chars().count() <= max_chars {
        return trimmed.to_owned();
    }
    if max_chars <= 3 {
        return trimmed.chars().take(max_chars).collect();
    }
    let mut out: String = trimmed.chars().take(max_chars - 3).collect();
    out.push_str("...");
    out
}

#[inline]
const fn is_ascii_ws(b: u8) -> bool {
    matches!(b, b' ' | 0x09..=0x0d)
}

#[inline]
const fn role_line_prefix(role: NodeRole) -> &'static str {
    match role {
        NodeRole::System => "\nsystem: ",
        NodeRole::User => "\nuser: ",
        NodeRole::Assistant => "\nassistant: ",
        NodeRole::Tool => "\ntool: ",
        NodeRole::Unknown => "\nunknown: ",
    }
}

#[inline]
const fn role_line_json_prefix(role: NodeRole) -> &'static [u8] {
    match role {
        NodeRole::System => br"\nsystem: ",
        NodeRole::User => br"\nuser: ",
        NodeRole::Assistant => br"\nassistant: ",
        NodeRole::Tool => br"\ntool: ",
        NodeRole::Unknown => br"\nunknown: ",
    }
}

#[inline]
fn trim_start_ascii_fast(text: &str) -> &str {
    let bytes = text.as_bytes();
    if bytes.first().is_some_and(|&b| b > 0x20 && b < 0x80) {
        return text;
    }
    let mut start = 0_usize;
    while let Some(&b) = bytes.get(start) {
        if is_ascii_ws(b) {
            start += 1;
        } else if b >= 0x80 {
            return text.get(start..).unwrap_or("").trim_start();
        } else {
            break;
        }
    }
    text.get(start..).unwrap_or("")
}

#[inline]
fn trim_ascii_fast(text: &str) -> &str {
    let bytes = text.as_bytes();
    if bytes.first().is_some_and(|&b| b > 0x20 && b < 0x80)
        && bytes.last().is_some_and(|&b| b > 0x20 && b < 0x80)
    {
        return text;
    }
    let slice = trim_start_ascii_fast(text);
    let bytes = slice.as_bytes();
    let mut end = bytes.len();
    while end > 0 && bytes.get(end - 1).is_some_and(|&b| is_ascii_ws(b)) {
        end -= 1;
    }
    let out = slice.get(..end).unwrap_or("");
    if out.as_bytes().last().is_some_and(|&b| b >= 0x80) {
        out.trim_end()
    } else {
        out
    }
}

pub(super) fn truncate_summary_owned(text: String, max_chars: usize) -> String {
    let trimmed = trim_ascii_fast(&text);
    if trimmed.len() == text.len()
        && (trimmed.len() <= max_chars || trimmed.chars().count() <= max_chars)
    {
        return text;
    }
    truncate_summary_chars(trimmed, max_chars)
}

pub(super) fn summary_char_cap(budget: &FoldBudget, pinned_and_kept_tokens: u64) -> usize {
    if budget.max_context_tokens == 0 {
        return budget.max_summary_chars.max(MIN_FOLD_SUMMARY_CHARS);
    }
    let avail_tokens = budget
        .max_context_tokens
        .saturating_sub(pinned_and_kept_tokens)
        .saturating_sub(4);
    let token_chars = usize::try_from(avail_tokens.saturating_mul(4)).unwrap_or(usize::MAX);
    token_chars.min(budget.max_summary_chars).max(16)
}

struct BoundedSummaryWriter<'j> {
    buf: Vec<u8>,
    json_buf: Option<&'j mut Vec<u8>>,
    json_summary_start: usize,
    max_chars: usize,
    chars_written: usize,
    truncated: bool,
}

impl<'j> BoundedSummaryWriter<'j> {
    fn new(max_chars: usize, estimated_bytes: usize, json_buf: Option<&'j mut Vec<u8>>) -> Self {
        let base_cap = max_chars.min(estimated_bytes).min(MAX_SUMMARY_PREALLOC);
        let initial_cap = if json_buf.is_some() {
            base_cap.saturating_add(48)
        } else {
            base_cap
        };
        let json_summary_start = json_buf.as_ref().map_or(0, |b| b.len());
        Self {
            buf: Vec::with_capacity(initial_cap),
            json_buf,
            json_summary_start,
            max_chars,
            chars_written: 0,
            truncated: false,
        }
    }

    fn is_full(&self) -> bool {
        self.truncated
    }

    #[inline]
    fn push_ascii(&mut self, s: &str) {
        if self.truncated || s.is_empty() {
            return;
        }
        let rem = self.max_chars.saturating_sub(self.chars_written);
        let written = if s.len() <= rem {
            self.buf.extend_from_slice(s.as_bytes());
            self.chars_written = self.chars_written.saturating_add(s.len());
            s
        } else {
            self.truncated = true;
            if let Some(prefix) = s.get(..rem) {
                self.buf.extend_from_slice(prefix.as_bytes());
                self.chars_written = self.max_chars;
                prefix
            } else {
                ""
            }
        };
        if let Some(jb) = self.json_buf.as_deref_mut()
            && !written.is_empty()
        {
            push_json_str_content(jb, written);
        }
    }

    #[inline]
    fn push_clean_literal(&mut self, s: &str) {
        if self.truncated || s.is_empty() {
            return;
        }
        let rem = self.max_chars.saturating_sub(self.chars_written);
        let written = if s.len() <= rem {
            self.buf.extend_from_slice(s.as_bytes());
            self.chars_written = self.chars_written.saturating_add(s.len());
            s
        } else {
            self.truncated = true;
            if let Some(prefix) = s.get(..rem) {
                self.buf.extend_from_slice(prefix.as_bytes());
                self.chars_written = self.max_chars;
                prefix
            } else {
                ""
            }
        };
        if let Some(jb) = self.json_buf.as_deref_mut()
            && !written.is_empty()
        {
            jb.extend_from_slice(written.as_bytes());
        }
    }

    #[inline]
    fn push_newline_clean_literal(&mut self, s: &str, json_bytes: &[u8]) {
        let rem = self.max_chars.saturating_sub(self.chars_written);
        if !self.truncated && s.len() <= rem {
            self.buf.extend_from_slice(s.as_bytes());
            self.chars_written = self.chars_written.saturating_add(s.len());
            if let Some(jb) = self.json_buf.as_deref_mut() {
                jb.extend_from_slice(json_bytes);
            }
        } else {
            self.push_ascii(s);
        }
    }

    fn push_str(&mut self, s: &str) {
        if self.truncated || s.is_empty() {
            return;
        }
        if s.is_ascii() {
            self.push_ascii(s);
            return;
        }
        let start_len = self.buf.len();
        let mut utf8_tmp = [0_u8; 4];
        for ch in s.chars() {
            if self.chars_written >= self.max_chars {
                self.truncated = true;
                break;
            }
            let encoded = ch.encode_utf8(&mut utf8_tmp);
            self.buf.extend_from_slice(encoded.as_bytes());
            self.chars_written = self.chars_written.saturating_add(1);
        }
        if let Some(jb) = self.json_buf.as_deref_mut()
            && let Some(added_bytes) = self.buf.get(start_len..)
            && !added_bytes.is_empty()
            && let Ok(added) = core::str::from_utf8(added_bytes)
        {
            push_json_str_content(jb, added);
        }
    }

    fn push_u32(&mut self, mut n: u32) {
        let mut digits = [0_u8; 10];
        let mut pos = digits.len();
        loop {
            pos -= 1;
            if let Some(slot) = digits.get_mut(pos) {
                *slot = b'0' + u8::try_from(n % 10).unwrap_or(0);
            }
            n /= 10;
            if n == 0 {
                break;
            }
        }
        if let Some(slice) = digits.get(pos..)
            && let Ok(s) = core::str::from_utf8(slice)
        {
            self.push_clean_literal(s);
        }
    }

    fn push_truncated_trimmed(&mut self, text: &str, max_item_chars: usize) {
        let trimmed = trim_ascii_fast(text);
        if trimmed.len() <= max_item_chars {
            self.push_str(trimmed);
            return;
        }
        if let Some(prefix_bytes) = trimmed.as_bytes().get(..max_item_chars)
            && prefix_bytes.is_ascii()
        {
            if max_item_chars <= 3 {
                if let Some(prefix) = trimmed.get(..max_item_chars) {
                    self.push_ascii(prefix);
                }
            } else if let Some(prefix) = trimmed.get(..max_item_chars - 3) {
                self.push_ascii(prefix);
                self.push_clean_literal("...");
            }
            return;
        }
        if let Some((cut_byte, _)) = trimmed.char_indices().nth(max_item_chars) {
            if max_item_chars <= 3 {
                if let Some(prefix) = trimmed.get(..cut_byte) {
                    self.push_str(prefix);
                }
            } else if let Some((ellip_byte, _)) = trimmed.char_indices().nth(max_item_chars - 3)
                && let Some(prefix) = trimmed.get(..ellip_byte)
            {
                self.push_str(prefix);
                self.push_clean_literal("...");
            }
        } else {
            self.push_str(trimmed);
        }
    }

    #[inline]
    fn push_preformatted_json_line(&mut self, json_line: &[u8]) {
        let Some(summary_tail) = json_line.get(2..) else {
            return;
        };
        let char_len = summary_tail.len().saturating_add(1);
        let rem = self.max_chars.saturating_sub(self.chars_written);
        if char_len <= rem {
            self.buf.push(b'\n');
            self.buf.extend_from_slice(summary_tail);
            self.chars_written = self.chars_written.saturating_add(char_len);
            if let Some(jb) = self.json_buf.as_deref_mut() {
                jb.extend_from_slice(json_line);
            }
            return;
        }
        self.truncated = true;
        if rem == 0 {
            return;
        }
        self.buf.push(b'\n');
        let tail_take = rem - 1;
        if let Some(prefix) = summary_tail.get(..tail_take) {
            self.buf.extend_from_slice(prefix);
            if let Some(jb) = self.json_buf.as_deref_mut() {
                jb.extend_from_slice(br"\n");
                jb.extend_from_slice(prefix);
            }
        }
        self.chars_written = self.max_chars;
    }

    /// Streams consecutive preformatted `SummaryLine32` entries using fixed-size 47-byte copies
    /// into pre-sized byte slices (avoiding per-line dynamic `memcpy` calls), returning the
    /// number of slots consumed from `slots`.
    fn push_preformatted_batch(
        &mut self,
        slots: &[u32],
        summary_lines: &[super::super::graph::SummaryLine32],
    ) -> usize {
        let Some(jb) = self.json_buf.as_deref_mut() else {
            return 0;
        };
        let rem_chars = self.max_chars.saturating_sub(self.chars_written);
        if rem_chars == 0 {
            self.truncated = true;
            return slots.len();
        }
        let mut spos = self.buf.len();
        let mut jpos = jb.len();
        let sum_target = spos.saturating_add(rem_chars).saturating_add(48);
        let json_extra = rem_chars.saturating_add(rem_chars / 32).saturating_add(64);
        let json_target = jpos.saturating_add(json_extra);
        self.buf.resize(sum_target, 0);
        jb.resize(json_target, 0);

        let sum_slice = self.buf.as_mut_slice();
        let json_slice = jb.as_mut_slice();
        let mut consumed = 0_usize;

        for &slot in slots {
            let Some((json_len, raw)) = summary_lines
                .get(slot as usize)
                .and_then(super::super::graph::SummaryLine32::raw_parts)
            else {
                break;
            };
            let char_len = json_len - 1;
            let rem = self.max_chars.saturating_sub(self.chars_written);
            if char_len > rem {
                self.truncated = true;
                if rem > 0 {
                    if let Some(slot_byte) = sum_slice.get_mut(spos) {
                        *slot_byte = b'\n';
                    }
                    spos += 1;
                    let tail_take = rem - 1;
                    if let Some(prefix) = raw.get(2..2 + tail_take) {
                        if let Some(dst) = sum_slice.get_mut(spos..spos + tail_take) {
                            dst.copy_from_slice(prefix);
                            spos += tail_take;
                        }
                        if let Some(dst) = json_slice.get_mut(jpos..jpos + 2) {
                            dst.copy_from_slice(br"\n");
                            jpos += 2;
                        }
                        if let Some(dst) = json_slice.get_mut(jpos..jpos + tail_take) {
                            dst.copy_from_slice(prefix);
                            jpos += tail_take;
                        }
                    }
                    self.chars_written = self.max_chars;
                }
                consumed += 1;
                break;
            }
            let [_, _, ref tail @ ..] = *raw;
            let Some([first, rest @ ..]) = sum_slice.get_mut(spos..spos + 46) else {
                break;
            };
            let Some(dst_json) = json_slice.get_mut(jpos..jpos + 47) else {
                break;
            };
            *first = b'\n';
            rest.copy_from_slice(tail);
            dst_json.copy_from_slice(raw);
            spos += char_len;
            jpos += json_len;
            self.chars_written = self.chars_written.saturating_add(char_len);
            consumed += 1;
        }

        self.buf.truncate(spos);
        jb.truncate(jpos);
        consumed
    }

    #[inline]
    fn push_message_line(&mut self, role: NodeRole, content: &str, max_item_chars: usize) {
        let prefix = role_line_prefix(role);
        let rem = self.max_chars.saturating_sub(self.chars_written);
        let start_trimmed = trim_start_ascii_fast(content);
        if max_item_chars > 3 && start_trimmed.len() > max_item_chars {
            let line_len = prefix.len().saturating_add(max_item_chars);
            let sb = start_trimmed.as_bytes();
            if line_len <= rem
                && (sb
                    .get(max_item_chars)
                    .is_some_and(|&b| b > 0x20 && b < 0x80)
                    || sb.last().is_some_and(|&b| b > 0x20 && b < 0x80))
                && let Some(prefix_bytes) = sb.get(..max_item_chars)
                && is_clean_json_ascii(prefix_bytes)
                && let Some(body) = start_trimmed.get(..max_item_chars - 3)
            {
                self.buf.extend_from_slice(prefix.as_bytes());
                self.buf.extend_from_slice(body.as_bytes());
                self.buf.extend_from_slice(b"...");
                self.chars_written = self.chars_written.saturating_add(line_len);
                if let Some(jb) = self.json_buf.as_deref_mut() {
                    jb.extend_from_slice(role_line_json_prefix(role));
                    jb.extend_from_slice(body.as_bytes());
                    jb.extend_from_slice(b"...");
                }
                return;
            }
        }
        let trimmed = trim_ascii_fast(start_trimmed);
        if trimmed.len() <= max_item_chars {
            let line_len = prefix.len().saturating_add(trimmed.len());
            if line_len <= rem && is_clean_json_ascii(trimmed.as_bytes()) {
                self.buf.extend_from_slice(prefix.as_bytes());
                self.buf.extend_from_slice(trimmed.as_bytes());
                self.chars_written = self.chars_written.saturating_add(line_len);
                if let Some(jb) = self.json_buf.as_deref_mut() {
                    jb.extend_from_slice(role_line_json_prefix(role));
                    jb.extend_from_slice(trimmed.as_bytes());
                }
                return;
            }
        }
        self.push_ascii(prefix);
        self.push_truncated_trimmed(trimmed, max_item_chars);
    }

    fn finish(mut self) -> String {
        if self.truncated && self.max_chars > 3 {
            let tail_is_clean = self
                .buf
                .len()
                .checked_sub(3)
                .and_then(|start| self.buf.get(start..))
                .is_some_and(is_clean_json_ascii);
            if tail_is_clean
                && let Some(start) = self.buf.len().checked_sub(3)
                && let Some(tail) = self.buf.get_mut(start..)
            {
                tail.copy_from_slice(b"...");
                if let Some(jb) = self.json_buf.as_deref_mut()
                    && let Some(jstart) = jb.len().checked_sub(3)
                    && jstart >= self.json_summary_start
                    && let Some(jtail) = jb.get_mut(jstart..)
                {
                    jtail.copy_from_slice(b"...");
                }
                return match String::from_utf8(self.buf) {
                    Ok(s) => s,
                    Err(err) => String::from_utf8_lossy(err.as_bytes()).into_owned(),
                };
            }
        }
        let mut out = match String::from_utf8(self.buf) {
            Ok(s) => s,
            Err(err) => String::from_utf8_lossy(err.as_bytes()).into_owned(),
        };
        if self.truncated {
            if self.max_chars > 3 {
                for _ in 0..3 {
                    out.pop();
                }
                out.push_str("...");
                if let Some(jb) = self.json_buf.as_deref_mut() {
                    jb.truncate(self.json_summary_start);
                    push_json_str_content(jb, &out);
                }
            }
        } else {
            let trimmed_len = out.trim_end().len();
            if trimmed_len != out.len() {
                out.truncate(trimmed_len);
                if let Some(jb) = self.json_buf.as_deref_mut() {
                    jb.truncate(self.json_summary_start);
                    push_json_str_content(jb, &out);
                }
            }
        }
        out
    }
}

#[inline]
fn write_node_summary(w: &mut BoundedSummaryWriter<'_>, node: &DagNode, per_item: usize) {
    match node.payload.as_ref() {
        NodePayload::Message { role, content, .. } => {
            w.push_message_line(*role, content, per_item);
        }
        NodePayload::BranchFold {
            summary,
            folded_count,
            ..
        } => {
            w.push_newline_clean_literal("\nprior_fold(", br"\nprior_fold(");
            w.push_u32(*folded_count);
            w.push_clean_literal("): ");
            w.push_truncated_trimmed(summary, per_item);
        }
        NodePayload::ToolCall {
            tool_name, status, ..
        } => {
            w.push_ascii("\ntool(");
            w.push_str(tool_name);
            w.push_clean_literal("): ");
            w.push_str(status);
        }
        NodePayload::Plan { title, status, .. } => {
            w.push_ascii("\nplan(");
            w.push_str(status);
            w.push_clean_literal("): ");
            w.push_str(title);
        }
        NodePayload::Diff { file_path, .. } => {
            w.push_ascii("\ndiff: ");
            w.push_str(file_path);
        }
        NodePayload::Artifact { filename, .. } => {
            w.push_ascii("\nartifact: ");
            w.push_str(filename);
        }
        NodePayload::SessionMeta { key, .. } => {
            w.push_ascii("\nmeta: ");
            w.push_str(key);
        }
    }
}

/// Generates the deterministic bounded fold summary from `slots` while simultaneously streaming
/// the canonical `NodePayload::BranchFold` JSON bytes into `json_buf`, eliminating a second scan
/// and escaping pass over the summary text.
pub(super) fn deterministic_fold_summary_from_slots_with_json(
    dag: &InMemoryDag,
    slots: &[u32],
    folded_branch_head: NodeId,
    folded_count: u32,
    max_chars: usize,
    json_buf: &mut Vec<u8>,
) -> String {
    json_buf.clear();
    let estimated = slots.len().saturating_mul(64).saturating_add(32);
    let json_reserve = max_chars
        .min(estimated)
        .min(MAX_SUMMARY_PREALLOC)
        .saturating_add(256);
    json_buf.reserve(json_reserve);
    write_branch_fold_json_prefix(json_buf, folded_branch_head, folded_count);
    let mut w = BoundedSummaryWriter::new(max_chars, estimated, Some(json_buf));
    w.push_clean_literal("[Folded ");
    w.push_u32(folded_count);
    w.push_clean_literal(" nodes]");
    let per_item = (max_chars / slots.len().max(1)).clamp(32, 240);
    let use_preformatted_32 = per_item == 32;
    let nodes_slice = dag.nodes_slice();
    let summary_lines = dag.summary_lines_slice();
    let mut idx = 0_usize;
    while let Some(&slot) = slots.get(idx) {
        if w.is_full() {
            break;
        }
        if use_preformatted_32
            && summary_lines
                .get(slot as usize)
                .and_then(super::super::graph::SummaryLine32::raw_parts)
                .is_some()
        {
            let rest = slots.get(idx..).unwrap_or_default();
            let consumed = w.push_preformatted_batch(rest, summary_lines);
            if consumed > 0 {
                idx = idx.saturating_add(consumed);
                continue;
            }
            if let Some((len, raw)) = summary_lines
                .get(slot as usize)
                .and_then(super::super::graph::SummaryLine32::raw_parts)
                && let Some(json_line) = raw.get(..len)
            {
                w.push_preformatted_json_line(json_line);
                idx = idx.saturating_add(1);
                continue;
            }
        }
        if let Some(node) = nodes_slice.get(slot as usize) {
            write_node_summary(&mut w, node, per_item);
        }
        idx = idx.saturating_add(1);
    }
    let summary = w.finish();
    json_buf.extend_from_slice(br#""}"#);
    summary
}

/// Deterministic fallback summary generator over folded DAG nodes, strictly bounded to `max_chars`.
#[must_use]
pub fn deterministic_fold_summary(nodes: &[&DagNode], max_chars: usize) -> String {
    let estimated = nodes.len().saturating_mul(64).saturating_add(32);
    let mut w = BoundedSummaryWriter::new(max_chars, estimated, None);
    w.push_clean_literal("[Folded ");
    w.push_u32(cumulative_folded_count(nodes));
    w.push_clean_literal(" nodes]");
    let per_item = (max_chars / nodes.len().max(1)).clamp(32, 240);
    for node in nodes {
        if w.is_full() {
            break;
        }
        write_node_summary(&mut w, node, per_item);
    }
    w.finish()
}
