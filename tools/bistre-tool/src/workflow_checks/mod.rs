//! Deterministic check ensuring `docs/CI_RELEASE.md` documents every workflow
//! under `.github/workflows/` and never lists `main`-only or nightly-only workflow
//! jobs as `pull_request` checks.

mod doc_scan;
mod expr;
mod release_gates;

use std::collections::BTreeSet;
use std::path::Path;

use crate::Finding;
use crate::asset_checks::clean_yaml_scalar;
use crate::io_util::read_string_opt;

pub(crate) use expr::expr_allows_pull_request;
pub use release_gates::{check_desktop_self_test_gate_sync, check_no_scheduled_auto_release};

pub(super) const CI_DOC_REL: &str = "docs/CI_RELEASE.md";
const PUBLISH_DEMO_WORKFLOW_REL: &str = ".github/workflows/publish-demo-assets.yml";
const SHOWCASE_FRESHNESS_RULE: &str = "showcase-asset-freshness";
const SHOWCASE_REQUIRED_DOCS: &[&str] =
    &["docs/UI_DESIGN.md", "docs/CI_RELEASE.md", "CONTRIBUTING.md"];
const FALLBACK_NON_PR_CHECKS: &[&str] = &["codeql", "mutation testing", "cargo-mutants"];

#[derive(Default)]
struct WorkflowInventory {
    workflow_files: BTreeSet<String>,
    pr_job_ids: BTreeSet<String>,
    non_pr_job_ids: BTreeSet<String>,
    pr_display_names: BTreeSet<String>,
    non_pr_display_names: BTreeSet<String>,
}

