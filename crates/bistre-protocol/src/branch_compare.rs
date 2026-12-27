//! Pure-Rust inline DAG branch-comparison projection for the Living Folio.
//!
//! Computes deterministic sibling metadata, default compare-target selection,
//! concise single-line previews, and ordered line/word diff rows between two
//! sibling branches without any storage or UI dependencies.

/// Schema version for [`BranchCompareFrame`] wire payloads.
pub const BRANCH_COMPARE_SCHEMA_VERSION: u32 = 2;

/// Maximum sibling branches accepted or emitted in one comparison projection.
pub const MAX_BRANCH_COMPARE_SIBLINGS: usize = 512;

/// Maximum ordered diff rows emitted in one comparison projection.
pub const MAX_BRANCH_COMPARE_DIFF_ROWS: usize = 4096;

const MAX_PREVIEW_CHARS: usize = 96;
const MAX_LCS_CELLS: usize = 120_000;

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
            let active_words = i64::try_from(count_words(&active.content)).unwrap_or(0);
            let other_words = i64::try_from(count_words(&other.content)).unwrap_or(0);
            (rows, added, removed, unchanged, other_words - active_words)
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

fn fence_membership(lines: &[&str]) -> Vec<bool> {
    let mut in_fence = false;
    let mut flags = Vec::with_capacity(lines.len());
    for line in lines {
        let starts_fence = line.trim_start().starts_with("```");
        if starts_fence {
            flags.push(true);
            in_fence = !in_fence;
        } else {
            flags.push(in_fence);
        }
    }
    flags
}

fn push_diff_row(
    rows: &mut Vec<BranchDiffRow>,
    kind: BranchDiffRowKind,
    text: &str,
    in_fence: bool,
) {
    if rows.len() >= MAX_BRANCH_COMPARE_DIFF_ROWS {
        return;
    }
    if kind != BranchDiffRowKind::Unchanged && !in_fence && text.trim().is_empty() {
        return;
    }
    rows.push(BranchDiffRow {
        kind,
        text: text.to_owned(),
    });
}

fn emit_lcs_middle(
    rows: &mut Vec<BranchDiffRow>,
    base: &[&str],
    base_fence: &[bool],
    other: &[&str],
    other_fence: &[bool],
) {
    let base_len = base.len();
    let other_len = other.len();
    if base_len.saturating_mul(other_len) > MAX_LCS_CELLS {
        for (line, &in_fence) in base.iter().zip(base_fence.iter()) {
            push_diff_row(rows, BranchDiffRowKind::Removed, line, in_fence);
        }
        for (line, &in_fence) in other.iter().zip(other_fence.iter()) {
            push_diff_row(rows, BranchDiffRowKind::Added, line, in_fence);
        }
        return;
    }

    let cols = other_len + 1;
    let mut dp = vec![0u32; (base_len + 1) * cols];
    for row in (0..base_len).rev() {
        let base_line = base.get(row).copied().unwrap_or_default();
        for col in (0..other_len).rev() {
            let other_line = other.get(col).copied().unwrap_or_default();
            let val = if base_line == other_line {
                dp.get((row + 1) * cols + (col + 1)).copied().unwrap_or(0) + 1
            } else {
                let down = dp.get((row + 1) * cols + col).copied().unwrap_or(0);
                let right = dp.get(row * cols + (col + 1)).copied().unwrap_or(0);
                down.max(right)
            };
            if let Some(cell) = dp.get_mut(row * cols + col) {
                *cell = val;
            }
        }
    }

    let mut base_idx = 0usize;
    let mut other_idx = 0usize;
    while base_idx < base_len && other_idx < other_len {
        let base_line = base.get(base_idx).copied().unwrap_or_default();
        let other_line = other.get(other_idx).copied().unwrap_or_default();
        let base_in_fence = base_fence.get(base_idx).copied().unwrap_or(false);
        let other_in_fence = other_fence.get(other_idx).copied().unwrap_or(false);
        let down = dp
            .get((base_idx + 1) * cols + other_idx)
            .copied()
            .unwrap_or(0);
        let right = dp
            .get(base_idx * cols + (other_idx + 1))
            .copied()
            .unwrap_or(0);
        if base_line == other_line {
            push_diff_row(rows, BranchDiffRowKind::Unchanged, base_line, base_in_fence);
            base_idx += 1;
            other_idx += 1;
        } else if down >= right {
            push_diff_row(rows, BranchDiffRowKind::Removed, base_line, base_in_fence);
            base_idx += 1;
        } else {
            push_diff_row(rows, BranchDiffRowKind::Added, other_line, other_in_fence);
            other_idx += 1;
        }
    }
    for (line, &in_fence) in base.iter().zip(base_fence.iter()).skip(base_idx) {
        push_diff_row(rows, BranchDiffRowKind::Removed, line, in_fence);
    }
    for (line, &in_fence) in other.iter().zip(other_fence.iter()).skip(other_idx) {
        push_diff_row(rows, BranchDiffRowKind::Added, line, in_fence);
    }
}

