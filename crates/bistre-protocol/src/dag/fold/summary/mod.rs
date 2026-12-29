//! Deterministic bounded summary formatting for Content-Addressed Node DAG branch folds.

mod writer;

use crate::NodeRole;

use super::super::encoding::write_branch_fold_json_prefix;
use super::super::{DagNode, InMemoryDag, NodeId, NodePayload};
use super::FoldBudget;
use super::plan::cumulative_folded_count;
use writer::BoundedSummaryWriter;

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
pub(super) const fn role_line_prefix(role: NodeRole) -> &'static str {
    match role {
        NodeRole::System => "\nsystem: ",
        NodeRole::User => "\nuser: ",
        NodeRole::Assistant => "\nassistant: ",
        NodeRole::Tool => "\ntool: ",
        NodeRole::Unknown => "\nunknown: ",
    }
}

#[inline]
pub(super) const fn role_line_json_prefix(role: NodeRole) -> &'static [u8] {
    match role {
        NodeRole::System => br"\nsystem: ",
        NodeRole::User => br"\nuser: ",
        NodeRole::Assistant => br"\nassistant: ",
        NodeRole::Tool => br"\ntool: ",
        NodeRole::Unknown => br"\nunknown: ",
    }
}

#[inline]
pub(super) fn trim_start_ascii_fast(text: &str) -> &str {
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
pub(super) fn trim_ascii_fast(text: &str) -> &str {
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

pub(in super::super) fn truncate_summary_owned(text: String, max_chars: usize) -> String {
    let trimmed = trim_ascii_fast(&text);
    if trimmed.len() == text.len()
        && (trimmed.len() <= max_chars || trimmed.chars().count() <= max_chars)
    {
        return text;
    }
    truncate_summary_chars(trimmed, max_chars)
}

pub(in super::super) fn summary_char_cap(
    budget: &FoldBudget,
    pinned_and_kept_tokens: u64,
) -> usize {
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
pub(in super::super) fn deterministic_fold_summary_from_slots_with_json(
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
