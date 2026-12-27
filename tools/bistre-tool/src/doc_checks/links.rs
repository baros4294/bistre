//! Tracked documentation discovery and relative markdown/HTML link checks.

use std::path::Path;

use crate::Finding;
use crate::io_util::read_string_opt;

/// Returns the sorted list of tracked markdown docs checked by `bistre-tool`:
/// `AGENTS.md`, `SOUL.md`, `README.md`, `CONTRIBUTING.md`, `SECURITY.md`,
/// `THIRD_PARTY_NOTICES.md`, `docs/*.md`, and `.agents/skills/*/SKILL.md`.
pub(crate) fn collect_doc_files(repo_root: &Path) -> Vec<String> {
    let mut files = vec![
        "AGENTS.md".to_owned(),
        "SOUL.md".to_owned(),
        "README.md".to_owned(),
        "CONTRIBUTING.md".to_owned(),
        "SECURITY.md".to_owned(),
        "THIRD_PARTY_NOTICES.md".to_owned(),
    ];
    if let Ok(entries) = std::fs::read_dir(repo_root.join("docs")) {
        let mut docs: Vec<String> = entries
            .flatten()
            .filter(|e| {
                e.path()
                    .extension()
                    .is_some_and(|x| x.eq_ignore_ascii_case("md"))
            })
            .filter_map(|e| match e.file_name().into_string() {
                Ok(n) => Some(format!("docs/{n}")),
                Err(_) => None,
            })
            .collect();
        docs.sort();
        files.extend(docs);
    }
    if let Ok(entries) = std::fs::read_dir(repo_root.join(".agents/skills")) {
        let mut skills: Vec<String> = entries
            .flatten()
            .filter(|e| {
                std::fs::symlink_metadata(e.path().join("SKILL.md")).is_ok_and(|m| m.is_file())
            })
            .filter_map(|e| match e.file_name().into_string() {
                Ok(n) => Some(format!(".agents/skills/{n}/SKILL.md")),
                Err(_) => None,
            })
            .collect();
        skills.sort();
        files.extend(skills);
    }
    files
}

/// Returns the sorted list of `.github/workflows/*.yml` and `*.yaml` relative paths.
pub(crate) fn collect_workflow_files(repo_root: &Path) -> Vec<String> {
    let Ok(entries) = std::fs::read_dir(repo_root.join(".github/workflows")) else {
        return Vec::new();
    };
    let mut workflows: Vec<String> = entries
        .flatten()
        .filter(|e| {
            e.path()
                .extension()
                .is_some_and(|x| x.eq_ignore_ascii_case("yml") || x.eq_ignore_ascii_case("yaml"))
        })
        .filter_map(|e| match e.file_name().into_string() {
            Ok(n) => Some(format!(".github/workflows/{n}")),
            Err(_) => None,
        })
        .collect();
    workflows.sort();
    workflows
}

fn validate_doc_target(
    rel: &str,
    line_no: usize,
    base: &Path,
    target: &str,
    findings: &mut Vec<Finding>,
) {
    let ext = ["#", "http://", "https://", "mailto:"]
        .iter()
        .any(|p| target.starts_with(p));
    let path_part = target.split(['#', '?']).next().unwrap_or("");
    if !ext && !path_part.is_empty() && std::fs::metadata(base.join(path_part)).is_err() {
        findings.push(Finding::error(
            rel,
            line_no,
            "doc-link",
            format!("Broken relative link `{target}`."),
            "Update or remove the broken relative link (see AGENTS.md invariant 8 and CONTRIBUTING.md).",
        ));
    }
}

fn scan_markdown_links(
    rel: &str,
    line_no: usize,
    base: &Path,
    line: &str,
    findings: &mut Vec<Finding>,
) {
    let mut rest = line;
    while let Some((before, after)) = rest.split_once("](") {
        let Some((raw, tail)) = after.split_once(')') else {
            break;
        };
        rest = tail;
        if !before.contains('[') {
            continue;
        }
        let target = raw
            .split_whitespace()
            .next()
            .unwrap_or("")
            .trim_matches(['<', '>']);
        validate_doc_target(rel, line_no, base, target, findings);
    }
}

fn scan_html_attr_links(
    rel: &str,
    line_no: usize,
    base: &Path,
    line: &str,
    findings: &mut Vec<Finding>,
) {
    let bytes = line.as_bytes();
    let mut i = 0;
    let mut in_code = false;
    while let Some(&b) = bytes.get(i) {
        if b == b'`' {
            in_code = !in_code;
            i += 1;
            continue;
        }
        let preceded_by_ws = i
            .checked_sub(1)
            .and_then(|prev| bytes.get(prev))
            .is_some_and(u8::is_ascii_whitespace);
        if !in_code && preceded_by_ws {
            let attr_len = html_link_attr_len(bytes, i);
            if attr_len > 0
                && let Some(&quote @ (b'"' | b'\'')) = bytes.get(i + attr_len)
            {
                let start = i + attr_len + 1;
                if let Some(rel_end) = bytes
                    .get(start..)
                    .and_then(|s| s.iter().position(|&c| c == quote))
                    && let Some(val) = line.get(start..start + rel_end)
                {
                    validate_doc_target(rel, line_no, base, val.trim(), findings);
                    i = start + rel_end + 1;
                    continue;
                }
            }
        }
        i += 1;
    }
}

fn html_link_attr_len(bytes: &[u8], i: usize) -> usize {
    if bytes
        .get(i..i + 4)
        .is_some_and(|s| s.eq_ignore_ascii_case(b"src="))
    {
        4
    } else if bytes
        .get(i..i + 5)
        .is_some_and(|s| s.eq_ignore_ascii_case(b"href="))
    {
        5
    } else {
        0
    }
}

/// Verifies relative markdown links and HTML `src`/`href` attributes in `AGENTS.md`,
/// `SOUL.md`, `CHANGELOG.md`, `README.md`, `CONTRIBUTING.md`, `SECURITY.md`,
/// `THIRD_PARTY_NOTICES.md`, `docs/*.md`, and `.agents/skills/*/SKILL.md`.
pub fn check_doc_links(repo_root: &Path, findings: &mut Vec<Finding>) {
    let mut files = collect_doc_files(repo_root);
    files.push("CHANGELOG.md".to_owned());
    for rel in files {
        let full = repo_root.join(&rel);
        let Some(text) = read_string_opt(&full) else {
            continue;
        };
        let base = full.parent().unwrap_or(repo_root);
        let mut in_fence = false;
        for (idx, line) in text.lines().enumerate() {
            if line.trim_start().starts_with("```") {
                in_fence = !in_fence;
            } else if !in_fence {
                let line_no = idx + 1;
                scan_markdown_links(&rel, line_no, base, line, findings);
                scan_html_attr_links(&rel, line_no, base, line, findings);
            }
        }
    }
}
