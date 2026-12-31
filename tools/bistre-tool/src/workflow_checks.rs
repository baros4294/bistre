//! Workflow doc-sync, release trigger safety, and static workflow/config parity checks:
//! - `workflow-doc-sync`: every `.github/workflows/*.yml` is documented in `docs/CI_RELEASE.md`.
//! - `no-scheduled-auto-release`: `release*.yml` workflows never define `schedule:` / `cron:`.
//! - `workflow-just-recipe`: `just <recipe>` calls in workflows exist in root `justfile`.
//! - `workflow-rust-version`: `RUST_VERSION` env pins match `rust-toolchain.toml`.
//! - `flutter-test-tag-preset`: `--tags`/`--exclude-tags`/`-P`/`--preset` match `dart_test.yaml`.

use std::collections::BTreeSet;
use std::sync::LazyLock;

use regex_lite::Regex;

use crate::Finding;
use crate::doc_checks::{
    extract_rust_toolchain_channel, parse_justfile_recipes, scan_just_invocations,
};
use crate::scan_util::{StaticRegex, clean_yaml_scalar, resolve_re, strip_unquoted_hash};
use crate::workspace::WorkspaceIndex;

const CI_DOC_REL: &str = "docs/CI_RELEASE.md";
const DART_TEST_YAML_REL: &str = "apps/bistre_app/dart_test.yaml";
const NO_SCHEDULED_RELEASE_RULE: &str = "no-scheduled-auto-release";

pub(crate) static FLUTTER_TEST_FLAG_RE: StaticRegex = LazyLock::new(|| {
    Regex::new(r#"(?:^|\s)(--tags|--exclude-tags|-P|--preset)(?:=|\s+)([^\s"'`]+|"[^"]+"|'[^']+')"#)
});

pub(crate) static TAG_TOKEN_RE: StaticRegex = LazyLock::new(|| Regex::new(r"[A-Za-z0-9_-]+"));

pub(crate) static SEMVER_RE: StaticRegex = LazyLock::new(|| Regex::new(r"^\d+\.\d+\.\d+$"));

/// Runs all workflow and static workflow/config parity checks using [`WorkspaceIndex`].
pub(crate) fn run_all_workflow_checks(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    check_workflow_doc_sync(idx, findings);
    check_no_scheduled_auto_release(idx, findings);
    check_workflow_just_recipes(idx, findings);
    check_workflow_rust_versions(idx, findings);
    check_flutter_test_tags_presets(idx, findings);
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
pub fn check_workflow_doc_sync(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    let Some(doc_text) = idx.get(CI_DOC_REL) else {
        return;
    };
    for (wf_rel, _) in idx.workflow_files() {
        let wf_file = wf_rel.rsplit_once('/').map_or(wf_rel, |(_, n)| n);
        if !contains_phrase_ci(doc_text, &wf_file.to_ascii_lowercase()) {
            findings.push(Finding::error(
                CI_DOC_REL,
                1,
                "workflow-doc-sync",
                format!(
                    "Undocumented workflow: `.github/workflows/{wf_file}` is not listed in `{CI_DOC_REL}`."
                ),
                format!(
                    "Document `{wf_file}` in `{CI_DOC_REL}` (see `AGENTS.md` invariant 8 and `{CI_DOC_REL}`)."
                ),
            ));
        }
    }
}

fn is_release_workflow(wf_rel: &str) -> bool {
    let file_name = wf_rel.rsplit_once('/').map_or(wf_rel, |(_, n)| n);
    let lower = file_name.to_ascii_lowercase();
    lower == "release.yml"
        || lower == "release.yaml"
        || lower.starts_with("release-")
        || lower.starts_with("release_")
}

/// Verifies `release*.yml` workflows never define a `schedule:` or `cron:` trigger.
pub fn check_no_scheduled_auto_release(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    for (wf_rel, text) in idx.workflow_files() {
        if !is_release_workflow(wf_rel) {
            continue;
        }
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
            "Scheduled auto-release forbidden: `{wf_rel}` defines a `schedule:` or `cron:` trigger."
        ),
        format!(
            "Remove the `schedule:` / `cron:` trigger from `{wf_rel}` and initiate releases via `workflow_dispatch` or a manual `v*` tag (see `{CI_DOC_REL}`)."
        ),
    ));
}

/// Verifies every `just <recipe>` command in `.github/workflows/*.yml` `run:` steps exists in root `justfile`.
pub fn check_workflow_just_recipes(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    let Some(justfile) = idx.get("justfile") else {
        return;
    };
    let recipes = parse_justfile_recipes(justfile);
    for (rel, text) in idx.workflow_files() {
        let mut run_block_indent: Option<usize> = None;
        for (idx, raw) in text.lines().enumerate() {
            let trimmed = raw.trim();
            if trimmed.is_empty() || trimmed.starts_with('#') {
                continue;
            }
            let indent = raw.len() - raw.trim_start().len();
            if let Some(block_indent) = run_block_indent {
                if indent > block_indent {
                    scan_just_invocations(
                        rel,
                        idx + 1,
                        trimmed,
                        &recipes,
                        "workflow-just-recipe",
                        findings,
                    );
                    continue;
                }
                run_block_indent = None;
            }
            let after_dash = trimmed.strip_prefix("- ").map_or(trimmed, str::trim_start);
            let Some(rest) = after_dash.strip_prefix("run:") else {
                continue;
            };
            let cmd = rest.trim();
            if cmd.starts_with('|') || cmd.starts_with('>') {
                let key_indent = if trimmed.starts_with("- ") {
                    indent + 2
                } else {
                    indent
                };
                run_block_indent = Some(key_indent);
            } else if !cmd.is_empty() {
                let unquoted = clean_yaml_scalar(cmd);
                scan_just_invocations(
                    rel,
                    idx + 1,
                    &unquoted,
                    &recipes,
                    "workflow-just-recipe",
                    findings,
                );
            }
        }
    }
}

