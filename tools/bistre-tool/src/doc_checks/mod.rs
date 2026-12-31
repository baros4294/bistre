//! Documentation link, `just` recipe, repository path, writing, and minimal-markdown checks.

pub(crate) mod hygiene;
mod minimal_markdown;
mod refs;

use std::path::Path;

use crate::Finding;
use crate::workspace::WorkspaceIndex;

pub(crate) use hygiene::{
    extract_rust_toolchain_channel, is_scoped_doc, scan_bistre_tool_subcommands,
    scan_duplicate_mp4_ffmpeg_spec, scan_technical_writing, scan_temporal_labels,
    verify_readme_toolchain_parity,
};
pub(crate) use minimal_markdown::scan_minimal_markdown;
pub(crate) use refs::scan_just_invocations;
pub use refs::{check_doc_refs, parse_justfile_recipes};

/// Returns the sorted list of tracked markdown docs checked by `bistre-tool`.
#[cfg(test)]
pub(crate) fn collect_doc_files(idx: &WorkspaceIndex) -> Vec<String> {
    idx.doc_files()
}

/// Verifies relative markdown links and HTML `src`/`href` attributes across core docs.
pub fn check_doc_links(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    let mut files = idx.doc_files();
    files.push("CHANGELOG.md".to_owned());
    for rel in files {
        let Some(text) = idx.get(&rel) else {
            continue;
        };
        scan_doc_link_file(&rel, text, &idx.repo_root, findings);
    }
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

fn scan_doc_link_file(rel: &str, text: &str, repo_root: &Path, findings: &mut Vec<Finding>) {
    let full = repo_root.join(rel);
    let base = full.parent().unwrap_or(repo_root);
    let mut in_fence = false;
    for (idx, line) in text.lines().enumerate() {
        if line.trim_start().starts_with("```") {
            in_fence = !in_fence;
        } else if !in_fence {
            let line_no = idx + 1;
            scan_markdown_links(rel, line_no, base, line, findings);
            scan_html_attr_links(rel, line_no, base, line, findings);
        }
    }
}
