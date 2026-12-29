//! Release trigger and desktop `--self-test` workflow gate guards.

use std::path::Path;

use super::CI_DOC_REL;
use crate::Finding;
use crate::asset_checks::clean_yaml_scalar;
use crate::io_util::read_string_opt;

const NO_SCHEDULED_RELEASE_RULE: &str = "no-scheduled-auto-release";
const DESKTOP_SELF_TEST_RULE: &str = "desktop-self-test-gate-sync";

const RELEASE_WORKFLOWS: &[&str] = &[
    ".github/workflows/release.yml",
    ".github/workflows/release-train.yml",
    ".github/workflows/release-tag.yml",
];

const CI_WORKFLOW_REL: &str = ".github/workflows/ci.yml";
const RELEASE_WORKFLOW_REL: &str = ".github/workflows/release.yml";

/// Verifies release workflows (`release.yml`, `release-train.yml`, `release-tag.yml`)
/// never define a `schedule:` or `cron:` trigger.
pub fn check_no_scheduled_auto_release(repo_root: &Path, findings: &mut Vec<Finding>) {
    for &wf_rel in RELEASE_WORKFLOWS {
        let Some(text) = read_string_opt(&repo_root.join(wf_rel)) else {
            continue;
        };
        scan_release_workflow_triggers(wf_rel, &text, findings);
    }
}

fn scan_release_workflow_triggers(wf_rel: &str, yaml: &str, findings: &mut Vec<Finding>) {
    let mut in_on = false;
    for (idx, raw) in yaml.lines().enumerate() {
        let line_no = idx + 1;
        let code = strip_yaml_comment(raw);
        let trimmed = code.trim();
        if trimmed.is_empty() {
            continue;
        }
        let indent = code.len() - code.trim_start().len();

        if indent == 0 {
            if let Some(rest) = strip_on_key(trimmed) {
                let inline = rest.trim();
                if inline.is_empty() {
                    in_on = true;
                } else {
                    in_on = false;
                    if inline_triggers_schedule(inline) {
                        push_scheduled_release_finding(wf_rel, line_no, findings);
                    }
                }
            } else {
                in_on = false;
            }
            continue;
        }

        if in_on && is_schedule_or_cron_line(trimmed) {
            push_scheduled_release_finding(wf_rel, line_no, findings);
        }
    }
}

fn strip_on_key(trimmed: &str) -> Option<&str> {
    trimmed
        .strip_prefix("on:")
        .or_else(|| trimmed.strip_prefix("\"on\":"))
        .or_else(|| trimmed.strip_prefix("'on':"))
}

fn inline_triggers_schedule(inline: &str) -> bool {
    let cleaned = inline.trim().trim_matches(|c| c == '[' || c == ']');
    cleaned
        .split(',')
        .any(|item| clean_yaml_scalar(item) == "schedule")
}

fn is_schedule_or_cron_line(trimmed: &str) -> bool {
    if trimmed.starts_with("schedule:") || trimmed.starts_with("cron:") {
        return true;
    }
    if let Some(rest) = trimmed.strip_prefix('-') {
        let item = rest.trim();
        if item.starts_with("cron:") || clean_yaml_scalar(item) == "schedule" {
            return true;
        }
    }
    false
}

fn push_scheduled_release_finding(wf_rel: &str, line_no: usize, findings: &mut Vec<Finding>) {
    findings.push(Finding::error(
        wf_rel,
        line_no,
        NO_SCHEDULED_RELEASE_RULE,
        format!(
            "Release workflow `{wf_rel}` defines a scheduled trigger (`schedule:` / `cron:`). Releases must be initiated via `workflow_dispatch` or a manual `v*` tag."
        ),
        format!(
            "Remove the `schedule:` / `cron:` trigger from `{wf_rel}` and initiate releases via `workflow_dispatch` or a manual `v*` tag (see `{CI_DOC_REL}`)."
        ),
    ));
}

/// Verifies `.github/workflows/ci.yml` and `.github/workflows/release.yml` keep
/// the desktop `--self-test` smoke gate wired on both Linux and Windows.
pub fn check_desktop_self_test_gate_sync(repo_root: &Path, findings: &mut Vec<Finding>) {
    if let Some(ci_text) = read_string_opt(&repo_root.join(CI_WORKFLOW_REL)) {
        check_ci_desktop_self_test(&ci_text, findings);
    }
    if let Some(release_text) = read_string_opt(&repo_root.join(RELEASE_WORKFLOW_REL)) {
        check_release_desktop_self_test(&release_text, findings);
    }
}

