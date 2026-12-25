//! Spec/ADR index verification in `AGENTS.md`, concrete backticked repo paths,
//! skill YAML frontmatter, README boilerplate, and `bistre_lints` registration sync.

use std::collections::BTreeSet;
use std::fs;
use std::path::Path;

use crate::Finding;
use crate::guard::fs_util::{has_ext_ci, lazy_re, path_exists, read_string_opt};

lazy_re!(RE_ADR_FILE, r"^adr-(\d{4})-[a-z0-9-]+\.md$");
lazy_re!(
    RE_PATH_SPAN,
    r"`((?:docs|crates|apps|tools|l10n|scripts|\.github|\.agents)/[A-Za-z0-9_./\-]+)`"
);
lazy_re!(RE_BARE_SOURCE_FILE, r"`([A-Za-z0-9_.\-]+\.(?:dart|rs))`");
lazy_re!(RE_SKILL_FM, r"(?s)^---\n(.*?)\n---");
lazy_re!(RE_LINT_RULE_NAME, r"'(bistre_[a-z0-9_]+)'");
lazy_re!(
    RE_JUST_RECIPE_HDR,
    r"(?m)^([a-z_][a-z0-9_-]*)(?:\s+[^:\n]*)?:(?:[^=]|$)"
);
lazy_re!(
    RE_JUST_CMD_REF,
    r#"(?:^|[\s`'"(\t])just\s+([a-z][a-z0-9_-]*)\b"#
);
lazy_re!(
    RE_BACKTICK_JUST_REF,
    r"`just\s+([a-z][a-z0-9_-]*)(?:\s[^`]*)?`"
);

pub(crate) fn check_doc_paths_and_indexes(
    repo_root: &Path,
    files: &[String],
    findings: &mut Vec<Finding>,
) {
    let Some(agents_text) = read_string_opt(&repo_root.join("AGENTS.md")) else {
        findings.push(Finding::error(
            "AGENTS.md",
            1,
            "doc-index",
            "Missing root AGENTS.md",
            "Restore root AGENTS.md.",
        ));
        return;
    };
    check_specs_indexed(repo_root, &agents_text, findings);
    check_adrs_indexed_and_structured(repo_root, &agents_text, findings);
    if let Some(spec00) = read_string_opt(&repo_root.join("docs/specs/00-architecture.md"))
        && !spec00.contains("## 6. Implementation Status")
    {
        findings.push(Finding::error(
            "docs/specs/00-architecture.md",
            1,
            "doc-status",
            "docs/specs/00-architecture.md must keep \"## 6. Implementation Status\".",
            "Restore the Implementation Status section in Spec 00.",
        ));
    }
    let lower_agents = agents_text.to_lowercase();
    if !lower_agents.contains("documentation") || !lower_agents.contains("same change") {
        findings.push(Finding::error(
            "AGENTS.md",
            1,
            "doc-policy",
            "AGENTS.md must explicitly mandate updating docs in the same change.",
            "Keep the invariant requiring synchronized documentation updates.",
        ));
    }
    let skill_docs = check_skills_frontmatter(repo_root, findings);
    check_backtick_paths(repo_root, files, &skill_docs, findings);
    check_bare_source_filenames(repo_root, files, findings);
    check_readme_boilerplate(repo_root, findings);
    check_bistre_lints_registration(repo_root, findings);
    check_just_recipe_parity(repo_root, files, findings);
}

fn check_specs_indexed(repo_root: &Path, agents_text: &str, findings: &mut Vec<Finding>) {
    let Ok(entries) = fs::read_dir(repo_root.join("docs/specs")) else {
        return;
    };
    let mut names: Vec<String> = entries
        .flatten()
        .filter_map(|e| {
            let name = e.file_name().to_string_lossy().into_owned();
            has_ext_ci(&name, "md").then_some(name)
        })
        .collect();
    names.sort();
    for name in names {
        let stem = name.strip_suffix(".md").unwrap_or(&name);
        if !agents_text.contains(stem) {
            findings.push(Finding::error(
                &format!("docs/specs/{name}"),
                1,
                "doc-index",
                format!("docs/specs/{stem}.md is not indexed in AGENTS.md"),
                "Add the spec to AGENTS.md Specification Index.",
            ));
        }
    }
}

