//! Release trigger safety and workflow toolchain pin checks:
//! - `no-scheduled-auto-release`: `release*.yml` workflows never define `schedule:` / `cron:`.
//! - `workflow-rust-version`: `RUST_VERSION` env pins match `rust-toolchain.toml`.
//! - `workflow-toolchain-parity`: `FLUTTER_VERSION`, `ANDROID_NDK_VERSION`, `ANDROID_COMPILE_SDK`,
//!   and `ANDROID_BUILD_TOOLS` stay synchronized across workflows and Android Gradle config.

use std::collections::BTreeMap;
use std::sync::LazyLock;

use regex_lite::Regex;

use crate::Finding;
use crate::scan_util::{StaticRegex, clean_yaml_scalar, resolve_re, strip_unquoted_hash};
use crate::workspace::WorkspaceIndex;

const CI_DOC_REL: &str = "docs/CI_RELEASE.md";
const ANDROID_GRADLE_REL: &str = "apps/bistre_app/android/app/build.gradle.kts";
const NO_SCHEDULED_RELEASE_RULE: &str = "no-scheduled-auto-release";
const WORKFLOW_TOOLCHAIN_PARITY_RULE: &str = "workflow-toolchain-parity";
const WORKFLOW_ACTION_PIN_PARITY_RULE: &str = "workflow-action-pin-parity";

pub(crate) static SEMVER_RE: StaticRegex = LazyLock::new(|| Regex::new(r"^\d+\.\d+\.\d+$"));
static RUST_TOOLCHAIN_CHANNEL_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r#"(?m)^\s*channel\s*=\s*"(\d+\.\d+\.\d+)""#));
static GRADLE_COMPILE_SDK_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r"(?m)^\s*compileSdk\s*=\s*(\d+)\b"));
static GRADLE_NDK_VERSION_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r#"(?m)^\s*ndkVersion\s*=\s*"([^"]+)""#));

