//! `just` recipe parsing and CLI flag validation for `tools/assemble_demo_mp4.py`
//! references in `AGENTS.md` and `docs/*.md`.

use std::collections::BTreeSet;

use super::extract_inline_code_spans;
use crate::Finding;

pub(crate) const DEMO_MP4_SCRIPT_REL: &str = "tools/assemble_demo_mp4.py";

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

pub(crate) fn scan_just_invocations(
    rel: &str,
    line_no: usize,
    snippet: &str,
    recipes: &BTreeSet<String>,
    findings: &mut Vec<Finding>,
) {
    let tokens: Vec<&str> = snippet.split_whitespace().collect();
    for (idx, &tok) in tokens.iter().enumerate() {
        if tok != "just" {
            continue;
        }
        let prev_allows_cmd = idx == 0
            || tokens.get(idx - 1).is_some_and(|p| {
                matches!(*p, "&&" | "||" | ";" | "|" | "$") || p.ends_with(';') || p.ends_with('(')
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
                "doc-just-recipe",
                format!("Unknown `just {next}` recipe (not defined in root `justfile`)."),
                "Update the command to an existing root `justfile` recipe or remove the stale reference (see docs/CI_AND_RELEASE.md).",
            ));
        }
    }
}

/// Extracts all `--<flag>` long option names registered via `add_argument(...)`
/// in a Python `argparse` script, plus the built-in `--help` flag.
pub(crate) fn parse_argparse_long_flags(script: &str) -> BTreeSet<String> {
    let mut flags = BTreeSet::from(["--help".to_owned()]);
    let mut rest = script;
    while let Some((_, after)) = rest.split_once("add_argument(") {
        let positional = take_positional_arg_prefix(after);
        extract_quoted_long_flags(positional, &mut flags);
        rest = after;
    }
    flags
}

fn take_positional_arg_prefix(after_open: &str) -> &str {
    let bytes = after_open.as_bytes();
    let mut i = 0;
    let mut quote: Option<u8> = None;
    let mut depth = 0usize;
    while let Some(&b) = bytes.get(i) {
        if let Some(q) = quote {
            if b == b'\\' {
                i += 2;
                continue;
            }
            if b == q {
                quote = None;
            }
        } else {
            match b {
                b'"' | b'\'' => quote = Some(b),
                b'(' => depth += 1,
                b')' | b'=' if depth == 0 => return after_open.get(..i).unwrap_or(after_open),
                b')' => depth -= 1,
                _ => {}
            }
        }
        i += 1;
    }
    after_open
}

fn extract_quoted_long_flags(segment: &str, flags: &mut BTreeSet<String>) {
    let bytes = segment.as_bytes();
    let mut i = 0;
    while let Some(&b) = bytes.get(i) {
        if b != b'"' && b != b'\'' {
            i += 1;
            continue;
        }
        let quote = b;
        let start = i + 1;
        i = start;
        while let Some(&c) = bytes.get(i) {
            if c == b'\\' {
                i += 2;
                continue;
            }
            if c == quote {
                if let Some(lit) = segment.get(start..i)
                    && is_long_cli_flag(lit)
                {
                    flags.insert(lit.to_owned());
                }
                i += 1;
                break;
            }
            i += 1;
        }
    }
}

fn is_long_cli_flag(tok: &str) -> bool {
    let Some(rest) = tok.strip_prefix("--") else {
        return false;
    };
    let mut chars = rest.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    first.is_ascii_alphanumeric()
        && chars.all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
}

fn normalize_flag_token(raw: &str) -> Option<&str> {
    let trimmed = raw
        .trim_start_matches(['(', '[', '"', '\''])
        .trim_end_matches([')', ']', ',', '.', ';', ':', '"', '\'']);
    let flag = trimmed.split('=').next().unwrap_or("");
    is_long_cli_flag(flag).then_some(flag)
}

fn report_unknown_flag(
    rel: &str,
    line_no: usize,
    flag: &str,
    valid_flags: &BTreeSet<String>,
    findings: &mut Vec<Finding>,
) {
    if !valid_flags.contains(flag) {
        findings.push(Finding::error(
            rel,
            line_no,
            "doc-cli-flag",
            format!("Unknown CLI flag `{flag}` documented for `{DEMO_MP4_SCRIPT_REL}`."),
            format!(
                "Use an existing flag defined in `{DEMO_MP4_SCRIPT_REL}` or remove the stale CLI reference (see AGENTS.md invariant 8)."
            ),
        ));
    }
}

fn scan_flags_in_snippet(
    rel: &str,
    line_no: usize,
    snippet: &str,
    valid_flags: &BTreeSet<String>,
    findings: &mut Vec<Finding>,
) {
    for raw_tok in snippet.split_whitespace() {
        if matches!(raw_tok, "&&" | "||" | ";" | "|") {
            break;
        }
        if let Some(flag) = normalize_flag_token(raw_tok) {
            report_unknown_flag(rel, line_no, flag, valid_flags, findings);
        }
        if raw_tok.ends_with(';') {
            break;
        }
    }
}

fn extract_following_paren_block(after_backtick: &str) -> Option<&str> {
    let trimmed = after_backtick.trim_start();
    let inner = trimmed.strip_prefix('(')?;
    let mut depth = 1usize;
    for (idx, ch) in inner.char_indices() {
        match ch {
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if depth == 0 {
                    return inner.get(..idx);
                }
            }
            _ => {}
        }
    }
    None
}

/// Validates `--<flag>` CLI options documented alongside `tools/assemble_demo_mp4.py`
/// in `AGENTS.md` and `docs/*.md`.
pub(crate) fn scan_demo_mp4_cli_flags_in_line(
    rel: &str,
    line_no: usize,
    line: &str,
    in_shell_fence: bool,
    valid_flags: &BTreeSet<String>,
    findings: &mut Vec<Finding>,
) {
    if rel != "AGENTS.md" && !rel.starts_with("docs/") {
        return;
    }
    if !line.contains(DEMO_MP4_SCRIPT_REL) {
        return;
    }
    if in_shell_fence {
        let mut rest = line;
        while let Some((_, after)) = rest.split_once(DEMO_MP4_SCRIPT_REL) {
            scan_flags_in_snippet(rel, line_no, after, valid_flags, findings);
            rest = after;
        }
        return;
    }
    for span in extract_inline_code_spans(line) {
        if let Some((_, after)) = span.split_once(DEMO_MP4_SCRIPT_REL) {
            scan_flags_in_snippet(rel, line_no, after, valid_flags, findings);
        }
    }
    let needle = format!("`{DEMO_MP4_SCRIPT_REL}`");
    let mut rest = line;
    while let Some((_, after)) = rest.split_once(&needle) {
        if let Some(paren_block) = extract_following_paren_block(after) {
            for span in extract_inline_code_spans(paren_block) {
                scan_flags_in_snippet(rel, line_no, span, valid_flags, findings);
            }
        }
        rest = after;
    }
}