fn check_adrs_indexed_and_structured(
    repo_root: &Path,
    agents_text: &str,
    findings: &mut Vec<Finding>,
) {
    let Ok(entries) = fs::read_dir(repo_root.join("docs/adr")) else {
        return;
    };
    let mut names: Vec<String> = entries
        .flatten()
        .filter_map(|e| {
            let name = e.file_name().to_string_lossy().into_owned();
            has_ext_ci(&name, "md").then_some(name)
        })
        .collect();
    names.sort();
    for name in names {
        let rel = format!("docs/adr/{name}");
        let Some(caps) = RE_ADR_FILE.as_ref().and_then(|re| re.captures(&name)) else {
            findings.push(Finding::error(
                &rel,
                1,
                "doc-adr",
                format!("{rel} must follow adr-nnnn-slug.md"),
                "Rename ADR to adr-NNNN-slug.md.",
            ));
            continue;
        };
        let adr_id = format!("ADR-{}", caps.get(1).map_or("", |m| m.as_str()));
        if !agents_text.contains(&adr_id) {
            findings.push(Finding::error(
                &rel,
                1,
                "doc-index",
                format!("{adr_id} ({name}) is not indexed in AGENTS.md"),
                "Index the ADR in AGENTS.md.",
            ));
        }
        if let Some(text) = read_string_opt(&repo_root.join(&rel)) {
            for sec in [
                "- Status:",
                "## Context",
                "## Decision",
                "## Rejected Alternatives",
                "## Consequences & Verification",
            ] {
                if !text.contains(sec) {
                    findings.push(Finding::error(
                        &rel,
                        1,
                        "doc-adr",
                        format!("{rel} missing required section \"{sec}\""),
                        "Include all 5 required ADR template sections.",
                    ));
                }
            }
        }
    }
}

fn check_skills_frontmatter(repo_root: &Path, findings: &mut Vec<Finding>) -> Vec<String> {
    let mut skill_docs = Vec::new();
    let Ok(entries) = fs::read_dir(repo_root.join(".agents/skills")) else {
        return skill_docs;
    };
    for entry in entries.flatten() {
        if !entry.file_type().is_ok_and(|t| t.is_dir()) {
            continue;
        }
        let rel = format!(
            ".agents/skills/{}/SKILL.md",
            entry.file_name().to_string_lossy()
        );
        if let Some(text) = read_string_opt(&repo_root.join(&rel)) {
            let fm_ok = RE_SKILL_FM
                .as_ref()
                .and_then(|re| re.captures(&text))
                .and_then(|c| c.get(1))
                .is_some_and(|m| {
                    m.as_str().contains("name:") && m.as_str().contains("description:")
                });
            if !fm_ok {
                findings.push(Finding::error(
                    &rel,
                    1,
                    "skill-hygiene",
                    "must start with YAML frontmatter containing `name:` and `description:`.",
                    "Add valid YAML frontmatter with `name:` and `description:`.",
                ));
            }
            skill_docs.push(rel);
        }
    }
    skill_docs
}

fn check_backtick_paths(
    repo_root: &Path,
    files: &[String],
    skill_docs: &[String],
    findings: &mut Vec<Finding>,
) {
    let Some(re) = RE_PATH_SPAN.as_ref() else {
        return;
    };
    let mut checked: BTreeSet<String> = [
        "AGENTS.md",
        "README.md",
        "CONTRIBUTING.md",
        "docs/STACK.md",
        "docs/DESIGN.md",
    ]
    .into_iter()
    .map(ToOwned::to_owned)
    .collect();
    checked.extend(skill_docs.iter().cloned());
    for rel in files {
        if has_ext_ci(rel, "md") && rel != "CHANGELOG.md" {
            checked.insert(rel.clone());
        }
    }
    for rel in &checked {
        let Some(text) = read_string_opt(&repo_root.join(rel)) else {
            continue;
        };
        if rel.starts_with("docs/adr/") && is_superseded_adr(&text) {
            continue;
        }
        check_backtick_paths_in_doc(repo_root, rel, &text, re, findings);
    }
}