/// Computes ordered line-level diff rows and exact 1-to-1 counts from `base` to `other`.
fn compute_ordered_line_diff(base: &str, other: &str) -> (Vec<BranchDiffRow>, usize, usize, usize) {
    let max_side = MAX_BRANCH_COMPARE_DIFF_ROWS / 2;
    let base_lines: Vec<&str> = base.lines().take(max_side).collect();
    let other_lines: Vec<&str> = other.lines().take(max_side).collect();
    let base_fence = fence_membership(&base_lines);
    let other_fence = fence_membership(&other_lines);

    let prefix = base_lines
        .iter()
        .zip(other_lines.iter())
        .take_while(|(a, b)| a == b)
        .count();

    let remaining = base_lines
        .len()
        .min(other_lines.len())
        .saturating_sub(prefix);
    let suffix = base_lines
        .iter()
        .rev()
        .zip(other_lines.iter().rev())
        .take(remaining)
        .take_while(|(a, b)| a == b)
        .count();

    let mut rows = Vec::with_capacity(base_lines.len().max(other_lines.len()));
    for (line, &in_fence) in base_lines.iter().zip(base_fence.iter()).take(prefix) {
        push_diff_row(&mut rows, BranchDiffRowKind::Unchanged, line, in_fence);
    }

    let base_mid_end = base_lines.len().saturating_sub(suffix);
    let other_mid_end = other_lines.len().saturating_sub(suffix);
    if let (Some(b_mid), Some(bf_mid), Some(o_mid), Some(of_mid)) = (
        base_lines.get(prefix..base_mid_end),
        base_fence.get(prefix..base_mid_end),
        other_lines.get(prefix..other_mid_end),
        other_fence.get(prefix..other_mid_end),
    ) {
        emit_lcs_middle(&mut rows, b_mid, bf_mid, o_mid, of_mid);
    }

    for (line, &in_fence) in base_lines.iter().zip(base_fence.iter()).skip(base_mid_end) {
        push_diff_row(&mut rows, BranchDiffRowKind::Unchanged, line, in_fence);
    }

    let mut added = 0usize;
    let mut removed = 0usize;
    let mut unchanged = 0usize;
    for row in &rows {
        match row.kind {
            BranchDiffRowKind::Added => added += 1,
            BranchDiffRowKind::Removed => removed += 1,
            BranchDiffRowKind::Unchanged => unchanged += 1,
        }
    }
    (rows, added, removed, unchanged)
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
            created_at_ms: 1_700_000_001_000,
            descendant_count: turns,
            input_tokens: 100,
            output_tokens: 50,
        }
    }

    #[test]
    fn projects_default_compare_index_and_ordered_diff_rows() {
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
        assert_eq!(
            frame.siblings.first().map(|s| s.created_at_ms),
            Some(1_700_000_001_000)
        );
        assert_eq!(frame.unchanged_lines, 1);
        assert_eq!(frame.added_lines, 1);
        assert_eq!(frame.removed_lines, 2);
        assert_eq!(frame.word_delta, -2);
        assert_eq!(
            frame.diff_rows,
            vec![
                BranchDiffRow {
                    kind: BranchDiffRowKind::Unchanged,
                    text: "Line one".to_owned(),
                },
                BranchDiffRow {
                    kind: BranchDiffRowKind::Removed,
                    text: "Line three".to_owned(),
                },
                BranchDiffRow {
                    kind: BranchDiffRowKind::Removed,
                    text: "Line four".to_owned(),
                },
                BranchDiffRow {
                    kind: BranchDiffRowKind::Added,
                    text: "Line two".to_owned(),
                },
            ]
        );
    }

    #[test]
    fn ordered_diff_detects_reordered_lines_and_matches_counts_one_to_one() {
        let req = BranchCompareRequest {
            parent_key: "u-order".to_owned(),
            active_index: 0,
            compare_index: Some(1),
            siblings: vec![
                sibling("o1", "m1", "Alpha\nBeta\nGamma\n", 1),
                sibling("o2", "m2", "Gamma\nAlpha\nBeta\n", 1),
            ],
        };
        let frame = project_branch_compare(&req);
        let added = frame
            .diff_rows
            .iter()
            .filter(|r| r.kind == BranchDiffRowKind::Added)
            .count();
        let removed = frame
            .diff_rows
            .iter()
            .filter(|r| r.kind == BranchDiffRowKind::Removed)
            .count();
        let unchanged = frame
            .diff_rows
            .iter()
            .filter(|r| r.kind == BranchDiffRowKind::Unchanged)
            .count();
        assert_eq!(frame.added_lines, added);
        assert_eq!(frame.removed_lines, removed);
        assert_eq!(frame.unchanged_lines, unchanged);
        assert_eq!(frame.added_lines, 1);
        assert_eq!(frame.removed_lines, 1);
        assert_eq!(frame.unchanged_lines, 2);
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

    #[test]
    fn supports_more_than_64_siblings_within_bounded_cap() {
        let siblings = (0..80)
            .map(|i| sibling(&format!("s{i}"), "test-model", &format!("Branch {i}"), 1))
            .collect();
        let req = BranchCompareRequest {
            parent_key: "u-many".to_owned(),
            active_index: 79,
            compare_index: Some(12),
            siblings,
        };
        let frame = project_branch_compare(&req);
        assert_eq!(frame.siblings.len(), 80);
        assert_eq!(frame.active_index, 79);
        assert_eq!(frame.compare_index, 12);
    }
}