fn check_ci_desktop_self_test(ci_yaml: &str, findings: &mut Vec<Finding>) {
    let Some((job_line, body)) = extract_job_block(ci_yaml, "flutter-desktop") else {
        findings.push(Finding::error(
            CI_WORKFLOW_REL,
            1,
            DESKTOP_SELF_TEST_RULE,
            "CI workflow `.github/workflows/ci.yml` is missing the `flutter-desktop` job required for the desktop `--self-test` smoke gate.",
            format!(
                "Keep the `flutter-desktop` job wired with Linux and Windows `--self-test` smoke gates in `{CI_WORKFLOW_REL}` (see `{CI_DOC_REL}`)."
            ),
        ));
        return;
    };

    let has_linux_self_test = body.lines().any(|line| {
        let code = strip_shell_comment(line);
        code.contains("--self-test")
            && (code.contains("xvfb-run") || code.contains("bistre_app --self-test"))
    });
    if !has_linux_self_test {
        findings.push(Finding::error(
            CI_WORKFLOW_REL,
            job_line,
            DESKTOP_SELF_TEST_RULE,
            "CI job `flutter-desktop` is missing the Linux desktop `--self-test` smoke gate.",
            format!(
                "Run `xvfb-run -a ... bistre_app --self-test` inside `flutter-desktop` in `{CI_WORKFLOW_REL}` (see `{CI_DOC_REL}`)."
            ),
        ));
    }

    let has_windows_self_test = body.lines().any(|line| {
        let code = strip_shell_comment(line);
        code.contains("--self-test")
            && (code.contains("bistre_app.exe") || code.contains("ArgumentList"))
    });
    if !has_windows_self_test {
        findings.push(Finding::error(
            CI_WORKFLOW_REL,
            job_line,
            DESKTOP_SELF_TEST_RULE,
            "CI job `flutter-desktop` is missing the Windows desktop `--self-test` smoke gate.",
            format!(
                "Run `bistre_app.exe --self-test` inside `flutter-desktop` in `{CI_WORKFLOW_REL}` (see `{CI_DOC_REL}`)."
            ),
        ));
    }
}

fn check_release_desktop_self_test(release_yaml: &str, findings: &mut Vec<Finding>) {
    for (job_id, platform) in [
        ("packaging-smoke-linux", "Linux"),
        ("packaging-smoke-windows", "Windows"),
    ] {
        let Some((job_line, body)) = extract_job_block(release_yaml, job_id) else {
            findings.push(Finding::error(
                RELEASE_WORKFLOW_REL,
                1,
                DESKTOP_SELF_TEST_RULE,
                format!(
                    "Release workflow `{RELEASE_WORKFLOW_REL}` is missing the `{job_id}` job required for the {platform} desktop `--self-test` smoke gate."
                ),
                format!(
                    "Keep `{job_id}` wired with the desktop `--self-test` smoke gate in `{RELEASE_WORKFLOW_REL}` (see `{CI_DOC_REL}`)."
                ),
            ));
            continue;
        };

        let has_self_test = body.lines().any(|line| {
            let code = strip_shell_comment(line);
            code.contains("--self-test")
        });
        if !has_self_test {
            findings.push(Finding::error(
                RELEASE_WORKFLOW_REL,
                job_line,
                DESKTOP_SELF_TEST_RULE,
                format!(
                    "Release job `{job_id}` is missing the {platform} desktop `--self-test` smoke gate."
                ),
                format!(
                    "Run the packaged {platform} binary with `--self-test` inside `{job_id}` in `{RELEASE_WORKFLOW_REL}` (see `{CI_DOC_REL}`)."
                ),
            ));
        }
    }
}

fn extract_job_block(yaml: &str, target_job_id: &str) -> Option<(usize, String)> {
    let mut in_jobs = false;
    let mut collecting = false;
    let mut start_line = 1;
    let mut body = String::new();

    for (idx, raw) in yaml.lines().enumerate() {
        let line_no = idx + 1;
        let trimmed = raw.trim();
        let indent = raw.len() - raw.trim_start().len();

        if !trimmed.is_empty() && !trimmed.starts_with('#') {
            if indent == 0 {
                if collecting {
                    break;
                }
                in_jobs = trimmed == "jobs:" || trimmed.starts_with("jobs: #");
                continue;
            }
            if in_jobs && indent == 2 && trimmed.ends_with(':') {
                let job_id = trimmed.trim_end_matches(':');
                if collecting {
                    break;
                }
                if job_id == target_job_id {
                    collecting = true;
                    start_line = line_no;
                    continue;
                }
            }
        }

        if collecting {
            body.push_str(raw);
            body.push('\n');
        }
    }

    collecting.then_some((start_line, body))
}

fn strip_yaml_comment(line: &str) -> &str {
    strip_unquoted_hash(line)
}

fn strip_shell_comment(line: &str) -> &str {
    if line.trim_start().starts_with('#') {
        return "";
    }
    strip_unquoted_hash(line)
}

fn strip_unquoted_hash(line: &str) -> &str {
    let mut in_single = false;
    let mut in_double = false;
    let bytes = line.as_bytes();
    for (i, &b) in bytes.iter().enumerate() {
        match b {
            b'\'' if !in_double => in_single = !in_single,
            b'"' if !in_single => in_double = !in_double,
            b'#' if !in_single
                && !in_double
                && (i == 0 || bytes.get(i - 1).is_some_and(u8::is_ascii_whitespace)) =>
            {
                return line.get(..i).unwrap_or(line);
            }
            _ => {}
        }
    }
    line
}
