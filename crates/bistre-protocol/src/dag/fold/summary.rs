//! Deterministic bounded summary formatting for Content-Addressed Node DAG branch folds.

use super::super::{DagNode, NodePayload};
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

pub(super) fn truncate_summary_owned(text: String, max_chars: usize) -> String {
    let trimmed = text.trim();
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

struct BoundedSummaryWriter {
    buf: String,
    max_chars: usize,
    chars_written: usize,
    truncated: bool,
}

impl BoundedSummaryWriter {
    fn new(max_chars: usize, estimated_bytes: usize) -> Self {
        let initial_cap = max_chars.min(estimated_bytes).min(MAX_SUMMARY_PREALLOC);
        Self {
            buf: String::with_capacity(initial_cap),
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
        if s.len() <= rem {
            self.buf.push_str(s);
            self.chars_written = self.chars_written.saturating_add(s.len());
        } else {
            if let Some(prefix) = s.get(..rem) {
                self.buf.push_str(prefix);
                self.chars_written = self.max_chars;
            }
            self.truncated = true;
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
        for ch in s.chars() {
            if self.chars_written >= self.max_chars {
                self.truncated = true;
                return;
            }
            self.buf.push(ch);
            self.chars_written = self.chars_written.saturating_add(1);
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
            self.push_ascii(s);
        }
    }

    fn push_truncated_trimmed(&mut self, text: &str, max_item_chars: usize) {
        let trimmed = text.trim();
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
                self.push_ascii("...");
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
                self.push_ascii("...");
            }
        } else {
            self.push_str(trimmed);
        }
    }

    fn finish(mut self) -> String {
        if self.truncated {
            if self.max_chars > 3 {
                for _ in 0..3 {
                    self.buf.pop();
                }
                self.buf.push_str("...");
            }
        } else {
            let trimmed_len = self.buf.trim_end().len();
            self.buf.truncate(trimmed_len);
        }
        self.buf
    }
}

/// Deterministic fallback summary generator over folded DAG nodes, strictly bounded to `max_chars`.
#[must_use]
pub fn deterministic_fold_summary(nodes: &[&DagNode], max_chars: usize) -> String {
    let estimated = nodes.len().saturating_mul(64).saturating_add(32);
    let mut w = BoundedSummaryWriter::new(max_chars, estimated);
    w.push_ascii("[Folded ");
    w.push_u32(cumulative_folded_count(nodes));
    w.push_ascii(" nodes]");
    let per_item = (max_chars / nodes.len().max(1)).clamp(32, 240);
    for node in nodes {
        if w.is_full() {
            break;
        }
        w.push_ascii("\n");
        match &node.payload {
            NodePayload::Message { role, content, .. } => {
                w.push_ascii(role.as_str());
                w.push_ascii(": ");
                w.push_truncated_trimmed(content, per_item);
            }
            NodePayload::BranchFold {
                summary,
                folded_count,
                ..
            } => {
                w.push_ascii("prior_fold(");
                w.push_u32(*folded_count);
                w.push_ascii("): ");
                w.push_truncated_trimmed(summary, per_item);
            }
            NodePayload::ToolCall {
                tool_name, status, ..
            } => {
                w.push_ascii("tool(");
                w.push_str(tool_name);
                w.push_ascii("): ");
                w.push_str(status);
            }
            NodePayload::Plan { title, status, .. } => {
                w.push_ascii("plan(");
                w.push_str(status);
                w.push_ascii("): ");
                w.push_str(title);
            }
            NodePayload::Diff { file_path, .. } => {
                w.push_ascii("diff: ");
                w.push_str(file_path);
            }
            NodePayload::Artifact { filename, .. } => {
                w.push_ascii("artifact: ");
                w.push_str(filename);
            }
            NodePayload::SessionMeta { key, .. } => {
                w.push_ascii("meta: ");
                w.push_str(key);
            }
        }
    }
    w.finish()
}
