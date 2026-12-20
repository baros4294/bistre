//! GitHub Actions workflow and Dependabot security gates.

use std::fs;
use std::path::Path;

use crate::Finding;
use crate::guard::fs_util::{has_ext_ci, lazy_re, read_string_opt};

lazy_re!(RE_TOP_PERMS, r"(?m)^permissions:");
lazy_re!(RE_TOP_CONCURRENCY, r"(?m)^concurrency:");
lazy_re!(
    RE_TOP_PERMS_BLOCK,
    r"(?m)^permissions:\s*\n((?:[ \t]+[^\n]+\n)*)"
);
lazy_re!(
    RE_SINGLE_LINE_WRITE,
    r"(?m)^permissions:\s*(?:write-all\b|\{[^}\n]*:\s*write\b)"
);
lazy_re!(RE_COLON_WRITE, r":\s*write\b");
lazy_re!(RE_USES, r"^\s*(?:-\s*)?uses:\s*([^\s#]+)");
lazy_re!(RE_SHA40, r"@[0-9a-f]{40}$");
lazy_re!(RE_JOB_HEADER, r"^  ([A-Za-z0-9_-]+):\s*$");
lazy_re!(RE_JOB_TIMEOUT, r"^    timeout-minutes:\s*\d+");
lazy_re!(RE_JOB_REUSABLE, r"^    uses:\s*\./\.github/workflows/");
lazy_re!(
    RE_CONTAINER_IMG,
    r#"^\s*(?:container|image):\s*["']?([^\s#"']+)["']?"#
);
lazy_re!(RE_SHA256_DIGEST, r"@sha256:[0-9a-f]{64}$");
lazy_re!(RE_PR_TARGET, r"\bpull_request_target\b");
lazy_re!(
    RE_UNTRUSTED_CHECKOUT,
    r"ref:\s*.*(?:github\.event\.pull_request\.head|github\.head_ref|refs/pull/)"
);
lazy_re!(RE_RUN_LINE, r"^(\s*)(?:-\s*)?run:\s*(.*)$");

/// Verifies `.github/workflows/*.yml` and `.github/dependabot.yml` security invariants.
pub(crate) fn check_workflow_security(repo_root: &Path, findings: &mut Vec<Finding>) {
    let wf_dir = repo_root.join(".github/workflows");
    let Ok(entries) = fs::read_dir(&wf_dir) else {
        findings.push(Finding::error(
            ".github/workflows",
            1,
            "ci-security",
            "Missing .github/workflows directory.",
            "Keep CI workflow definitions under .github/workflows/.",
        ));
        return;
    };
    let mut workflows: Vec<String> = entries
        .flatten()
        .filter_map(|e| {
            let name = e.file_name().to_string_lossy().into_owned();
            (has_ext_ci(&name, "yml") || has_ext_ci(&name, "yaml"))
                .then(|| format!(".github/workflows/{name}"))
        })
        .collect();
    workflows.sort();
    if workflows.is_empty() {
        findings.push(Finding::error(
            ".github/workflows",
            1,
            "ci-security",
            "No workflow YAML files found.",
            "Add pinned GitHub Actions workflows under .github/workflows/.",
        ));
        return;
    }
    for rel in &workflows {
        if let Some(text) = read_string_opt(&repo_root.join(rel)) {
            check_single_workflow(rel, &text, findings);
        }
    }
    check_dependabot(repo_root, findings);
}

