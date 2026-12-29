//! Android emulator performance budget doc-sync checks.

use std::path::Path;

use crate::Finding;
use crate::io_util::read_string_opt;

use super::{CI_DOC_REL, PERF_BUDGET_DOC_SYNC_RULE, contains_token, find_token};

const ANDROID_PERF_SH_REL: &str = ".github/scripts/run-android-emulator-perf.sh";

pub(super) fn check_android_perf_doc_sync(
    repo_root: &Path,
    clauses: &[(usize, String)],
    findings: &mut Vec<Finding>,
) {
    let Some(script_text) = read_string_opt(&repo_root.join(ANDROID_PERF_SH_REL)) else {
        return;
    };

    let delta_ms = parse_required_shell_default(
        &script_text,
        "ANDROID_COLOREDBOX_DELTA_HARD_FAIL_MS",
        findings,
    );
    let pss_budget =
        parse_required_shell_default(&script_text, "ANDROID_IDLE_PSS_BUDGET_MIB", findings);
    let pss_hard_fail =
        parse_required_shell_default(&script_text, "ANDROID_IDLE_PSS_HARD_FAIL_MIB", findings);

    if let Some(delta) = delta_ms {
        check_android_delta_clauses(clauses, delta, findings);
    }
    if let (Some(budget), Some(hard_fail)) = (pss_budget, pss_hard_fail) {
        check_android_pss_clauses(clauses, budget, hard_fail, findings);
    }
}

fn parse_required_shell_default(
    script_text: &str,
    env_var: &str,
    findings: &mut Vec<Finding>,
) -> Option<u64> {
    if let Some(val) = parse_shell_default_u64(script_text, env_var) {
        return Some(val);
    }
    findings.push(Finding::error(
        ANDROID_PERF_SH_REL,
        1,
        PERF_BUDGET_DOC_SYNC_RULE,
        format!(
            "Unable to parse default integer value for `{env_var}` in `{ANDROID_PERF_SH_REL}`."
        ),
        format!(
            "Keep `${{{env_var}:-<integer>}}` defined in `{ANDROID_PERF_SH_REL}` so `perf-budget-doc-sync` can verify `{CI_DOC_REL}`."
        ),
    ));
    None
}

fn parse_shell_default_u64(script_text: &str, env_var: &str) -> Option<u64> {
    let marker = format!("${{{env_var}:-");
    for line in script_text.lines() {
        let trimmed = line.trim_start();
        if trimmed.starts_with('#') {
            continue;
        }
        let Some(pos) = trimmed.find(&marker) else {
            continue;
        };
        let rest = trimmed.get(pos + marker.len()..)?;
        let raw = rest.split('}').next()?;
        if let Ok(val) = raw.parse::<u64>() {
            return Some(val);
        }
    }
    None
}

fn check_android_delta_clauses(
    clauses: &[(usize, String)],
    delta_ms: u64,
    findings: &mut Vec<Finding>,
) {
    let expected = format!("coloredbox_delta_hard_fail_ms = {delta_ms}");
    let mut found_any = false;
    let mut mismatched_line: Option<usize> = None;

    for (line_no, clause) in clauses {
        if !contains_token(clause, "coloredbox_delta_hard_fail_ms") {
            continue;
        }
        found_any = true;
        if !contains_token(clause, &expected) {
            mismatched_line.get_or_insert(*line_no);
        }
    }

    if !found_any || mismatched_line.is_some() {
        findings.push(Finding::error(
            CI_DOC_REL,
            mismatched_line.unwrap_or(1),
            PERF_BUDGET_DOC_SYNC_RULE,
            format!(
                "`{CI_DOC_REL}` does not match `{expected}` from `{ANDROID_PERF_SH_REL}`."
            ),
            format!(
                "Update `coloredbox_delta_hard_fail_ms` in `{CI_DOC_REL}` to `{expected}` to match `{ANDROID_PERF_SH_REL}`."
            ),
        ));
    }
}

fn check_android_pss_clauses(
    clauses: &[(usize, String)],
    budget_mib: u64,
    hard_fail_mib: u64,
    findings: &mut Vec<Finding>,
) {
    let expected_hard_fail = format!("idle_pss_hard_fail_mib = {hard_fail_mib}");
    let expected_budget = format!("{budget_mib} MiB budget");
    let mut found_any = false;
    let mut mismatched_line: Option<usize> = None;

    for (line_no, clause) in clauses {
        let Some(pos) = find_token(clause, "idle_pss_hard_fail_mib") else {
            continue;
        };
        found_any = true;
        let tail = clause.get(pos..).unwrap_or("");
        let scope = tail.split(')').next().unwrap_or(tail);
        if !contains_token(scope, &expected_hard_fail) || !contains_token(scope, &expected_budget) {
            mismatched_line.get_or_insert(*line_no);
        }
    }

    if !found_any || mismatched_line.is_some() {
        findings.push(Finding::error(
            CI_DOC_REL,
            mismatched_line.unwrap_or(1),
            PERF_BUDGET_DOC_SYNC_RULE,
            format!(
                "`{CI_DOC_REL}` does not match Android idle PSS thresholds (`{expected_hard_fail}`, `{expected_budget}`) from `{ANDROID_PERF_SH_REL}`."
            ),
            format!(
                "Update Android idle PSS thresholds in `{CI_DOC_REL}` to `{expected_hard_fail}` and `{expected_budget}` to match `{ANDROID_PERF_SH_REL}`."
            ),
        ));
    }
}
