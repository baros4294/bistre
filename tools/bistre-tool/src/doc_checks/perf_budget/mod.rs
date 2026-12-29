//! Static sync guard between `docs/CI_AND_RELEASE.md` and desktop release/profile
//! performance, binary/bundle size, and Android emulator performance budgets.

mod android;

use std::path::Path;

use crate::Finding;
use crate::io_util::read_string_opt;
use crate::perf::{
    DAEMON_IDLE_PRIVATE_BUDGET_MIB, DAEMON_IDLE_PRIVATE_HARD_FAIL_MIB, DAEMON_IDLE_RSS_BUDGET_MIB,
    DAEMON_IDLE_RSS_HARD_FAIL_MIB, DART_VM_IDLE_HEAP_BUDGET_MIB, DART_VM_IDLE_HEAP_HARD_FAIL_MIB,
    DESKTOP_CHAT_READY_BUDGET_MS, DESKTOP_CHAT_READY_HARD_FAIL_MS, DESKTOP_FIRST_FRAME_BUDGET_MS,
    DESKTOP_FIRST_FRAME_HARD_FAIL_MS, LINUX_IDLE_PRIVATE_BUDGET_MIB,
    LINUX_IDLE_PRIVATE_HARD_FAIL_MIB, WINDOWS_IDLE_PRIVATE_BUDGET_MIB,
    WINDOWS_IDLE_PRIVATE_HARD_FAIL_MIB, WINDOWS_IDLE_RSS_BUDGET_MIB,
    WINDOWS_IDLE_RSS_HARD_FAIL_MIB,
};
use crate::size_check::{
    DESKTOP_APP_SO_BUDGET_BYTES, DESKTOP_APP_SO_HARD_FAIL_BYTES, DESKTOP_BUNDLE_BUDGET_BYTES,
    DESKTOP_BUNDLE_HARD_FAIL_BYTES, DESKTOP_DAEMON_BUDGET_BYTES, DESKTOP_DAEMON_HARD_FAIL_BYTES,
    DESKTOP_FFI_BUDGET_BYTES, DESKTOP_FFI_HARD_FAIL_BYTES,
};

pub(super) const PERF_BUDGET_DOC_SYNC_RULE: &str = "perf-budget-doc-sync";
pub(super) const CI_DOC_REL: &str = "docs/CI_AND_RELEASE.md";
const REPORT_RS_REL: &str = "tools/bistre-tool/src/perf/report.rs";
const SIZE_CHECK_RS_REL: &str = "tools/bistre-tool/src/size_check.rs";
const MIB: u64 = 1024 * 1024;

/// Verifies `docs/CI_AND_RELEASE.md` documents the exact desktop release startup,
/// idle memory, daemon idle memory, profile Dart VM idle heap, desktop binary/bundle
/// size, and Android emulator performance budgets.
pub fn check_perf_budget_doc_sync(repo_root: &Path, findings: &mut Vec<Finding>) {
    let Some(doc_text) = read_string_opt(&repo_root.join(CI_DOC_REL)) else {
        return;
    };

    let clauses = collect_clauses(&doc_text);

    for (metric, unit, budget, hard_fail) in [
        (
            "desktop_first_frame_ms",
            "ms",
            DESKTOP_FIRST_FRAME_BUDGET_MS,
            DESKTOP_FIRST_FRAME_HARD_FAIL_MS,
        ),
        (
            "desktop_chat_ready_ms",
            "ms",
            DESKTOP_CHAT_READY_BUDGET_MS,
            DESKTOP_CHAT_READY_HARD_FAIL_MS,
        ),
        (
            "dart_vm_idle_heap_mib",
            "MiB",
            DART_VM_IDLE_HEAP_BUDGET_MIB,
            DART_VM_IDLE_HEAP_HARD_FAIL_MIB,
        ),
    ] {
        check_threshold_metric(&clauses, metric, unit, budget, hard_fail, findings);
    }

    for (platform, metric, budget_mib, hard_fail_mib) in [
        (
            Some("Linux"),
            "desktop_idle_private_mib",
            LINUX_IDLE_PRIVATE_BUDGET_MIB,
            LINUX_IDLE_PRIVATE_HARD_FAIL_MIB,
        ),
        (
            Some("Windows"),
            "desktop_idle_rss_mib",
            WINDOWS_IDLE_RSS_BUDGET_MIB,
            WINDOWS_IDLE_RSS_HARD_FAIL_MIB,
        ),
        (
            Some("Windows"),
            "desktop_idle_private_mib",
            WINDOWS_IDLE_PRIVATE_BUDGET_MIB,
            WINDOWS_IDLE_PRIVATE_HARD_FAIL_MIB,
        ),
        (
            None,
            "daemon_idle_rss_mib",
            DAEMON_IDLE_RSS_BUDGET_MIB,
            DAEMON_IDLE_RSS_HARD_FAIL_MIB,
        ),
        (
            None,
            "daemon_idle_private_mib",
            DAEMON_IDLE_PRIVATE_BUDGET_MIB,
            DAEMON_IDLE_PRIVATE_HARD_FAIL_MIB,
        ),
    ] {
        check_memory_metric(
            &clauses,
            platform,
            metric,
            budget_mib,
            hard_fail_mib,
            findings,
        );
    }

    for (artifact, budget_bytes, hard_fail_bytes) in [
        (
            "bistre-daemon",
            DESKTOP_DAEMON_BUDGET_BYTES,
            DESKTOP_DAEMON_HARD_FAIL_BYTES,
        ),
        (
            "bistre-ffi",
            DESKTOP_FFI_BUDGET_BYTES,
            DESKTOP_FFI_HARD_FAIL_BYTES,
        ),
        (
            "app.so",
            DESKTOP_APP_SO_BUDGET_BYTES,
            DESKTOP_APP_SO_HARD_FAIL_BYTES,
        ),
        (
            "release bundle",
            DESKTOP_BUNDLE_BUDGET_BYTES,
            DESKTOP_BUNDLE_HARD_FAIL_BYTES,
        ),
    ] {
        check_size_metric(&clauses, artifact, budget_bytes, hard_fail_bytes, findings);
    }

    android::check_android_perf_doc_sync(repo_root, &clauses, findings);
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

fn check_threshold_metric(
    clauses: &[(usize, String)],
    metric: &str,
    unit: &str,
    budget: u64,
    hard_fail: u64,
    findings: &mut Vec<Finding>,
) {
    let expected_budget = format!("{budget} {unit} budget");
    let expected_hard_fail = format!("{hard_fail} {unit} hard-fail");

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
            "`{CI_DOC_REL}` does not match `{metric}` thresholds (`{budget} {unit}` budget, `{hard_fail} {unit}` hard-fail) from `{REPORT_RS_REL}`."
        ),
        format!(
            "Update `{metric}` in `{CI_DOC_REL}` to `{budget} {unit}` budget and `{hard_fail} {unit}` hard-fail to match `{REPORT_RS_REL}`."
        ),
    ));
}

