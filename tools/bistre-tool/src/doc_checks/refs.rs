//! `just` recipe parsing, inline code span extraction, repo path validation,
//! and `AGENTS.md` size/invariant budget checks.

use std::collections::BTreeSet;
use std::path::Path;

use super::{collect_doc_files, scan_bistre_tool_subcommands};
use crate::Finding;
use crate::io_util::read_string_opt;
use crate::workspace::WorkspaceIndex;

const AGENTS_MD_MAX_LINES: usize = 60;
const AGENTS_MD_MAX_BYTES: usize = 7000;
const AGENTS_MD_MAX_INVARIANTS: usize = 10;

const REPO_PATH_PREFIXES: &[&str] = &[
    "apps/",
    "crates/",
    "docs/",
    "l10n/",
    "packaging/",
    "tools/",
    ".agents/",
    ".cargo/",
    ".config/",
    ".githooks/",
    ".github/",
    ".guard/",
];

const EPHEMERAL_BUILD_PATHS: &[&str] = &["apps/bistre_app/build"];

/// Parses recipe names and aliases defined in a root `justfile`.
pub fn parse_justfile_recipes(text: &str) -> BTreeSet<String> {
    let mut recipes = BTreeSet::new();
    for line in text.lines() {
        if line.is_empty() || line.starts_with([' ', '\t', '#', '[']) {
            continue;
        }
        if let Some(rest) = line.strip_prefix("alias ") {
            if let Some(name) = rest.split_whitespace().next()
                && is_recipe_ident(name)
            {
                recipes.insert(name.to_owned());
            }
            continue;
        }
        if line.starts_with("set ")
            || line.starts_with("export ")
            || line.starts_with("import ")
            || line.starts_with("mod ")
        {
            continue;
        }
        let header = line.strip_prefix('@').unwrap_or(line);
        let Some((lhs, rhs)) = header.split_once(':') else {
            continue;
        };
        if rhs.starts_with('=') {
            continue;
        }
        if let Some(name) = lhs.split_whitespace().next()
            && is_recipe_ident(name)
        {
            recipes.insert(name.to_owned());
        }
    }
    recipes
}

fn is_recipe_ident(s: &str) -> bool {
    let mut chars = s.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    (first.is_ascii_alphabetic() || first == '_')
        && chars.all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
}

/// Validates `just <recipe>` commands in `snippet` against `recipes`.
pub(crate) fn scan_just_invocations(
    rel: &str,
    line_no: usize,
    snippet: &str,
    recipes: &BTreeSet<String>,
    rule: &str,
    findings: &mut Vec<Finding>,
) {
    let tokens: Vec<&str> = snippet.split_whitespace().collect();
    for (idx, &tok) in tokens.iter().enumerate() {
        if tok != "just" {
            continue;
        }
        let prev_allows_cmd = idx == 0
            || tokens.get(idx - 1).is_some_and(|p| {
                matches!(*p, "&&" | "||" | ";" | "|" | "$" | "then" | "else" | "do")
                    || p.ends_with(';')
                    || p.ends_with('(')
            });
        if !prev_allows_cmd {
            continue;
        }
        let Some(&raw_next) = tokens.get(idx + 1) else {
            continue;
        };
        let next = raw_next.trim_end_matches([',', '.', ';', ')', ']', '"', '\'']);
        if next.is_empty()
            || next.starts_with('-')
            || next.contains(['<', '>', '{', '}', '$', '*', '[', ']'])
            || !is_recipe_ident(next)
        {
            continue;
        }
        if !recipes.contains(next) {
            findings.push(Finding::error(
                rel,
                line_no,
                rule,
                format!("Unknown `just {next}` recipe (not defined in root `justfile`)."),
                "Update the command to an existing root `justfile` recipe or remove the stale reference (see docs/CI_RELEASE.md).",
            ));
        }
    }
}

fn is_shell_fence(trimmed: &str) -> bool {
    let lang = trimmed
        .trim_start_matches('`')
        .split_whitespace()
        .next()
        .unwrap_or("")
        .to_ascii_lowercase();
    matches!(
        lang.as_str(),
        "" | "sh" | "bash" | "shell" | "zsh" | "console" | "pwsh" | "powershell"
    )
}

pub(crate) fn extract_inline_code_spans(line: &str) -> Vec<&str> {
    let mut spans = Vec::new();
    let bytes = line.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes.get(i) != Some(&b'`') {
            i += 1;
            continue;
        }
        let open_start = i;
        while bytes.get(i) == Some(&b'`') {
            i += 1;
        }
        let ticks = i - open_start;
        let content_start = i;
        let mut found = None;
        while i < bytes.len() {
            if bytes.get(i) == Some(&b'`') {
                let close_start = i;
                while bytes.get(i) == Some(&b'`') {
                    i += 1;
                }
                if i - close_start == ticks {
                    found = Some(close_start);
                    break;
                }
            } else {
                i += 1;
            }
        }
        if let Some(end) = found
            && let Some(span) = line.get(content_start..end)
        {
            spans.push(span);
        } else {
            break;
        }
    }
    spans
}

fn static_repo_prefix(path_str: &str) -> String {
    let mut parts = Vec::new();
    for seg in path_str.split('/') {
        if seg.is_empty() {
            continue;
        }
        if seg.contains(['*', '?', '<', '>', '[', ']', '{', '}', '$']) {
            break;
        }
        parts.push(seg);
    }
    parts.join("/")
}