fn check_single_workflow(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    let lines: Vec<&str> = text.split('\n').collect();
    if !RE_TOP_PERMS.as_ref().is_some_and(|re| re.is_match(text)) {
        findings.push(Finding::error(
            rel,
            1,
            "ci-security",
            format!("{rel} missing top-level `permissions:` block."),
            "Declare minimal top-level `permissions: { contents: read }`.",
        ));
    }
    if !RE_TOP_CONCURRENCY
        .as_ref()
        .is_some_and(|re| re.is_match(text))
    {
        findings.push(Finding::error(
            rel,
            1,
            "ci-security",
            format!("{rel} missing top-level `concurrency:` block."),
            "Add a top-level `concurrency:` group.",
        ));
    }
    let root_write = RE_SINGLE_LINE_WRITE
        .as_ref()
        .is_some_and(|re| re.is_match(text))
        || RE_TOP_PERMS_BLOCK
            .as_ref()
            .and_then(|re| re.captures(text))
            .and_then(|c| c.get(1))
            .is_some_and(|blk| {
                RE_COLON_WRITE
                    .as_ref()
                    .is_some_and(|w| w.is_match(blk.as_str()))
            });
    if root_write {
        findings.push(Finding::error(
            rel,
            1,
            "ci-security",
            format!("{rel} grants write permissions at workflow root (move write scopes to individual jobs)."),
            "Move write permissions to only the specific jobs that need them.",
        ));
    }
    check_workflow_uses_and_containers(rel, &lines, findings);
    check_workflow_timeouts(rel, &lines, findings);
    check_workflow_pr_target_and_runs(rel, text, &lines, findings);
}

fn check_workflow_uses_and_containers(rel: &str, lines: &[&str], findings: &mut Vec<Finding>) {
    for (i, line) in lines.iter().enumerate() {
        if let Some(caps) = RE_USES.as_ref().and_then(|re| re.captures(line))
            && let Some(target) = caps.get(1).map(|m| m.as_str())
            && !target.starts_with("./")
        {
            if !RE_SHA40.as_ref().is_some_and(|re| re.is_match(target)) {
                findings.push(Finding::error(
                    rel,
                    i + 1,
                    "ci-security",
                    format!("unpinned action \"{target}\" (must pin to 40-char commit SHA)."),
                    "Pin every GitHub Action to its full 40-char commit SHA.",
                ));
            }
            if target.starts_with("actions/checkout@") {
                let end = (i + 7).min(lines.len());
                let block = lines.get(i..end).unwrap_or(&[]).join("\n");
                if !block.contains("persist-credentials: false") {
                    findings.push(Finding::error(
                        rel,
                        i + 1,
                        "ci-security",
                        "actions/checkout must set `persist-credentials: false`.",
                        "Add `persist-credentials: false` under actions/checkout `with:`.",
                    ));
                }
            }
        }
        if let Some(caps) = RE_CONTAINER_IMG.as_ref().and_then(|re| re.captures(line))
            && let Some(val) = caps.get(1).map(|m| m.as_str())
            && !val.is_empty()
            && !val.starts_with("${{")
            && !RE_SHA256_DIGEST.as_ref().is_some_and(|re| re.is_match(val))
        {
            findings.push(Finding::error(
                rel,
                i + 1,
                "ci-security",
                format!("container image \"{val}\" must be pinned to a `@sha256:<64-hex>` digest."),
                "Pin container images by immutable `@sha256:` digest.",
            ));
        }
    }
}

fn check_workflow_timeouts(rel: &str, lines: &[&str], findings: &mut Vec<Finding>) {
    let Some(jobs_idx) = lines.iter().position(|l| l.trim() == "jobs:") else {
        return;
    };
    let mut current_job: Option<(&str, usize, bool)> = None;
    for (idx, line) in lines.iter().enumerate().skip(jobs_idx + 1) {
        if let Some(caps) = RE_JOB_HEADER.as_ref().and_then(|re| re.captures(line)) {
            if let Some((name, line_no, has_to)) = current_job
                && !has_to
            {
                findings.push(Finding::error(
                    rel,
                    line_no,
                    "ci-security",
                    format!("job \"{name}\" missing `timeout-minutes:`."),
                    "Add an explicit `timeout-minutes:` cap to every job.",
                ));
            }
            current_job = caps.get(1).map(|m| (m.as_str(), idx + 1, false));
        } else if let Some((_, _, ref mut has_to)) = current_job
            && (RE_JOB_TIMEOUT.as_ref().is_some_and(|re| re.is_match(line))
                || RE_JOB_REUSABLE.as_ref().is_some_and(|re| re.is_match(line)))
        {
            *has_to = true;
        }
    }
    if let Some((name, line_no, has_to)) = current_job
        && !has_to
    {
        findings.push(Finding::error(
            rel,
            line_no,
            "ci-security",
            format!("job \"{name}\" missing `timeout-minutes:`."),
            "Add an explicit `timeout-minutes:` cap to every job.",
        ));
    }
}

