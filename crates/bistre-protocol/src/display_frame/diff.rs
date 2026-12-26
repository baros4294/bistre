//! Single-pass unified diff slicer and side-by-side split-diff pairer in Rust.

use super::{
    DISPLAY_FRAME_SCHEMA_VERSION, DiffDisplayFrame, DiffLine, DiffLineKind, DiffSummary,
    SplitDiffRow,
};

const HEADER_PREFIXES: [&str; 5] = ["@@", "+++", "---", "diff ", "index "];

fn is_diff_header(line: &str) -> bool {
    HEADER_PREFIXES.iter().any(|p| line.starts_with(p))
}

fn classify_diff_line(line: &str) -> DiffLineKind {
    if line.starts_with("@@") {
        DiffLineKind::Hunk
    } else if is_diff_header(line) {
        DiffLineKind::Header
    } else if line.starts_with('+') {
        DiffLineKind::Added
    } else if line.starts_with('-') {
        DiffLineKind::Removed
    } else {
        DiffLineKind::Context
    }
}

fn parse_hunk_new_span(line: &str) -> Option<(u32, u32)> {
    let rest = line.strip_prefix("@@ -")?;
    let (_, after_plus) = rest.split_once(" +")?;
    let (span_part, _) = after_plus.split_once(" @@")?;
    let (start_str, count_str) = match span_part.split_once(',') {
        Some((s, c)) => (s, Some(c)),
        None => (span_part, None),
    };
    let Ok(start) = start_str.parse::<u32>() else {
        return None;
    };
    let count = match count_str {
        Some(c) => match c.parse::<u32>() {
            Ok(v) => v,
            Err(_) => return None,
        },
        None => 1,
    };
    let end = if count <= 1 {
        start
    } else {
        start.saturating_add(count.saturating_sub(1))
    };
    Some((start, end))
}

fn format_line_range(min_start: Option<u32>, max_end: Option<u32>) -> Option<String> {
    let (start, end) = (min_start?, max_end?);
    if start == end {
        Some(format!("L{start}"))
    } else {
        Some(format!("L{start}-{end}"))
    }
}

fn flush_split_pair(
    removed: &mut Vec<String>,
    added: &mut Vec<String>,
    rows: &mut Vec<SplitDiffRow>,
) {
    let n = removed.len().max(added.len());
    for i in 0..n {
        let left = removed.get(i).cloned();
        let right = added.get(i).cloned();
        rows.push(SplitDiffRow {
            left_kind: if left.is_some() {
                DiffLineKind::Removed
            } else {
                DiffLineKind::Context
            },
            right_kind: if right.is_some() {
                DiffLineKind::Added
            } else {
                DiffLineKind::Context
            },
            left,
            right,
            is_header: false,
        });
    }
    removed.clear();
    added.clear();
}

/// Computes compact diff counts and new-file line range from unified `diff_text`.
#[must_use]
pub fn project_diff_summary(diff_text: &str) -> DiffSummary {
    let mut added: u32 = 0;
    let mut removed: u32 = 0;
    let mut min_start: Option<u32> = None;
    let mut max_end: Option<u32> = None;

    for line in diff_text.split('\n') {
        match classify_diff_line(line) {
            DiffLineKind::Added => added = added.saturating_add(1),
            DiffLineKind::Removed => removed = removed.saturating_add(1),
            DiffLineKind::Hunk => {
                if let Some((start, end)) = parse_hunk_new_span(line) {
                    min_start = Some(min_start.map_or(start, |cur| cur.min(start)));
                    max_end = Some(max_end.map_or(end, |cur| cur.max(end)));
                }
            }
            DiffLineKind::Header | DiffLineKind::Context | DiffLineKind::Unknown => {}
        }
    }

    DiffSummary {
        added,
        removed,
        line_range: format_line_range(min_start, max_end),
    }
}

/// Projects unified `diff_text` into classified unified lines, side-by-side split rows,
/// added/removed line counts, and hunk line range in a single pass.
#[must_use]
pub fn project_diff_frame(diff_text: &str) -> DiffDisplayFrame {
    let mut lines = Vec::new();
    let mut split_rows = Vec::new();
    let mut removed_run = Vec::new();
    let mut added_run = Vec::new();
    let mut added: u32 = 0;
    let mut removed: u32 = 0;
    let mut min_start: Option<u32> = None;
    let mut max_end: Option<u32> = None;

    for raw in diff_text.split('\n') {
        let kind = classify_diff_line(raw);
        let owned = raw.to_owned();
        lines.push(DiffLine {
            kind,
            text: owned.clone(),
        });

        match kind {
            DiffLineKind::Header | DiffLineKind::Hunk => {
                if kind == DiffLineKind::Hunk
                    && let Some((start, end)) = parse_hunk_new_span(raw)
                {
                    min_start = Some(min_start.map_or(start, |cur| cur.min(start)));
                    max_end = Some(max_end.map_or(end, |cur| cur.max(end)));
                }
                flush_split_pair(&mut removed_run, &mut added_run, &mut split_rows);
                split_rows.push(SplitDiffRow {
                    left: Some(owned),
                    right: None,
                    left_kind: kind,
                    right_kind: DiffLineKind::Context,
                    is_header: true,
                });
            }
            DiffLineKind::Removed => {
                removed = removed.saturating_add(1);
                if !added_run.is_empty() {
                    flush_split_pair(&mut removed_run, &mut added_run, &mut split_rows);
                }
                removed_run.push(owned);
            }
            DiffLineKind::Added => {
                added = added.saturating_add(1);
                added_run.push(owned);
            }
            DiffLineKind::Context | DiffLineKind::Unknown => {
                flush_split_pair(&mut removed_run, &mut added_run, &mut split_rows);
                split_rows.push(SplitDiffRow {
                    left: Some(owned.clone()),
                    right: Some(owned),
                    left_kind: DiffLineKind::Context,
                    right_kind: DiffLineKind::Context,
                    is_header: false,
                });
            }
        }
    }

    flush_split_pair(&mut removed_run, &mut added_run, &mut split_rows);

    DiffDisplayFrame {
        schema_version: DISPLAY_FRAME_SCHEMA_VERSION,
        added,
        removed,
        line_range: format_line_range(min_start, max_end),
        lines,
        split_rows,
    }
}