fn is_ephemeral_build_path(prefix: &str) -> bool {
    EPHEMERAL_BUILD_PATHS
        .iter()
        .any(|p| prefix == *p || prefix.starts_with(&format!("{p}/")))
}

fn scan_repo_paths(
    rel: &str,
    line_no: usize,
    repo_root: &Path,
    span: &str,
    findings: &mut Vec<Finding>,
) {
    for raw_tok in span.split_whitespace() {
        let trimmed = raw_tok
            .trim_start_matches(['(', '[', '"', '\''])
            .trim_end_matches([')', ']', ',', ';', ':', '"', '\'']);
        let normalized = trimmed.strip_prefix("./").unwrap_or(trimmed);
        if !REPO_PATH_PREFIXES
            .iter()
            .any(|prefix| normalized.starts_with(prefix))
        {
            continue;
        }
        let static_prefix = static_repo_prefix(normalized);
        if static_prefix.is_empty() || is_ephemeral_build_path(&static_prefix) {
            continue;
        }
        if std::fs::metadata(repo_root.join(&static_prefix)).is_err() {
            findings.push(Finding::error(
                rel,
                line_no,
                "doc-path",
                format!("Referenced repo path `{normalized}` does not exist (`{static_prefix}`)."),
                "Update or remove the stale repository path so docs stay synced with the codebase (see AGENTS.md invariant 8).",
            ));
        }
    }
}

fn count_core_invariants(text: &str) -> usize {
    let mut in_section = false;
    let mut count = 0usize;
    for line in text.lines() {
        let trimmed = line.trim_start();
        if trimmed.starts_with("## ") {
            in_section = trimmed == "## Core Invariants";
            continue;
        }
        if !in_section {
            continue;
        }
        let digits = trimmed.bytes().take_while(u8::is_ascii_digit).count();
        if digits > 0
            && trimmed
                .as_bytes()
                .get(digits..digits + 2)
                .is_some_and(|s| s == b". ")
        {
            count += 1;
        }
    }
    count
}

fn check_agents_md_budget(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    if rel != "AGENTS.md" {
        return;
    }
    let line_count = text.lines().count();
    let byte_count = text.len();
    let invariant_count = count_core_invariants(text);
    if line_count > AGENTS_MD_MAX_LINES
        || byte_count > AGENTS_MD_MAX_BYTES
        || invariant_count > AGENTS_MD_MAX_INVARIANTS
    {
        findings.push(Finding::error(
            rel,
            1,
            "agents-md-budget",
            format!(
                "AGENTS.md exceeds budget ({line_count} lines, {byte_count} bytes, {invariant_count} invariants; limit <= {AGENTS_MD_MAX_LINES} lines, <= {AGENTS_MD_MAX_BYTES} bytes, and <= {AGENTS_MD_MAX_INVARIANTS} invariants)."
            ),
            "Keep AGENTS.md concise (see AGENTS.md header) and move detailed rationale or procedures into `docs/*.md` or `.agents/skills/*/SKILL.md`.",
        ));
    }
}

fn scan_doc_ref_file(
    rel: &str,
    text: &str,
    repo_root: &Path,
    recipes: Option<&BTreeSet<String>>,
    findings: &mut Vec<Finding>,
) {
    check_agents_md_budget(rel, text, findings);
    let mut in_fence = false;
    let mut fence_shell = false;
    for (idx, line) in text.lines().enumerate() {
        let line_no = idx + 1;
        let trimmed = line.trim_start();
        if trimmed.starts_with("```") {
            if in_fence {
                in_fence = false;
                fence_shell = false;
            } else {
                in_fence = true;
                fence_shell = is_shell_fence(trimmed);
            }
            continue;
        }
        if in_fence {
            if fence_shell && !trimmed.starts_with('#') {
                if let Some(set) = recipes {
                    scan_just_invocations(rel, line_no, trimmed, set, "doc-just-recipe", findings);
                }
                scan_bistre_tool_subcommands(rel, line_no, trimmed, findings);
            }
            continue;
        }
        for span in extract_inline_code_spans(line) {
            if let Some(set) = recipes {
                scan_just_invocations(rel, line_no, span, set, "doc-just-recipe", findings);
            }
            scan_bistre_tool_subcommands(rel, line_no, span, findings);
            scan_repo_paths(rel, line_no, repo_root, span, findings);
        }
    }
}

/// Verifies `just <recipe>` commands, `bistre-tool <subcommand>` invocations,
/// explicit repo-relative paths in backticks, and the `AGENTS.md` size/line budget.
pub fn check_doc_refs(repo_root: &Path, findings: &mut Vec<Finding>) {
    let recipes = read_string_opt(&repo_root.join("justfile")).map(|t| parse_justfile_recipes(&t));
    for rel in collect_doc_files(repo_root) {
        let Some(text) = read_string_opt(&repo_root.join(&rel)) else {
            continue;
        };
        scan_doc_ref_file(&rel, &text, repo_root, recipes.as_ref(), findings);
    }
}

/// Cached variant of [`check_doc_refs`] reusing [`WorkspaceIndex`].
pub(crate) fn check_doc_refs_with_index(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    let recipes = idx.get("justfile").map(parse_justfile_recipes);
    for rel in collect_doc_files(&idx.repo_root) {
        let Some(text) = idx.get(&rel) else {
            continue;
        };
        scan_doc_ref_file(&rel, text, &idx.repo_root, recipes.as_ref(), findings);
    }
}