/// Runs release-trigger safety and workflow toolchain pin checks using [`WorkspaceIndex`].
pub(crate) fn run_all_workflow_checks(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    check_no_scheduled_auto_release(idx, findings);
    check_workflow_rust_versions(idx, findings);
    check_workflow_toolchain_parity(idx, findings);
    check_action_pin_consistency(idx, findings);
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

fn extract_rust_toolchain_channel(text: &str, findings: &mut Vec<Finding>) -> Option<String> {
    let re = resolve_re(
        &RUST_TOOLCHAIN_CHANNEL_RE,
        "RUST_TOOLCHAIN_CHANNEL_RE",
        findings,
    )?;
    re.captures(text)
        .and_then(|c| c.get(1))
        .map(|m| m.as_str().to_owned())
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

    for (rel, text) in idx.workflow_files().chain(idx.action_files()) {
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

fn collect_workflow_env_pins<'a>(
    idx: &'a WorkspaceIndex,
    key: &str,
) -> Vec<(&'a str, usize, String)> {
    let prefix = format!("{key}:");
    let mut pins = Vec::new();
    for (rel, text) in idx.workflow_files().chain(idx.action_files()) {
        for (line_idx, raw) in text.lines().enumerate() {
            if let Some(rest) = raw.trim().strip_prefix(&prefix) {
                let val = clean_yaml_scalar(rest);
                if !val.is_empty() && !val.contains("${{") {
                    pins.push((rel, line_idx + 1, val));
                }
            }
        }
    }
    pins
}

fn check_pin_consistency(
    idx: &WorkspaceIndex,
    key: &str,
    canonical: Option<(&str, &str)>,
    findings: &mut Vec<Finding>,
) {
    let pins = collect_workflow_env_pins(idx, key);
    let Some((anchor_src, expected)) = canonical
        .map(|(src, val)| (src.to_owned(), val.to_owned()))
        .or_else(|| {
            pins.first()
                .map(|(rel, _, val)| ((*rel).to_owned(), val.clone()))
        })
    else {
        return;
    };
    for (rel, line_no, val) in pins {
        if val != expected {
            findings.push(Finding::error(
                rel,
                line_no,
                WORKFLOW_TOOLCHAIN_PARITY_RULE,
                format!(
                    "Workflow toolchain drift: `{key}` (`{val}`) differs from `{anchor_src}` (`{expected}`)."
                ),
                format!(
                    "Update `{key}` in `{rel}` to `\"{expected}\"` so workflows and Gradle stay synchronized (see `{CI_DOC_REL}`)."
                ),
            ));
        }
    }
}

/// Verifies `FLUTTER_VERSION`, `ANDROID_NDK_VERSION`, `ANDROID_COMPILE_SDK`, and
/// `ANDROID_BUILD_TOOLS` stay synchronized across workflows and `build.gradle.kts`.
pub fn check_workflow_toolchain_parity(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    check_pin_consistency(idx, "FLUTTER_VERSION", None, findings);
    check_pin_consistency(idx, "ANDROID_BUILD_TOOLS", None, findings);

    let compile_sdk = idx.get(ANDROID_GRADLE_REL).and_then(|gradle| {
        let re = resolve_re(&GRADLE_COMPILE_SDK_RE, "GRADLE_COMPILE_SDK_RE", findings)?;
        re.captures(gradle)
            .and_then(|c| c.get(1))
            .map(|m| m.as_str().to_owned())
    });
    let ndk_version = idx.get(ANDROID_GRADLE_REL).and_then(|gradle| {
        let re = resolve_re(&GRADLE_NDK_VERSION_RE, "GRADLE_NDK_VERSION_RE", findings)?;
        re.captures(gradle)
            .and_then(|c| c.get(1))
            .map(|m| m.as_str().to_owned())
    });

    check_pin_consistency(
        idx,
        "ANDROID_COMPILE_SDK",
        compile_sdk.as_deref().map(|v| (ANDROID_GRADLE_REL, v)),
        findings,
    );
    check_pin_consistency(
        idx,
        "ANDROID_NDK_VERSION",
        ndk_version.as_deref().map(|v| (ANDROID_GRADLE_REL, v)),
        findings,
    );
}

/// Verifies every third-party GitHub Action (`owner/repo@<ref>`) uses one consistent pinned SHA
/// across `.github/workflows/*.yml` and `.github/actions/*/action.yml`.
pub fn check_action_pin_consistency(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    let mut anchors: BTreeMap<String, (&str, String)> = BTreeMap::new();
    for (rel, text) in idx.workflow_files().chain(idx.action_files()) {
        for (line_idx, raw) in text.lines().enumerate() {
            let trimmed = strip_unquoted_hash(raw).trim().to_owned();
            let rest = trimmed
                .strip_prefix("- uses:")
                .or_else(|| trimmed.strip_prefix("uses:"));
            let Some(rest) = rest else {
                continue;
            };
            let target = clean_yaml_scalar(rest);
            if target.is_empty() || target.starts_with("./") || target.starts_with("docker://") {
                continue;
            }
            let Some((action_name, pinned_ref)) = target.split_once('@') else {
                continue;
            };
            let key = action_name.to_ascii_lowercase();
            if let Some((anchor_rel, expected_ref)) = anchors.get(&key) {
                if pinned_ref != expected_ref.as_str() {
                    findings.push(Finding::error(
                        rel,
                        line_idx + 1,
                        WORKFLOW_ACTION_PIN_PARITY_RULE,
                        format!(
                            "Action pin drift: `{action_name}` is pinned to `{pinned_ref}` but `{anchor_rel}` pins `{expected_ref}`."
                        ),
                        format!(
                            "Align `{action_name}` across workflows and composite actions in `.github/` (see `{CI_DOC_REL}`)."
                        ),
                    ));
                }
            } else {
                anchors.insert(key, (rel, pinned_ref.to_owned()));
            }
        }
    }
}