/// Verifies every semver `RUST_VERSION` env var in `.github/workflows/*.yml` matches
/// `channel` in root `rust-toolchain.toml`.
pub fn check_workflow_rust_versions(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    let Some(toolchain) = idx.get("rust-toolchain.toml") else {
        return;
    };
    let Some(expected) = extract_rust_toolchain_channel(toolchain, findings) else {
        return;
    };
    let Some(semver_re) = resolve_re(&SEMVER_RE, "SEMVER_RE", findings) else {
        return;
    };

    for (rel, text) in idx.workflow_files() {
        for (idx, raw) in text.lines().enumerate() {
            let trimmed = raw.trim();
            if let Some(rest) = trimmed.strip_prefix("RUST_VERSION:") {
                let val = clean_yaml_scalar(rest);
                if semver_re.is_match(&val) && val != expected {
                    findings.push(Finding::error(
                        rel,
                        idx + 1,
                        "workflow-rust-version",
                        format!(
                            "Workflow toolchain drift: `RUST_VERSION` (`{val}`) differs from `rust-toolchain.toml` (`{expected}`)."
                        ),
                        format!(
                            "Update `RUST_VERSION` in `{rel}` to `\"{expected}\"` to match `rust-toolchain.toml` (see `{CI_DOC_REL}`)."
                        ),
                    ));
                }
            }
        }
    }
}

fn parse_dart_test_yaml(text: &str) -> (BTreeSet<String>, BTreeSet<String>) {
    let mut tags = BTreeSet::new();
    let mut presets = BTreeSet::new();
    let mut section: Option<&str> = None;

    for raw in text.lines() {
        let trimmed = raw.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        if !raw.starts_with(' ') {
            let key = trimmed.split(':').next().unwrap_or("").trim();
            section = matches!(key, "tags" | "presets").then_some(key);
            continue;
        }
        let Some(sec) = section else {
            continue;
        };
        if let Some(rest) = raw.strip_prefix("  ")
            && !rest.starts_with(' ')
            && let Some((name, _)) = rest.split_once(':')
        {
            let cleaned = name.trim();
            if !cleaned.is_empty() {
                if sec == "tags" {
                    tags.insert(cleaned.to_owned());
                } else {
                    presets.insert(cleaned.to_owned());
                }
            }
        }
    }
    (tags, presets)
}

/// Validates `--tags`, `--exclude-tags`, `-P`, and `--preset` flags passed to
/// `flutter test` in `justfile` and `.github/workflows/*.yml` against
/// `apps/bistre_app/dart_test.yaml`.
pub fn check_flutter_test_tags_presets(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    let Some(yaml) = idx.get(DART_TEST_YAML_REL) else {
        return;
    };
    let (declared_tags, declared_presets) = parse_dart_test_yaml(yaml);
    let Some(flag_re) = resolve_re(&FLUTTER_TEST_FLAG_RE, "FLUTTER_TEST_FLAG_RE", findings) else {
        return;
    };
    let Some(tok_re) = resolve_re(&TAG_TOKEN_RE, "TAG_TOKEN_RE", findings) else {
        return;
    };

    let targets = idx
        .get("justfile")
        .map(|text| ("justfile", text))
        .into_iter()
        .chain(idx.workflow_files());

    for (rel, text) in targets {
        for (idx, line) in text.lines().enumerate() {
            let trimmed = line.trim();
            if trimmed.is_empty() || trimmed.starts_with('#') || !trimmed.contains("flutter test") {
                continue;
            }
            for caps in flag_re.captures_iter(trimmed) {
                let flag = caps.get(1).map_or("", |m| m.as_str());
                let raw_val = caps
                    .get(2)
                    .map_or("", |m| m.as_str())
                    .trim_matches(['"', '\'']);
                if matches!(flag, "-P" | "--preset") {
                    if !declared_presets.contains(raw_val) {
                        findings.push(Finding::error(
                            rel,
                            idx + 1,
                            "flutter-test-tag-preset",
                            format!(
                                "Unknown Flutter test preset: `{flag} {raw_val}` is not declared in `{DART_TEST_YAML_REL}`."
                            ),
                            format!(
                                "Declare `{raw_val}` under `presets:` in `{DART_TEST_YAML_REL}` or fix the flag (see `{CI_DOC_REL}`)."
                            ),
                        ));
                    }
                    continue;
                }
                for m in tok_re.find_iter(raw_val) {
                    let tok = m.as_str();
                    if matches!(tok, "and" | "or" | "not") || declared_tags.contains(tok) {
                        continue;
                    }
                    findings.push(Finding::error(
                        rel,
                        idx + 1,
                        "flutter-test-tag-preset",
                        format!(
                            "Unknown Flutter test tag: `{flag} {tok}` is not declared in `{DART_TEST_YAML_REL}`."
                        ),
                        format!(
                            "Declare `{tok}` under `tags:` in `{DART_TEST_YAML_REL}` or fix the flag (see `{CI_DOC_REL}`)."
                        ),
                    ));
                }
            }
        }
    }
}
