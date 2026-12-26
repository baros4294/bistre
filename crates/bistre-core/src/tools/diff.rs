//! Minimal pure-Rust unified diff formatter (3 lines of context, bounded LCS).
//!
//! Replaces `imara-diff` (eliminating duplicate `hashbrown`/`foldhash` crate versions) while
//! preserving standard `@@ -a,b +c,d @@` unified diff output for workspace edit tools.

const CONTEXT_LINES: usize = 3;
/// Cap on the DP table cell count `(m + 1) * (n + 1)` for differing middle regions.
const MAX_DP_CELLS: usize = 250_000;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Op {
    Equal(usize, usize),
    Delete(usize),
    Insert(usize),
}

fn lcs_ops(old: &[&str], new: &[&str], prefix: usize) -> Vec<Op> {
    let (m, n) = (old.len(), new.len());
    if m.saturating_add(1).saturating_mul(n.saturating_add(1)) > MAX_DP_CELLS {
        let mut ops = Vec::with_capacity(m.saturating_add(n));
        for i in 0..m {
            ops.push(Op::Delete(prefix + i));
        }
        for j in 0..n {
            ops.push(Op::Insert(prefix + j));
        }
        return ops;
    }
    let cols = n + 1;
    let mut dp = vec![0_u32; (m + 1) * cols];
    for i in (0..m).rev() {
        let old_line = old.get(i).copied().unwrap_or("");
        for j in (0..n).rev() {
            let new_line = new.get(j).copied().unwrap_or("");
            let val = if old_line == new_line {
                dp.get((i + 1) * cols + j + 1)
                    .copied()
                    .unwrap_or(0)
                    .saturating_add(1)
            } else {
                let down = dp.get((i + 1) * cols + j).copied().unwrap_or(0);
                let right = dp.get(i * cols + j + 1).copied().unwrap_or(0);
                down.max(right)
            };
            if let Some(cell) = dp.get_mut(i * cols + j) {
                *cell = val;
            }
        }
    }
    let mut ops = Vec::with_capacity(m + n);
    let (mut i, mut j) = (0, 0);
    while i < m && j < n {
        if old.get(i) == new.get(j) {
            ops.push(Op::Equal(prefix + i, prefix + j));
            i += 1;
            j += 1;
        } else {
            let down = dp.get((i + 1) * cols + j).copied().unwrap_or(0);
            let right = dp.get(i * cols + j + 1).copied().unwrap_or(0);
            if down >= right {
                ops.push(Op::Delete(prefix + i));
                i += 1;
            } else {
                ops.push(Op::Insert(prefix + j));
                j += 1;
            }
        }
    }
    while i < m {
        ops.push(Op::Delete(prefix + i));
        i += 1;
    }
    while j < n {
        ops.push(Op::Insert(prefix + j));
        j += 1;
    }
    ops
}

fn collect_ops(old: &[&str], new: &[&str]) -> Vec<Op> {
    let mut prefix = 0;
    while prefix < old.len() && prefix < new.len() && old.get(prefix) == new.get(prefix) {
        prefix += 1;
    }
    let mut suffix = 0;
    while suffix < old.len().saturating_sub(prefix)
        && suffix < new.len().saturating_sub(prefix)
        && old.get(old.len() - 1 - suffix) == new.get(new.len() - 1 - suffix)
    {
        suffix += 1;
    }
    let old_mid = old
        .get(prefix..old.len().saturating_sub(suffix))
        .unwrap_or(&[]);
    let new_mid = new
        .get(prefix..new.len().saturating_sub(suffix))
        .unwrap_or(&[]);
    let mut ops = Vec::with_capacity(prefix + old_mid.len() + new_mid.len() + suffix);
    for i in 0..prefix {
        ops.push(Op::Equal(i, i));
    }
    ops.extend(lcs_ops(old_mid, new_mid, prefix));
    let old_tail = old.len().saturating_sub(suffix);
    let new_tail = new.len().saturating_sub(suffix);
    for k in 0..suffix {
        ops.push(Op::Equal(old_tail + k, new_tail + k));
    }
    ops
}

fn write_hunk(out: &mut String, old: &[&str], new: &[&str], slice: &[Op]) {
    let mut old_start: Option<usize> = None;
    let mut new_start: Option<usize> = None;
    let mut old_count = 0_usize;
    let mut new_count = 0_usize;
    for &op in slice {
        match op {
            Op::Equal(oi, ni) => {
                old_start.get_or_insert(oi + 1);
                new_start.get_or_insert(ni + 1);
                old_count += 1;
                new_count += 1;
            }
            Op::Delete(oi) => {
                old_start.get_or_insert(oi + 1);
                old_count += 1;
            }
            Op::Insert(ni) => {
                new_start.get_or_insert(ni + 1);
                new_count += 1;
            }
        }
    }
    let os = old_start.unwrap_or(0);
    let ns = new_start.unwrap_or(0);
    out.push_str("@@ -");
    out.push_str(&os.to_string());
    out.push(',');
    out.push_str(&old_count.to_string());
    out.push_str(" +");
    out.push_str(&ns.to_string());
    out.push(',');
    out.push_str(&new_count.to_string());
    out.push_str(" @@\n");
    for &op in slice {
        let (prefix, line) = match op {
            Op::Equal(oi, _) => (' ', old.get(oi).copied().unwrap_or("")),
            Op::Delete(oi) => ('-', old.get(oi).copied().unwrap_or("")),
            Op::Insert(ni) => ('+', new.get(ni).copied().unwrap_or("")),
        };
        out.push(prefix);
        out.push_str(line);
        out.push('\n');
    }
}

/// Computes a pure-Rust unified diff with 3 lines of context.
pub(crate) fn compute_unified_diff(before: &str, after: &str) -> String {
    if before == after {
        return String::new();
    }
    let old: Vec<&str> = before.lines().collect();
    let new: Vec<&str> = after.lines().collect();
    let ops = collect_ops(&old, &new);
    let mut ranges: Vec<(usize, usize)> = Vec::new();
    for (idx, op) in ops.iter().enumerate() {
        if !matches!(op, Op::Equal(_, _)) {
            let start = idx.saturating_sub(CONTEXT_LINES);
            let end = idx.saturating_add(CONTEXT_LINES + 1).min(ops.len());
            if let Some(last) = ranges.last_mut()
                && start <= last.1
            {
                last.1 = last.1.max(end);
            } else {
                ranges.push((start, end));
            }
        }
    }
    let mut out = String::new();
    for (start, end) in ranges {
        if let Some(slice) = ops.get(start..end) {
            write_hunk(&mut out, &old, &new, slice);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::compute_unified_diff;

    #[test]
    fn unified_diff_handles_equal_replace_and_split_hunks() {
        assert_eq!(compute_unified_diff("a\nb\n", "a\nb\n"), "");

        let replaced = compute_unified_diff("a\nb\nc\n", "a\nB\nc\n");
        assert!(replaced.contains("@@ -1,3 +1,3 @@\n"));
        assert!(replaced.contains(" a\n-b\n+B\n c\n"));

        let before = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n";
        let after = "1\nTWO\n3\n4\n5\n6\n7\n8\n9\n10\nELEVEN\n12\n";
        let multi = compute_unified_diff(before, after);
        assert_eq!(multi.matches("@@ -").count(), 2);
        assert!(multi.contains("-2\n+TWO\n"));
        assert!(multi.contains("-11\n+ELEVEN\n"));
    }
}
