//! Workflow doc-sync, showcase freshness, release trigger, desktop `--self-test`
//! gate, and static workflow/config parity checks for `.github/workflows/`.

mod config_parity;

use std::path::Path;

use crate::Finding;
use crate::io_util::read_string_opt;
use crate::scan_util::{clean_yaml_scalar, strip_unquoted_hash};
use crate::workspace::WorkspaceIndex;

pub use config_parity::{
    check_flutter_test_tags_presets, check_workflow_display_names, check_workflow_just_recipes,
    check_workflow_rust_versions,
};

const CI_DOC_REL: &str = "docs/CI_RELEASE.md";
const PUBLISH_DEMO_WORKFLOW_REL: &str = ".github/workflows/publish-demo-assets.yml";
const SHOWCASE_FRESHNESS_RULE: &str = "showcase-asset-freshness";
const SHOWCASE_REQUIRED_DOCS: &[&str] =
    &["docs/UI_DESIGN.md", "docs/CI_RELEASE.md", "CONTRIBUTING.md"];
const NO_SCHEDULED_RELEASE_RULE: &str = "no-scheduled-auto-release";
const DESKTOP_SELF_TEST_RULE: &str = "desktop-self-test-gate-sync";
const RELEASE_WORKFLOWS: &[&str] = &[
    ".github/workflows/release.yml",
    ".github/workflows/release-train.yml",
    ".github/workflows/release-tag.yml",
];
const CI_WORKFLOW_REL: &str = ".github/workflows/ci.yml";
const RELEASE_WORKFLOW_REL: &str = ".github/workflows/release.yml";

/// Runs all workflow and static workflow/config parity checks using [`WorkspaceIndex`].
pub(crate) fn run_all_workflow_checks(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    check_workflow_doc_sync(&idx.repo_root, findings);
    check_showcase_asset_freshness(&idx.repo_root, findings);
    check_no_scheduled_auto_release(&idx.repo_root, findings);
    check_desktop_self_test_gate_sync(&idx.repo_root, findings);
    check_workflow_just_recipes(&idx.repo_root, findings);
    check_workflow_rust_versions(&idx.repo_root, findings);
    check_workflow_display_names(&idx.repo_root, findings);
    check_flutter_test_tags_presets(&idx.repo_root, findings);
}

pub(super) fn collect_workflow_paths(repo_root: &Path) -> Vec<String> {
    let Ok(entries) = std::fs::read_dir(repo_root.join(".github/workflows")) else {
        return Vec::new();
    };
    let mut paths: Vec<String> = entries
        .flatten()
        .filter(|e| {
            e.path()
                .extension()
                .is_some_and(|x| x.eq_ignore_ascii_case("yml") || x.eq_ignore_ascii_case("yaml"))
        })
        .filter_map(|e| match e.file_name().into_string() {
            Ok(name) => Some(format!(".github/workflows/{name}")),
            Err(_) => None,
        })
        .collect();
    paths.sort();
    paths
}