fn check_workflow_pr_target_and_runs(
    rel: &str,
    text: &str,
    lines: &[&str],
    findings: &mut Vec<Finding>,
) {
    if RE_PR_TARGET.as_ref().is_some_and(|re| re.is_match(text)) {
        for (i, line) in lines.iter().enumerate() {
            if RE_UNTRUSTED_CHECKOUT
                .as_ref()
                .is_some_and(|re| re.is_match(line))
            {
                findings.push(Finding::error(
                    rel,
                    i + 1,
                    "ci-security",
                    "`pull_request_target` workflow must never checkout untrusted PR head code.",
                    "Avoid checking out untrusted PR head refs under pull_request_target.",
                ));
            }
        }
    }
    for (i, line) in lines.iter().enumerate() {
        let Some(caps) = RE_RUN_LINE.as_ref().and_then(|re| re.captures(line)) else {
            continue;
        };
        let base_indent = caps.get(1).map_or(0, |m| m.as_str().len());
        let inline_body = caps.get(2).map_or("", |m| m.as_str()).trim();
        if inline_body.contains("${{") {
            findings.push(Finding::error(
                rel,
                i + 1,
                "ci-security",
                "interpolates GitHub expression inside `run:` (pass via `env:` instead).",
                "Bind GitHub expressions through `env:` instead of interpolating `${{ }}` inside `run:`.",
            ));
        }
        if matches!(inline_body, "|" | "|-" | ">" | ">-") {
            for (j, next) in lines.iter().enumerate().skip(i + 1) {
                if next.trim().is_empty() {
                    continue;
                }
                let indent = next.len().saturating_sub(next.trim_start().len());
                if indent <= base_indent {
                    break;
                }
                if next.contains("${{") {
                    findings.push(Finding::error(
                        rel,
                        j + 1,
                        "ci-security",
                        "interpolates GitHub expression inside `run:` block (pass via `env:` instead).",
                        "Bind GitHub expressions through `env:` instead of interpolating `${{ }}` inside `run:`.",
                    ));
                }
            }
        }
    }
}

fn check_dependabot(repo_root: &Path, findings: &mut Vec<Finding>) {
    let rel = ".github/dependabot.yml";
    let Some(dep) = read_string_opt(&repo_root.join(rel)) else {
        findings.push(Finding::error(
            rel,
            1,
            "ci-security",
            "Missing .github/dependabot.yml with cooldown policy.",
            "Keep .github/dependabot.yml configured with cooldown rules.",
        ));
        return;
    };
    for eco in ["github-actions", "cargo", "pub"] {
        let q1 = format!("\"{eco}\"");
        let q2 = format!("'{eco}'");
        let sp = format!(" {eco}");
        if !dep.contains(&q1) && !dep.contains(&q2) && !dep.contains(&sp) {
            findings.push(Finding::error(
                rel,
                1,
                "ci-security",
                format!(".github/dependabot.yml missing ecosystem \"{eco}\"."),
                "Include github-actions, cargo, and pub ecosystems in dependabot.yml.",
            ));
        }
    }
    if !dep.contains("cooldown:") {
        findings.push(Finding::error(
            rel,
            1,
            "ci-security",
            ".github/dependabot.yml must configure supply-chain `cooldown:`.",
            "Add a supply-chain `cooldown:` policy to dependabot.yml.",
        ));
    }
}