fn check_backtick_paths_in_doc(
    repo_root: &Path,
    rel: &str,
    text: &str,
    re: &regex::Regex,
    findings: &mut Vec<Finding>,
) {
    let mut in_fence = false;
    for (idx, line) in text.split('\n').enumerate() {
        if line.trim_start().starts_with("```") {
            in_fence = !in_fence;
            continue;
        }
        if in_fence {
            continue;
        }
        for caps in re.captures_iter(line) {
            let raw = caps.get(1).map_or("", |m| m.as_str());
            if is_symbolic_or_build_path(raw) || matches!(raw, "tools/list" | "tools/call") {
                continue;
            }
            if !path_exists(&repo_root.join(raw.trim_end_matches('/'))) {
                findings.push(Finding::error(
                    rel,
                    idx + 1,
                    "doc-path",
                    format!("references nonexistent repo path `{raw}`"),
                    "Update or remove the stale backticked repository path.",
                ));
            }
        }
    }
}

fn check_readme_boilerplate(repo_root: &Path, findings: &mut Vec<Finding>) {
    let Some(readme) = read_string_opt(&repo_root.join("README.md")) else {
        return;
    };
    for slop in ["A new Flutter project.", "This project is a starting point"] {
        if readme.contains(slop) {
            findings.push(Finding::error(
                "README.md",
                1,
                "doc-slop",
                format!("README.md contains leftover generator boilerplate: \"{slop}\""),
                "Remove leftover generator boilerplate from README.md.",
            ));
        }
    }
}

fn check_bistre_lints_registration(repo_root: &Path, findings: &mut Vec<Finding>) {
    let Some(opts_text) = read_string_opt(&repo_root.join("analysis_options.yaml")) else {
        return;
    };
    let test_text =
        read_string_opt(&repo_root.join("tools/bistre_lints/test/bistre_lints_test.dart"));
    let Ok(entries) = fs::read_dir(repo_root.join("tools/bistre_lints/lib/src")) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        if !has_ext_ci(&name, "dart") {
            continue;
        }
        let Some(src) = read_string_opt(&entry.path()) else {
            continue;
        };
        let Some(rule) = RE_LINT_RULE_NAME
            .as_ref()
            .and_then(|re| re.captures(&src))
            .and_then(|c| c.get(1))
            .map(|m| m.as_str())
        else {
            continue;
        };
        let enabled = opts_text.lines().any(|line| {
            let t = line.trim();
            t.starts_with(rule)
                && t.get(rule.len()..)
                    .is_some_and(|rest| rest.trim_start().starts_with(": true"))
        });
        if !enabled {
            findings.push(Finding::error(
                "analysis_options.yaml",
                1,
                "lint-config",
                format!("analysis_options.yaml does not enable registered rule `{rule}`."),
                "Enable every registered bistre_lints rule in analysis_options.yaml.",
            ));
        }
        if let Some(ref tt) = test_text {
            let import_pat = format!("package:bistre_lints/src/{name}");
            if !tt.contains(&import_pat) {
                findings.push(Finding::error(
                    "tools/bistre_lints/test/bistre_lints_test.dart",
                    1,
                    "lint-config",
                    format!("bistre_lints_test.dart does not import and test `{name}` (`{rule}`)."),
                    "Add positive and negative unit tests for the new lint rule.",
                ));
            }
        }
    }
}

