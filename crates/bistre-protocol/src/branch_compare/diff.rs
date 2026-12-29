//! Bounded LCS line-level diff engine for inline DAG branch comparison.

use super::{BranchDiffRow, BranchDiffRowKind, MAX_BRANCH_COMPARE_DIFF_ROWS};

const MAX_LCS_CELLS: usize = 120_000;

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
    if base_len == 0 || other_len == 0 || base_len.saturating_mul(other_len) > MAX_LCS_CELLS {
        for (line, &in_fence) in base.iter().zip(base_fence.iter()) {
            push_diff_row(rows, BranchDiffRowKind::Removed, line, in_fence);
        }
        for (line, &in_fence) in other.iter().zip(other_fence.iter()) {
            push_diff_row(rows, BranchDiffRowKind::Added, line, in_fence);
        }
        return;
    }

    let cols = other_len.saturating_add(1);
    let dp_cells = base_len.saturating_add(1).saturating_mul(cols);
    let mut dp = vec![0u32; dp_cells];
    for row in (0..base_len).rev() {
        let base_line = base.get(row).copied().unwrap_or_default();
        for col in (0..other_len).rev() {
            let other_line = other.get(col).copied().unwrap_or_default();
            let val = if base_line == other_line {
                dp.get((row + 1) * cols + (col + 1))
                    .copied()
                    .unwrap_or(0)
                    .saturating_add(1)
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
pub(super) fn compute_ordered_line_diff(
    base: &str,
    other: &str,
) -> (Vec<BranchDiffRow>, usize, usize, usize) {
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