fn check_memory_metric(
    clauses: &[(usize, String)],
    platform: Option<&str>,
    metric: &str,
    budget_mib: u64,
    hard_fail_mib: u64,
    findings: &mut Vec<Finding>,
) {
    let expected_pair = format!("{budget_mib}/{hard_fail_mib} MiB");

    let mut matched_line: Option<usize> = None;
    for (line_no, clause) in clauses {
        if let Some(plat) = platform
            && !contains_token(clause, plat)
        {
            continue;
        }
        let Some(pos) = find_token(clause, metric) else {
            continue;
        };
        let after_metric = clause.get(pos + metric.len()..).unwrap_or("");
        let scope_end = [
            after_metric.find("desktop_idle_"),
            after_metric.find("daemon_idle_"),
            after_metric.find(')'),
        ]
        .into_iter()
        .flatten()
        .min();
        let scope = scope_end
            .and_then(|end| after_metric.get(..end))
            .unwrap_or(after_metric);
        if contains_token(scope, &expected_pair) {
            return;
        }
        matched_line.get_or_insert(*line_no);
    }

    let subject = match platform {
        Some(plat) => format!("{plat} `{metric}`"),
        None => format!("`{metric}`"),
    };
    findings.push(Finding::error(
        CI_DOC_REL,
        matched_line.unwrap_or(1),
        PERF_BUDGET_DOC_SYNC_RULE,
        format!(
            "`{CI_DOC_REL}` does not match {subject} thresholds (`{expected_pair}`) from `{REPORT_RS_REL}`."
        ),
        format!(
            "Update {subject} in `{CI_DOC_REL}` to `{expected_pair}` to match `{REPORT_RS_REL}`."
        ),
    ));
}

fn check_size_metric(
    clauses: &[(usize, String)],
    artifact: &str,
    budget_bytes: u64,
    hard_fail_bytes: u64,
    findings: &mut Vec<Finding>,
) {
    let expected_pair = format_mib_pair(budget_bytes, hard_fail_bytes);
    let expected_entry = format!("{expected_pair} {artifact}");

    let mut matched_line: Option<usize> = None;
    for (line_no, clause) in clauses {
        if !contains_token(clause, "size-check") {
            continue;
        }
        if contains_token(clause, &expected_entry) {
            return;
        }
        matched_line.get_or_insert(*line_no);
    }

    findings.push(Finding::error(
        CI_DOC_REL,
        matched_line.unwrap_or(1),
        PERF_BUDGET_DOC_SYNC_RULE,
        format!(
            "`{CI_DOC_REL}` does not match `{artifact}` size budget (`{expected_pair}`) from `{SIZE_CHECK_RS_REL}`."
        ),
        format!(
            "Update `{artifact}` under `bistre-tool size-check` in `{CI_DOC_REL}` to `{expected_pair}` to match `{SIZE_CHECK_RS_REL}`."
        ),
    ));
}

fn format_mib_pair(budget_bytes: u64, hard_fail_bytes: u64) -> String {
    if budget_bytes.is_multiple_of(MIB) && hard_fail_bytes.is_multiple_of(MIB) {
        return format!("{}/{} MiB", budget_bytes / MIB, hard_fail_bytes / MIB);
    }
    format!(
        "{}/{} MiB",
        format_mib_tenths(budget_bytes),
        format_mib_tenths(hard_fail_bytes)
    )
}

fn format_mib_tenths(bytes: u64) -> String {
    let tenths = (u128::from(bytes) * 10 + u128::from(MIB / 2)) / u128::from(MIB);
    format!("{}.{}", tenths / 10, tenths % 10)
}

pub(super) fn contains_token(haystack: &str, needle: &str) -> bool {
    find_token(haystack, needle).is_some()
}

pub(super) fn find_token(haystack: &str, needle: &str) -> Option<usize> {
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