pub(crate) fn check_just_recipe_parity(
    repo_root: &Path,
    files: &[String],
    findings: &mut Vec<Finding>,
) {
    const TARGETS: &[&str] = &[
        "AGENTS.md",
        ".github/workflows/ci.yml",
        ".github/scripts/ci_summary.py",
    ];
    let Some(just_text) = read_string_opt(&repo_root.join("justfile")) else {
        return;
    };
    let (Some(hdr_re), Some(cmd_re)) = (RE_JUST_RECIPE_HDR.as_ref(), RE_JUST_CMD_REF.as_ref())
    else {
        return;
    };
    let valid_recipes: BTreeSet<&str> = hdr_re
        .captures_iter(&just_text)
        .filter_map(|c| c.get(1).map(|m| m.as_str()))
        .collect();
    if valid_recipes.is_empty() {
        return;
    }
    for &rel in TARGETS {
        let Some(text) = read_string_opt(&repo_root.join(rel)) else {
            continue;
        };
        scan_just_refs(
            rel,
            &text,
            cmd_re,
            &valid_recipes,
            rel != "AGENTS.md",
            findings,
        );
    }
    if let Some(bt_re) = RE_BACKTICK_JUST_REF.as_ref() {
        for rel in files {
            if !has_ext_ci(rel, "md") || rel == "CHANGELOG.md" || rel == "AGENTS.md" {
                continue;
            }
            let Some(text) = read_string_opt(&repo_root.join(rel)) else {
                continue;
            };
            if rel.starts_with("docs/adr/") && is_superseded_adr(&text) {
                continue;
            }
            scan_just_refs(rel, &text, bt_re, &valid_recipes, false, findings);
        }
    }
}

fn scan_just_refs(
    rel: &str,
    text: &str,
    re: &regex::Regex,
    valid_recipes: &BTreeSet<&str>,
    skip_hash_comments: bool,
    findings: &mut Vec<Finding>,
) {
    for (idx, line) in text.lines().enumerate() {
        if skip_hash_comments && line.trim_start().starts_with('#') {
            continue;
        }
        for caps in re.captures_iter(line) {
            let Some(recipe) = caps.get(1).map(|m| m.as_str()) else {
                continue;
            };
            if !valid_recipes.contains(recipe) {
                findings.push(Finding::error(
                    rel,
                    idx + 1,
                    "just-parity",
                    format!("references nonexistent justfile recipe `just {recipe}`."),
                    "Fix the recipe name or define the recipe in `justfile`.",
                ));
            }
        }
    }
}

fn is_symbolic_or_build_path(path: &str) -> bool {
    path.contains('*')
        || path.contains("..")
        || path.contains('<')
        || path.contains('>')
        || path.contains('{')
        || path.contains('}')
        || path.contains("/build/")
        || path.contains(".dart_tool")
        || path.starts_with("target/")
}

fn check_bare_source_filenames(repo_root: &Path, files: &[String], findings: &mut Vec<Finding>) {
    let Some(re) = RE_BARE_SOURCE_FILE.as_ref() else {
        return;
    };
    let live_basenames: BTreeSet<&str> = files
        .iter()
        .filter_map(|rel| Path::new(rel).file_name().and_then(|s| s.to_str()))
        .collect();
    if live_basenames.is_empty() {
        return;
    }
    for rel in files {
        if !(rel.starts_with("docs/specs/") || rel.starts_with("docs/adr/"))
            || !has_ext_ci(rel, "md")
        {
            continue;
        }
        let Some(text) = read_string_opt(&repo_root.join(rel)) else {
            continue;
        };
        if rel.starts_with("docs/adr/") && is_superseded_adr(&text) {
            continue;
        }
        check_bare_filenames_in_doc(rel, &text, re, &live_basenames, findings);
    }
}

fn is_superseded_adr(text: &str) -> bool {
    text.lines()
        .take(10)
        .any(|line| line.trim_start().starts_with("- Status:") && line.contains("Superseded"))
}

fn check_bare_filenames_in_doc(
    rel: &str,
    text: &str,
    re: &regex::Regex,
    live_basenames: &BTreeSet<&str>,
    findings: &mut Vec<Finding>,
) {
    let mut in_fence = false;
    for (idx, line) in text.split('\n').enumerate() {
        if line.trim_start().starts_with("```") {
            in_fence = !in_fence;
            continue;
        }
        if in_fence {
            continue;
        }
        for caps in re.captures_iter(line) {
            let name = caps.get(1).map_or("", |m| m.as_str());
            if name.is_empty() || is_symbolic_or_build_path(name) {
                continue;
            }
            if !live_basenames.contains(name) {
                findings.push(Finding::error(
                    rel,
                    idx + 1,
                    "doc-path",
                    format!("references nonexistent bare source filename `{name}`"),
                    "Update or remove the stale backticked filename so it matches a live file.",
                ));
            }
        }
    }
}