/// Verifies `docs/CI_RELEASE.md` documents every workflow under
/// `.github/workflows/` and does not list `main`-only, nightly-only,
/// release-only, or absent security/mutation jobs in its `pull_request` sections.
pub fn check_workflow_doc_sync(repo_root: &Path, findings: &mut Vec<Finding>) {
    let Some(doc_text) = read_string_opt(&repo_root.join(CI_DOC_REL)) else {
        return;
    };
    let inventory = collect_workflow_inventory(repo_root);
    for wf_file in &inventory.workflow_files {
        if !doc_scan::contains_phrase_ci(&doc_text, &wf_file.to_ascii_lowercase()) {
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
    let non_pr_ids: BTreeSet<String> = inventory
        .non_pr_job_ids
        .difference(&inventory.pr_job_ids)
        .cloned()
        .collect();
    let mut non_pr_names: BTreeSet<String> = inventory
        .non_pr_display_names
        .difference(&inventory.pr_display_names)
        .cloned()
        .collect();
    for &fallback in FALLBACK_NON_PR_CHECKS {
        if !inventory.pr_display_names.contains(fallback)
            && !inventory.pr_job_ids.contains(fallback)
        {
            non_pr_names.insert(fallback.to_owned());
        }
    }
    doc_scan::scan_ci_doc_pr_sections(&doc_text, &non_pr_ids, &non_pr_names, findings);
}

/// Verifies `.github/workflows/publish-demo-assets.yml` stays wired to refresh
/// showcase hero PNGs and 60 fps MP4 walkthroughs on `main` and stays referenced
/// cleanly in `docs/UI_DESIGN.md`, `docs/CI_RELEASE.md`, and `CONTRIBUTING.md`.
pub fn check_showcase_asset_freshness(repo_root: &Path, findings: &mut Vec<Finding>) {
    let Some(wf_text) = read_string_opt(&repo_root.join(PUBLISH_DEMO_WORKFLOW_REL)) else {
        findings.push(Finding::error(
            PUBLISH_DEMO_WORKFLOW_REL,
            1,
            SHOWCASE_FRESHNESS_RULE,
            "Missing `.github/workflows/publish-demo-assets.yml` required to keep showcase hero PNGs and 60 fps MP4 walkthroughs fresh on `main`.",
            "Restore `.github/workflows/publish-demo-assets.yml` (see `docs/UI_DESIGN.md` and `docs/CI_RELEASE.md`).",
        ));
        return;
    };

    let required_workflow_markers: &[(&str, &str)] = &[
        ("workflow_dispatch:", "`workflow_dispatch` trigger"),
        ("main", "`main` branch target"),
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

    if wf_text.lines().any(|l| l.trim() == "push:") {
        findings.push(Finding::error(
            PUBLISH_DEMO_WORKFLOW_REL,
            1,
            SHOWCASE_FRESHNESS_RULE,
            "Showcase asset workflow must not auto-trigger on every `main` push.",
            "Trigger `.github/workflows/publish-demo-assets.yml` via `workflow_dispatch` so `main` CI and caches are not thrashed.",
        ));
    }

    for &(needle, label) in required_workflow_markers {
        if !wf_text.contains(needle) {
            findings.push(Finding::error(
                PUBLISH_DEMO_WORKFLOW_REL,
                1,
                SHOWCASE_FRESHNESS_RULE,
                format!("Showcase asset workflow is missing {label}."),
                "Keep `.github/workflows/publish-demo-assets.yml` wired to refresh desktop/mobile hero PNGs and 60 fps MP4 walkthroughs on `main` pushes (see `docs/CI_RELEASE.md`).",
            ));
        }
    }

    let has_all_assembly = wf_text.contains("tools/assemble_demo_mp4.py --all");
    let has_split_preset_assembly = wf_text.contains("tools/assemble_demo_mp4.py --preset")
        && wf_text.contains("desktop")
        && wf_text.contains("mobile");
    if !has_all_assembly && !has_split_preset_assembly {
        findings.push(Finding::error(
            PUBLISH_DEMO_WORKFLOW_REL,
            1,
            SHOWCASE_FRESHNESS_RULE,
            "Showcase asset workflow is missing `tools/assemble_demo_mp4.py --all` or preset-split `--preset` (desktop + mobile) assembly/audit step.",
            "Keep `.github/workflows/publish-demo-assets.yml` wired to refresh desktop/mobile hero PNGs and 60 fps MP4 walkthroughs on `main` pushes (see `docs/CI_RELEASE.md`).",
        ));
    }

    for &doc_rel in SHOWCASE_REQUIRED_DOCS {
        let Some(doc_text) = read_string_opt(&repo_root.join(doc_rel)) else {
            continue;
        };
        if !doc_scan::contains_phrase_ci(&doc_text, "publish-demo-assets.yml") {
            findings.push(Finding::error(
                doc_rel,
                1,
                SHOWCASE_FRESHNESS_RULE,
                format!(
                    "`{doc_rel}` does not reference `publish-demo-assets.yml` for automatic showcase hero PNG and 60 fps MP4 freshness on `main`."
                ),
                format!(
                    "Document automatic showcase asset refresh via `.github/workflows/publish-demo-assets.yml` in `{doc_rel}` without duplicating ffmpeg flag blocks."
                ),
            ));
        }
    }
}

fn collect_workflow_inventory(repo_root: &Path) -> WorkflowInventory {
    let mut inv = WorkflowInventory::default();
    let wf_dir = repo_root.join(".github/workflows");
    let Ok(entries) = std::fs::read_dir(wf_dir) else {
        return inv;
    };
    let mut paths: Vec<_> = entries
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            p.extension()
                .is_some_and(|e| e.eq_ignore_ascii_case("yml") || e.eq_ignore_ascii_case("yaml"))
        })
        .collect();
    paths.sort();

    for path in paths {
        if let Some(name) = path.file_name().and_then(|n| n.to_str()) {
            inv.workflow_files.insert(name.to_owned());
        }
        let Some(text) = read_string_opt(&path) else {
            continue;
        };
        parse_workflow_file(&text, &mut inv);
    }
    inv
}

fn parse_workflow_file(text: &str, inv: &mut WorkflowInventory) {
    let triggers_pr = workflow_triggers_pull_request(text);
    let workflow_name = parse_top_level_name(text);
    if !triggers_pr
        && let Some(ref wf_name) = workflow_name
        && wf_name.len() >= 4
    {
        inv.non_pr_display_names
            .insert(wf_name.to_ascii_lowercase());
    }

    for (job_id, job_name, if_expr) in parse_workflow_jobs(text) {
        let runs_on_pr = triggers_pr && if_expr.as_deref().is_none_or(expr_allows_pull_request);
        let norm_name = job_name.as_deref().and_then(normalize_display_name);
        if runs_on_pr {
            inv.pr_job_ids.insert(job_id);
            if let Some(name) = norm_name {
                inv.pr_display_names.insert(name);
            }
        } else {
            inv.non_pr_job_ids.insert(job_id);
            if let Some(name) = norm_name {
                inv.non_pr_display_names.insert(name);
            }
        }
    }
}

fn parse_top_level_name(text: &str) -> Option<String> {
    for line in text.lines() {
        if line.starts_with([' ', '\t']) {
            continue;
        }
        if let Some(rest) = line.strip_prefix("name:") {
            let cleaned = clean_yaml_scalar(rest);
            if !cleaned.is_empty() {
                return Some(cleaned);
            }
        }
    }
    None
}

fn workflow_triggers_pull_request(text: &str) -> bool {
    let mut in_on = false;
    for raw in text.lines() {
        let trimmed = raw.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let indent = raw.len() - raw.trim_start().len();
        if indent == 0 {
            if let Some(rest) = trimmed.strip_prefix("on:") {
                let inline = rest.trim();
                if inline.is_empty() || inline.starts_with('#') {
                    in_on = true;
                } else {
                    return inline.contains("pull_request");
                }
            } else {
                in_on = false;
            }
            continue;
        }
        if in_on && indent == 2 {
            if trimmed.starts_with("pull_request:") || trimmed.starts_with("pull_request_target:") {
                return true;
            }
            if let Some(item) = trimmed.strip_prefix('-') {
                let ev = clean_yaml_scalar(item);
                if ev == "pull_request" || ev == "pull_request_target" {
                    return true;
                }
            }
        }
    }
    false
}

fn parse_workflow_jobs(text: &str) -> Vec<(String, Option<String>, Option<String>)> {
    let mut jobs = Vec::new();
    let mut in_jobs = false;
    let mut current: Option<(String, Option<String>, Option<String>)> = None;
    let mut collecting_if_indent: Option<usize> = None;

    for raw in text.lines() {
        let trimmed = raw.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let indent = raw.len() - raw.trim_start().len();

        if let Some(block_indent) = collecting_if_indent {
            if indent > block_indent {
                if let Some((_, _, Some(ref mut expr))) = current {
                    if !expr.is_empty() {
                        expr.push(' ');
                    }
                    expr.push_str(trimmed);
                }
                continue;
            }
            collecting_if_indent = None;
        }

        if indent == 0 {
            if let Some(job) = current.take() {
                jobs.push(job);
            }
            in_jobs = trimmed == "jobs:" || trimmed.starts_with("jobs: #");
            continue;
        }
        if !in_jobs {
            continue;
        }
        if indent == 2
            && let Some(job_id) = trimmed.strip_suffix(':')
            && is_yaml_job_id(job_id)
        {
            if let Some(job) = current.take() {
                jobs.push(job);
            }
            current = Some((job_id.to_owned(), None, None));
            continue;
        }
        if indent == 4
            && let Some((_, ref mut name, ref mut if_expr)) = current
        {
            if let Some(rest) = trimmed.strip_prefix("name:") {
                let cleaned = clean_yaml_scalar(rest);
                if !cleaned.is_empty() {
                    *name = Some(cleaned);
                }
            } else if let Some(rest) = trimmed.strip_prefix("if:") {
                let val = rest.trim();
                if matches!(val, ">" | ">-" | "|" | "|-") {
                    *if_expr = Some(String::new());
                    collecting_if_indent = Some(indent);
                } else {
                    *if_expr = Some(clean_yaml_scalar(val));
                }
            }
        }
    }
    if let Some(job) = current {
        jobs.push(job);
    }
    jobs
}

fn is_yaml_job_id(s: &str) -> bool {
    !s.is_empty()
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

fn normalize_display_name(raw: &str) -> Option<String> {
    let base = raw.split("${{").next().unwrap_or(raw);
    let cleaned = base.trim().trim_end_matches('(').trim();
    if cleaned.len() >= 4 {
        Some(cleaned.to_ascii_lowercase())
    } else {
        None
    }
}
