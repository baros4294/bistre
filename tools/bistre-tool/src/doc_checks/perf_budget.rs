//! Static sync guard between `docs/CI_AND_RELEASE.md` and desktop release performance
//! budget constants in `tools/bistre-tool/src/perf/report.rs`.

use std::path::Path;

use crate::Finding;
use crate::io_util::read_string_opt;
use crate::perf::{
    DESKTOP_CHAT_READY_BUDGET_MS, DESKTOP_CHAT_READY_HARD_FAIL_MS, DESKTOP_FIRST_FRAME_BUDGET_MS,
    DESKTOP_FIRST_FRAME_HARD_FAIL_MS, LINUX_IDLE_PRIVATE_BUDGET_MIB,
    LINUX_IDLE_PRIVATE_HARD_FAIL_MIB, WINDOWS_IDLE_PRIVATE_BUDGET_MIB,
    WINDOWS_IDLE_PRIVATE_HARD_FAIL_MIB, WINDOWS_IDLE_RSS_BUDGET_MIB,
    WINDOWS_IDLE_RSS_HARD_FAIL_MIB,
};

const PERF_BUDGET_DOC_SYNC_RULE: &str = "perf-budget-doc-sync";
const CI_DOC_REL: &str = "docs/CI_AND_RELEASE.md";
const REPORT_RS_REL: &str = "tools/bistre-tool/src/perf/report.rs";

/// Verifies `docs/CI_AND_RELEASE.md` documents the exact desktop release startup and
/// idle memory budgets defined in `tools/bistre-tool/src/perf/report.rs`.
pub fn check_perf_budget_doc_sync(repo_root: &Path, findings: &mut Vec<Finding>) {
    let Some(doc_text) = read_string_opt(&repo_root.join(CI_DOC_REL)) else {
        return;
    };

    let clauses = collect_clauses(&doc_text);

    check_boot_metric(
        &clauses,
        "desktop_first_frame_ms",
        DESKTOP_FIRST_FRAME_BUDGET_MS,
        DESKTOP_FIRST_FRAME_HARD_FAIL_MS,
        findings,
    );
    check_boot_metric(
        &clauses,
        "desktop_chat_ready_ms",
        DESKTOP_CHAT_READY_BUDGET_MS,
        DESKTOP_CHAT_READY_HARD_FAIL_MS,
        findings,
    );
    check_memory_metric(
        &clauses,
        "Linux",
        "desktop_idle_private_mib",
        LINUX_IDLE_PRIVATE_BUDGET_MIB,
        LINUX_IDLE_PRIVATE_HARD_FAIL_MIB,
        findings,
    );
    check_memory_metric(
        &clauses,
        "Windows",
        "desktop_idle_rss_mib",
        WINDOWS_IDLE_RSS_BUDGET_MIB,
        WINDOWS_IDLE_RSS_HARD_FAIL_MIB,
        findings,
    );
    check_memory_metric(
        &clauses,
        "Windows",
        "desktop_idle_private_mib",
        WINDOWS_IDLE_PRIVATE_BUDGET_MIB,
        WINDOWS_IDLE_PRIVATE_HARD_FAIL_MIB,
        findings,
    );
}

fn collect_clauses(doc_text: &str) -> Vec<(usize, String)> {
    let mut clauses = Vec::new();
    for (idx, line) in doc_text.lines().enumerate() {
        let line_no = idx + 1;
        let plain = line.replace('`', "");
        for part in plain.split(';') {
            clauses.push((line_no, part.to_owned()));
        }
    }
    clauses
}

fn check_boot_metric(
    clauses: &[(usize, String)],
    metric: &str,
    budget_ms: u64,
    hard_fail_ms: u64,
    findings: &mut Vec<Finding>,
) {
    let expected_budget = format!("{budget_ms} ms budget");
    let expected_hard_fail = format!("{hard_fail_ms} ms hard-fail");

    let mut matched_line: Option<usize> = None;
    for (line_no, clause) in clauses {
        let Some(pos) = find_token(clause, metric) else {
            continue;
        };
        let tail = clause.get(pos..).unwrap_or("");
        let scope = tail.split(')').next().unwrap_or(tail);
        if contains_token(scope, &expected_budget) && contains_token(scope, &expected_hard_fail) {
            return;
        }
        matched_line.get_or_insert(*line_no);
    }

    findings.push(Finding::error(
        CI_DOC_REL,
        matched_line.unwrap_or(1),
        PERF_BUDGET_DOC_SYNC_RULE,
        format!(
            "`{CI_DOC_REL}` does not match `{metric}` thresholds (`{budget_ms} ms` budget, `{hard_fail_ms} ms` hard-fail) from `{REPORT_RS_REL}`."
        ),
        format!(
            "Update `{metric}` in `{CI_DOC_REL}` to `{budget_ms} ms` budget and `{hard_fail_ms} ms` hard-fail to match `{REPORT_RS_REL}`."
        ),
    ));
}

fn check_memory_metric(
    clauses: &[(usize, String)],
    platform: &str,
    metric: &str,
    budget_mib: u64,
    hard_fail_mib: u64,
    findings: &mut Vec<Finding>,
) {
    let expected_pair = format!("{budget_mib}/{hard_fail_mib} MiB");

    let mut matched_line: Option<usize> = None;
    for (line_no, clause) in clauses {
        if !contains_token(clause, platform) {
            continue;
        }
        let Some(pos) = find_token(clause, metric) else {
            continue;
        };
        let after_metric = clause.get(pos + metric.len()..).unwrap_or("");
        let scope = after_metric
            .find("desktop_idle_")
            .and_then(|next| after_metric.get(..next))
            .unwrap_or(after_metric);
        if contains_token(scope, &expected_pair) {
            return;
        }
        matched_line.get_or_insert(*line_no);
    }

    findings.push(Finding::error(
        CI_DOC_REL,
        matched_line.unwrap_or(1),
        PERF_BUDGET_DOC_SYNC_RULE,
        format!(
            "`{CI_DOC_REL}` does not match {platform} `{metric}` thresholds (`{expected_pair}`) from `{REPORT_RS_REL}`."
        ),
        format!(
            "Update {platform} `{metric}` in `{CI_DOC_REL}` to `{expected_pair}` to match `{REPORT_RS_REL}`."
        ),
    ));
}

fn contains_token(haystack: &str, needle: &str) -> bool {
    find_token(haystack, needle).is_some()
}

fn find_token(haystack: &str, needle: &str) -> Option<usize> {
    if needle.is_empty() {
        return None;
    }
    let bytes = haystack.as_bytes();
    let mut offset = 0usize;
    while let Some(pos) = haystack.get(offset..).and_then(|s| s.find(needle)) {
        let start = offset + pos;
        let end = start + needle.len();
        let left_ok = start
            .checked_sub(1)
            .and_then(|i| bytes.get(i))
            .is_none_or(|b| !is_token_byte(*b));
        let right_ok = bytes.get(end).is_none_or(|b| !is_token_byte(*b));
        if left_ok && right_ok {
            return Some(start);
        }
        offset = start + 1;
    }
    None
}

fn is_token_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'/')
}
