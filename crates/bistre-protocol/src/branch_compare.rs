//! Pure-Rust inline DAG branch-comparison projection for the Living Folio.
//!
//! Computes deterministic sibling metadata, default compare-target selection,
//! concise single-line previews, and ordered line/word diff rows between two
//! sibling branches without any storage or UI dependencies.

mod diff;
#[cfg(test)]
mod tests;

use diff::compute_ordered_line_diff;

/// Permanent schema version for [`BranchCompareFrame`] wire payloads (locked at v1).
pub const BRANCH_COMPARE_SCHEMA_VERSION: u32 = 1;

/// Maximum sibling branches accepted or emitted in one comparison projection.
pub const MAX_BRANCH_COMPARE_SIBLINGS: usize = 512;

/// Maximum ordered diff rows emitted in one comparison projection.
pub const MAX_BRANCH_COMPARE_DIFF_ROWS: usize = 4096;

const MAX_PREVIEW_CHARS: usize = 96;

/// Semantic polarity for one ordered line in a branch comparison diff.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BranchDiffRowKind {
    Unchanged,
    Added,
    Removed,
}

/// One ordered line projected by [`project_branch_compare`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BranchDiffRow {
    pub kind: BranchDiffRowKind,
    pub text: String,
}

/// One sibling branch root submitted for inline comparison projection.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BranchSiblingInput {
    pub id: String,
    pub role: String,
    pub model_id: String,
    pub content: String,
    pub created_at_ms: i64,
    pub descendant_count: u32,
    pub input_tokens: u64,
    pub output_tokens: u64,
}

/// Request payload for [`project_branch_compare`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BranchCompareRequest {
    pub parent_key: String,
    pub active_index: usize,
    pub compare_index: Option<usize>,
    pub siblings: Vec<BranchSiblingInput>,
}

/// Projected summary for one sibling branch at a fork point.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BranchSiblingSummary {
    pub id: String,
    pub index: usize,
    pub total: usize,
    pub role: String,
    pub model_id: String,
    pub preview: String,
    pub created_at_ms: i64,
    pub descendant_count: u32,
    pub token_count: u64,
    pub word_count: usize,
    pub is_active: bool,
    pub is_compared: bool,
}

/// Projected full-bleed branch comparison frame with ordered diff rows.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BranchCompareFrame {
    pub schema_version: u32,
    pub parent_key: String,
    pub active_index: usize,
    pub compare_index: usize,
    pub siblings: Vec<BranchSiblingSummary>,
    pub added_lines: usize,
    pub removed_lines: usize,
    pub unchanged_lines: usize,
    pub word_delta: i64,
    pub diff_rows: Vec<BranchDiffRow>,
}

/// Projects sibling branches at one fork point into a [`BranchCompareFrame`].
#[must_use]
pub fn project_branch_compare(req: &BranchCompareRequest) -> BranchCompareFrame {
    let total = req.siblings.len().min(MAX_BRANCH_COMPARE_SIBLINGS);
    if total == 0 {
        return BranchCompareFrame {
            schema_version: BRANCH_COMPARE_SCHEMA_VERSION,
            parent_key: req.parent_key.clone(),
            active_index: 0,
            compare_index: 0,
            siblings: Vec::new(),
            added_lines: 0,
            removed_lines: 0,
            unchanged_lines: 0,
            word_delta: 0,
            diff_rows: Vec::new(),
        };
    }

    let bounded_siblings = req.siblings.get(..total).unwrap_or(&req.siblings);
    let active_index = req.active_index.min(total - 1);
    let compare_index = resolve_compare_index(active_index, req.compare_index, total);

    let siblings: Vec<BranchSiblingSummary> = bounded_siblings
        .iter()
        .enumerate()
        .map(|(index, sibling)| BranchSiblingSummary {
            id: sibling.id.clone(),
            index,
            total,
            role: sibling.role.clone(),
            model_id: sibling.model_id.clone(),
            preview: compact_preview(&sibling.content, MAX_PREVIEW_CHARS),
            created_at_ms: sibling.created_at_ms,
            descendant_count: sibling.descendant_count.max(1),
            token_count: sibling.input_tokens.saturating_add(sibling.output_tokens),
            word_count: count_words(&sibling.content),
            is_active: index == active_index,
            is_compared: index == compare_index && index != active_index,
        })
        .collect();

    let (diff_rows, added_lines, removed_lines, unchanged_lines, word_delta) = match (
        bounded_siblings.get(active_index),
        bounded_siblings.get(compare_index),
    ) {
        (Some(active), Some(other)) if active_index != compare_index => {
            let (rows, added, removed, unchanged) =
                compute_ordered_line_diff(&active.content, &other.content);
            let active_words = i64::try_from(count_words(&active.content)).unwrap_or(i64::MAX);
            let other_words = i64::try_from(count_words(&other.content)).unwrap_or(i64::MAX);
            (
                rows,
                added,
                removed,
                unchanged,
                other_words.saturating_sub(active_words),
            )
        }
        _ => (Vec::new(), 0, 0, 0, 0),
    };

    BranchCompareFrame {
        schema_version: BRANCH_COMPARE_SCHEMA_VERSION,
        parent_key: req.parent_key.clone(),
        active_index,
        compare_index,
        siblings,
        added_lines,
        removed_lines,
        unchanged_lines,
        word_delta,
        diff_rows,
    }
}

fn resolve_compare_index(active_index: usize, requested: Option<usize>, total: usize) -> usize {
    if total <= 1 {
        return 0;
    }
    if let Some(idx) = requested
        && idx < total
        && idx != active_index
    {
        return idx;
    }
    if active_index > 0 {
        active_index - 1
    } else {
        1
    }
}

fn count_words(text: &str) -> usize {
    text.split_whitespace().count()
}

fn compact_preview(content: &str, max_chars: usize) -> String {
    let mut out = String::new();
    let mut count = 0usize;
    let mut prev_space = true;
    for ch in content.chars() {
        let mapped = if ch.is_whitespace() { ' ' } else { ch };
        if mapped == ' ' {
            if prev_space {
                continue;
            }
            prev_space = true;
        } else {
            prev_space = false;
        }
        if count >= max_chars {
            out = out.trim_end().to_owned();
            out.push('…');
            return out;
        }
        out.push(mapped);
        count += 1;
    }
    out.trim_end().to_owned()
}
