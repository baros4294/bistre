//! Pure-Rust inline DAG branch-comparison projection for the Living Folio.
//!
//! Computes deterministic sibling metadata, default compare-target selection,
//! concise single-line previews, and line/word delta statistics between the
//! active branch and a compared sibling without any storage or UI dependencies.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

/// Schema version for [`BranchCompareFrame`] wire payloads.
pub const BRANCH_COMPARE_SCHEMA_VERSION: u32 = 1;

const MAX_PREVIEW_CHARS: usize = 96;

/// One sibling branch root submitted for inline comparison projection.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BranchSiblingInput {
    pub id: String,
    #[serde(default)]
    pub role: String,
    #[serde(default)]
    pub model_id: String,
    #[serde(default)]
    pub content: String,
    #[serde(default)]
    pub created_at_ms: i64,
    #[serde(default)]
    pub descendant_count: u32,
    #[serde(default)]
    pub input_tokens: u64,
    #[serde(default)]
    pub output_tokens: u64,
}

/// Request payload for [`project_branch_compare`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BranchCompareRequest {
    pub parent_key: String,
    #[serde(default)]
    pub active_index: usize,
    #[serde(default)]
    pub compare_index: Option<usize>,
    #[serde(default)]
    pub siblings: Vec<BranchSiblingInput>,
}

/// Projected summary for one sibling branch at a fork point.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BranchSiblingSummary {
    pub id: String,
    pub index: usize,
    pub total: usize,
    pub role: String,
    pub model_id: String,
    pub preview: String,
    pub descendant_count: u32,
    pub token_count: u64,
    pub word_count: usize,
    pub is_active: bool,
    pub is_compared: bool,
}

/// Projected inline side-by-side branch comparison frame.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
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
}

/// Projects sibling branches at one fork point into a [`BranchCompareFrame`].
#[must_use]
pub fn project_branch_compare(req: &BranchCompareRequest) -> BranchCompareFrame {
    let total = req.siblings.len();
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
        };
    }

    let active_index = req.active_index.min(total - 1);
    let compare_index = resolve_compare_index(active_index, req.compare_index, total);

    let siblings: Vec<BranchSiblingSummary> = req
        .siblings
        .iter()
        .enumerate()
        .map(|(index, sibling)| BranchSiblingSummary {
            id: sibling.id.clone(),
            index,
            total,
            role: sibling.role.clone(),
            model_id: sibling.model_id.clone(),
            preview: compact_preview(&sibling.content, MAX_PREVIEW_CHARS),
            descendant_count: sibling.descendant_count.max(1),
            token_count: sibling.input_tokens.saturating_add(sibling.output_tokens),
            word_count: count_words(&sibling.content),
            is_active: index == active_index,
            is_compared: index == compare_index && index != active_index,
        })
        .collect();

    let (added_lines, removed_lines, unchanged_lines, word_delta) = match (
        req.siblings.get(active_index),
        req.siblings.get(compare_index),
    ) {
        (Some(active), Some(other)) if active_index != compare_index => {
            let (added, removed, unchanged) = compute_line_delta(&active.content, &other.content);
            let active_words = i64::try_from(count_words(&active.content)).unwrap_or(0);
            let other_words = i64::try_from(count_words(&other.content)).unwrap_or(0);
            (added, removed, unchanged, other_words - active_words)
        }
        _ => (0, 0, 0, 0),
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

/// Computes multiset line-level additions, removals, and unchanged lines from `base` to `other`.
fn compute_line_delta(base: &str, other: &str) -> (usize, usize, usize) {
    let mut base_counts: BTreeMap<&str, usize> = BTreeMap::new();
    let mut base_total = 0usize;
    for line in base.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        base_total += 1;
        *base_counts.entry(trimmed).or_insert(0) += 1;
    }

    let mut unchanged = 0usize;
    let mut added = 0usize;
    for line in other.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        if let Some(remaining) = base_counts.get_mut(trimmed)
            && *remaining > 0
        {
            *remaining -= 1;
            unchanged += 1;
        } else {
            added += 1;
        }
    }
    let removed = base_total.saturating_sub(unchanged);
    (added, removed, unchanged)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sibling(id: &str, model: &str, content: &str, turns: u32) -> BranchSiblingInput {
        BranchSiblingInput {
            id: id.to_owned(),
            role: "assistant".to_owned(),
            model_id: model.to_owned(),
            content: content.to_owned(),
            created_at_ms: 1000,
            descendant_count: turns,
            input_tokens: 100,
            output_tokens: 50,
        }
    }

    #[test]
    fn projects_default_compare_index_and_line_deltas() {
        let req = BranchCompareRequest {
            parent_key: "u1".to_owned(),
            active_index: 1,
            compare_index: None,
            siblings: vec![
                sibling("a1", "test-model-a", "Line one\nLine two\n", 2),
                sibling("a2", "test-model-b", "Line one\nLine three\nLine four\n", 4),
            ],
        };
        let frame = project_branch_compare(&req);
        assert_eq!(frame.schema_version, BRANCH_COMPARE_SCHEMA_VERSION);
        assert_eq!(frame.active_index, 1);
        assert_eq!(frame.compare_index, 0);
        assert_eq!(frame.siblings.len(), 2);
        assert_eq!(frame.unchanged_lines, 1);
        assert_eq!(frame.added_lines, 1);
        assert_eq!(frame.removed_lines, 2);
        assert_eq!(frame.word_delta, -2);
    }

    #[test]
    fn respects_explicit_compare_index_and_truncates_unicode_preview() {
        let long_arabic = "مرحبا بالعالم ".repeat(20);
        let req = BranchCompareRequest {
            parent_key: "u2".to_owned(),
            active_index: 0,
            compare_index: Some(2),
            siblings: vec![
                sibling("b1", "m1", "Short", 1),
                sibling("b2", "m2", "Middle", 2),
                sibling("b3", "m3", &long_arabic, 3),
            ],
        };
        let frame = project_branch_compare(&req);
        assert_eq!(frame.active_index, 0);
        assert_eq!(frame.compare_index, 2);
        let third = frame.siblings.get(2);
        assert!(third.is_some_and(|s| s.is_compared && s.preview.ends_with('…')));
    }
}