fn contains_phrase_ci(haystack: &str, needle_lower: &str) -> bool {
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

/// Verifies `docs/CI_RELEASE.md` documents every workflow file under `.github/workflows/`.
pub fn check_workflow_doc_sync(repo_root: &Path, findings: &mut Vec<Finding>) {
    let Some(doc_text) = read_string_opt(&repo_root.join(CI_DOC_REL)) else {
        return;
    };
    for wf_rel in collect_workflow_paths(repo_root) {
        let wf_file = wf_rel.rsplit_once('/').map_or(wf_rel.as_str(), |(_, n)| n);
        if !contains_phrase_ci(&doc_text, &wf_file.to_ascii_lowercase()) {
            findings.push(Finding::error(
                CI_DOC_REL,
                1,
                "workflow-doc-sync",
                format!(
                    "Workflow `.github/workflows/{wf_file}` is not documented in `{CI_DOC_REL}`."
                ),
                format!(
                    "Document `{wf_file}` in `{CI_DOC_REL}` (under `## CI Tiers`) and `CONTRIBUTING.md` (see `AGENTS.md` invariant 8)."
                ),
            ));
        }
    }
}

const SHOWCASE_REQUIRED_MARKERS: &[(&str, &str)] = &[
    ("workflow_run:", "`workflow_run` post-CI trigger"),
    ("workflow_dispatch:", "`workflow_dispatch` trigger"),
    ("main", "`main` branch target"),
    ("source-sha:", "`source-sha:` freshness tracking trailer"),
    (
        "test/demo_capture.dart",
        "`test/demo_capture.dart` frame capture step",
    ),
    (
        "bistre-demo-desktop.png",
        "desktop hero PNG (`bistre-demo-desktop.png`)",
    ),
    (
        "bistre-demo-mobile.png",
        "mobile hero PNG (`bistre-demo-mobile.png`)",
    ),
    (
        "bistre-demo-60fps.mp4",
        "desktop 60 fps MP4 (`bistre-demo-60fps.mp4`)",
    ),
    (
        "bistre-demo-mobile-60fps.mp4",
        "mobile 60 fps MP4 (`bistre-demo-mobile-60fps.mp4`)",
    ),
    (
        "refs/heads/assets",
        "orphan `refs/heads/assets` publish target",
    ),
];

/// Verifies `.github/workflows/publish-demo-assets.yml` stays wired to refresh
/// showcase hero PNGs and 60 fps MP4 walkthroughs via post-CI `workflow_run`
/// (with `source-sha:` gating) and `workflow_dispatch` (never raw `push:`), and
/// stays referenced in `docs/UI_DESIGN.md`, `docs/CI_RELEASE.md`, and `CONTRIBUTING.md`.
pub fn check_showcase_asset_freshness(repo_root: &Path, findings: &mut Vec<Finding>) {
    let Some(wf_text) = read_string_opt(&repo_root.join(PUBLISH_DEMO_WORKFLOW_REL)) else {
        findings.push(Finding::error(
            PUBLISH_DEMO_WORKFLOW_REL,
            1,
            SHOWCASE_FRESHNESS_RULE,
            "Missing `.github/workflows/publish-demo-assets.yml` required to keep showcase hero PNGs and 60 fps MP4 walkthroughs fresh.",
            "Restore `.github/workflows/publish-demo-assets.yml` (see `docs/UI_DESIGN.md` and `docs/CI_RELEASE.md`).",
        ));
        return;
    };

    if wf_text.lines().any(|l| l.trim() == "push:") {
        findings.push(Finding::error(
            PUBLISH_DEMO_WORKFLOW_REL,
            1,
            SHOWCASE_FRESHNESS_RULE,
            "Showcase asset workflow must not auto-trigger on raw `main` `push:` events.",
            "Trigger `.github/workflows/publish-demo-assets.yml` via post-CI `workflow_run` (gated on `source-sha:`) and `workflow_dispatch` so `main` CI and caches are not thrashed.",
        ));
    }

    for &(needle, label) in SHOWCASE_REQUIRED_MARKERS {
        if !wf_text.contains(needle) {
            findings.push(Finding::error(
                PUBLISH_DEMO_WORKFLOW_REL,
                1,
                SHOWCASE_FRESHNESS_RULE,
                format!("Showcase asset workflow is missing {label}."),
                "Keep `.github/workflows/publish-demo-assets.yml` wired to refresh desktop/mobile hero PNGs and 60 fps MP4 walkthroughs (see `docs/CI_RELEASE.md`).",
            ));
        }
    }

    let has_all = wf_text.contains("tools/assemble_demo_mp4.py --all");
    let has_split = wf_text.contains("tools/assemble_demo_mp4.py --preset")
        && wf_text.contains("desktop")
        && wf_text.contains("mobile");
    if !has_all && !has_split {
        findings.push(Finding::error(
            PUBLISH_DEMO_WORKFLOW_REL,
            1,
            SHOWCASE_FRESHNESS_RULE,
            "Showcase asset workflow is missing `tools/assemble_demo_mp4.py --all` or preset-split `--preset` (desktop + mobile) assembly/audit step.",
            "Keep `.github/workflows/publish-demo-assets.yml` wired to refresh desktop/mobile hero PNGs and 60 fps MP4 walkthroughs (see `docs/CI_RELEASE.md`).",
        ));
    }

    for &doc_rel in SHOWCASE_REQUIRED_DOCS {
        let Some(doc_text) = read_string_opt(&repo_root.join(doc_rel)) else {
            continue;
        };
        if !contains_phrase_ci(&doc_text, "publish-demo-assets.yml") {
            findings.push(Finding::error(
                doc_rel,
                1,
                SHOWCASE_FRESHNESS_RULE,
                format!(
                    "`{doc_rel}` does not reference `publish-demo-assets.yml` for showcase hero PNG and 60 fps MP4 freshness."
                ),
                format!(
                    "Document showcase asset refresh via `.github/workflows/publish-demo-assets.yml` in `{doc_rel}` without duplicating ffmpeg flag blocks."
                ),
            ));
        }
    }
}

/// Verifies release workflows never define a `schedule:` or `cron:` trigger.
pub fn check_no_scheduled_auto_release(repo_root: &Path, findings: &mut Vec<Finding>) {
    for &wf_rel in RELEASE_WORKFLOWS {
        let Some(text) = read_string_opt(&repo_root.join(wf_rel)) else {
            continue;
        };
        let mut in_on = false;
        for (idx, raw) in text.lines().enumerate() {
            let line_no = idx + 1;
            let code = strip_unquoted_hash(raw);
            let trimmed = code.trim();
            if trimmed.is_empty() {
                continue;
            }
            let indent = code.len() - code.trim_start().len();
            if indent == 0 {
                let on_rest = trimmed
                    .strip_prefix("on:")
                    .or_else(|| trimmed.strip_prefix("\"on\":"))
                    .or_else(|| trimmed.strip_prefix("'on':"));
                if let Some(rest) = on_rest {
                    let inline = rest.trim();
                    in_on = inline.is_empty();
                    if !in_on
                        && inline
                            .trim_matches(['[', ']'])
                            .split(',')
                            .any(|item| clean_yaml_scalar(item) == "schedule")
                    {
                        push_scheduled_release_finding(wf_rel, line_no, findings);
                    }
                } else {
                    in_on = false;
                }
                continue;
            }
            let is_sched = trimmed.starts_with("schedule:")
                || trimmed.starts_with("cron:")
                || trimmed.strip_prefix('-').is_some_and(|rest| {
                    let item = rest.trim();
                    item.starts_with("cron:") || clean_yaml_scalar(item) == "schedule"
                });
            if in_on && is_sched {
                push_scheduled_release_finding(wf_rel, line_no, findings);
            }
        }
    }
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

    let has_linux = body.lines().any(|line| {
        let code = strip_shell_comment(line);
        code.contains("--self-test")
            && (code.contains("xvfb-run") || code.contains("bistre_app --self-test"))
    });
    if !has_linux {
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

    let has_windows = body.lines().any(|line| {
        let code = strip_shell_comment(line);
        code.contains("--self-test")
            && (code.contains("bistre_app.exe") || code.contains("ArgumentList"))
    });
    if !has_windows {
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
        if !body
            .lines()
            .any(|line| strip_shell_comment(line).contains("--self-test"))
        {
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
                if collecting {
                    break;
                }
                if trimmed.trim_end_matches(':') == target_job_id {
                    collecting = true;
                    start_line = idx + 1;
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

fn strip_shell_comment(line: &str) -> &str {
    if line.trim_start().starts_with('#') {
        return "";
    }
    strip_unquoted_hash(line)
}
