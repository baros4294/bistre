//! Scanning `docs/CI_AND_RELEASE.md` `pull_request` sections for non-PR workflow jobs.

use std::collections::BTreeSet;

use super::CI_DOC_REL;
use crate::Finding;
use crate::doc_checks::extract_inline_code_spans;

pub(super) fn scan_ci_doc_pr_sections(
    doc_text: &str,
    non_pr_ids: &BTreeSet<String>,
    non_pr_names: &BTreeSet<String>,
    findings: &mut Vec<Finding>,
) {
    let mut in_fence = false;
    let mut in_pr_heading = false;
    let mut in_pr_item = false;

    for (idx, line) in doc_text.lines().enumerate() {
        let line_no = idx + 1;
        let trimmed = line.trim();
        if trimmed.starts_with("```") {
            in_fence = !in_fence;
            continue;
        }
        if in_fence {
            continue;
        }
        if trimmed.is_empty() {
            in_pr_item = false;
            continue;
        }
        if trimmed.starts_with('#') {
            in_pr_heading = is_pr_scope_label(trimmed.trim_start_matches('#'));
            in_pr_item = false;
            continue;
        }
        if let Some(item_body) = strip_list_marker(trimmed) {
            let label = item_body.split(':').next().unwrap_or(item_body);
            in_pr_item = is_pr_scope_label(label);
        } else if !line.starts_with([' ', '\t']) {
            in_pr_item = false;
        }

        if in_pr_heading || in_pr_item {
            check_pr_line(line_no, line, non_pr_ids, non_pr_names, findings);
        }
    }
}

fn strip_list_marker(trimmed: &str) -> Option<&str> {
    if let Some(rest) = trimmed
        .strip_prefix("- ")
        .or_else(|| trimmed.strip_prefix("* "))
    {
        return Some(rest);
    }
    let digits = trimmed.bytes().take_while(u8::is_ascii_digit).count();
    if digits > 0
        && let Some(after) = trimmed.get(digits..)
        && let Some(rest) = after.strip_prefix(". ")
    {
        return Some(rest);
    }
    None
}

fn is_pr_scope_label(label: &str) -> bool {
    let lower = label.to_ascii_lowercase();
    let mentions_pr = lower.contains("pull request") || lower.contains("pull_request");
    let mentions_other = lower.contains("push to")
        || lower.contains("nightly")
        || lower.contains("schedule")
        || lower.contains("release");
    mentions_pr && !mentions_other
}

fn check_pr_line(
    line_no: usize,
    line: &str,
    non_pr_ids: &BTreeSet<String>,
    non_pr_names: &BTreeSet<String>,
    findings: &mut Vec<Finding>,
) {
    let mut reported = BTreeSet::new();
    for span in extract_inline_code_spans(line) {
        if span.contains(['/', '.', ' ', '\t']) {
            continue;
        }
        if non_pr_ids.contains(span) && reported.insert(span.to_ascii_lowercase()) {
            findings.push(Finding::error(
                CI_DOC_REL,
                line_no,
                "workflow-doc-sync",
                format!("Non-PR workflow job `{span}` is listed in a `pull_request` section."),
                format!(
                    "Move `{span}` out of the `pull_request` tier into the `main`, nightly, or release tier in `{CI_DOC_REL}` (see `.github/workflows/`)."
                ),
            ));
        }
    }
    for name in non_pr_names {
        if contains_phrase_ci(line, name) && reported.insert(name.clone()) {
            findings.push(Finding::error(
                CI_DOC_REL,
                line_no,
                "workflow-doc-sync",
                format!("Non-PR workflow check `{name}` is listed in a `pull_request` section."),
                format!(
                    "Move `{name}` out of the `pull_request` tier into the `main`, nightly, or release tier in `{CI_DOC_REL}` (see `.github/workflows/`)."
                ),
            ));
        }
    }
}

pub(super) fn contains_phrase_ci(haystack: &str, needle_lower: &str) -> bool {
    if needle_lower.is_empty() {
        return false;
    }
    let lower = haystack.to_ascii_lowercase();
    let bytes = lower.as_bytes();
    let mut offset = 0usize;
    while let Some(pos) = lower.get(offset..).and_then(|s| s.find(needle_lower)) {
        let start = offset + pos;
        let end = start + needle_lower.len();
        let left_ok = start
            .checked_sub(1)
            .and_then(|i| bytes.get(i))
            .is_none_or(|b| !b.is_ascii_alphanumeric() && *b != b'_' && *b != b'-');
        let right_ok = bytes
            .get(end)
            .is_none_or(|b| !b.is_ascii_alphanumeric() && *b != b'_' && *b != b'-');
        if left_ok && right_ok {
            return true;
        }
        offset = start + 1;
    }
    false
}
