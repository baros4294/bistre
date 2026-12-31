//! Scoped documentation hygiene guards: temporal-label ban, `bistre-tool` subcommand
//! validation, and README toolchain version parity.

use std::path::Path;
use std::sync::LazyLock;

use regex_lite::Regex;

use crate::scan_util::{StaticRegex, line_number_at, resolve_re};
use crate::workspace::WorkspaceIndex;
use crate::{CLI_SUBCOMMANDS, Finding};

pub(crate) static TEMPORAL_LABEL_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r"(?i)\b(?:wave|phase|sprint)\s+\d+\b"));

pub(crate) static RUST_TOOLCHAIN_CHANNEL_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r#"(?m)^\s*channel\s*=\s*"([^"]+)""#));

pub(crate) static CI_RUST_VERSION_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r#"(?m)^\s*RUST_VERSION:\s*"([^"]+)""#));

pub(crate) static CI_FLUTTER_VERSION_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r#"(?m)^\s*FLUTTER_VERSION:\s*"([^"]+)""#));

pub(crate) static CI_ANDROID_NDK_VERSION_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r#"(?m)^\s*ANDROID_NDK_VERSION:\s*"([^"]+)""#));

pub(crate) static README_RUST_VERSION_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r"(?i)\bRust\s+`?([0-9]+\.[0-9]+\.[0-9]+)`?"));

pub(crate) static README_FLUTTER_VERSION_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r"(?i)\bFlutter\s+`?([0-9]+\.[0-9]+\.[0-9]+)`?"));

pub(crate) static README_NDK_VERSION_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r"(?i)\bAndroid\s+NDK\s+`?([0-9]+\.[0-9]+\.[0-9]+)`?"));

/// Shared doc-scope predicate covering root docs (`README.md`, `CONTRIBUTING.md`,
/// `AGENTS.md`, `SOUL.md`), `docs/*.md`, `.agents/skills/*/SKILL.md`, and
/// `.github/PULL_REQUEST_TEMPLATE.md` (plus template directory markdown files).
#[must_use]
pub(crate) fn is_scoped_doc(rel: &str) -> bool {
    let is_md = Path::new(rel)
        .extension()
        .is_some_and(|e| e.eq_ignore_ascii_case("md"));
    matches!(
        rel,
        "README.md" | "CONTRIBUTING.md" | "AGENTS.md" | "SOUL.md"
    ) || (is_md
        && (rel.starts_with("docs/")
            || (rel.starts_with(".agents/skills/") && rel.ends_with("/SKILL.md"))
            || rel == ".github/PULL_REQUEST_TEMPLATE.md"
            || rel.starts_with(".github/PULL_REQUEST_TEMPLATE/")))
}

/// Extracts `channel = "..."` from `rust-toolchain.toml`.
pub(crate) fn extract_rust_toolchain_channel<'a>(
    toolchain_toml: &'a str,
    findings: &mut Vec<Finding>,
) -> Option<&'a str> {
    let re = resolve_re(
        &RUST_TOOLCHAIN_CHANNEL_RE,
        "RUST_TOOLCHAIN_CHANNEL_RE",
        findings,
    )?;
    re.captures(toolchain_toml)?.get(1).map(|m| m.as_str())
}

/// Flags temporal labels (`Wave N`, `Phase N`, `Sprint N`) in scoped documentation files,
/// ignoring fenced code blocks.
pub(crate) fn scan_temporal_labels(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    if !is_scoped_doc(rel) {
        return;
    }
    let Some(re) = resolve_re(&TEMPORAL_LABEL_RE, "TEMPORAL_LABEL_RE", findings) else {
        return;
    };
    let mut active_fence: Option<(u8, usize)> = None;
    for (idx, line) in text.lines().enumerate() {
        let trimmed = line.trim_start();
        if let Some((marker, min_len)) = active_fence {
            if super::minimal_markdown::is_fence_closer(trimmed, marker, min_len) {
                active_fence = None;
            }
            continue;
        }
        if let Some(fence) = super::minimal_markdown::parse_fence_opener(trimmed) {
            active_fence = Some(fence);
            continue;
        }
        for m in re.find_iter(line) {
            findings.push(Finding::error(
                rel,
                idx + 1,
                "doc-temporal-label",
                format!(
                    "Temporal label in docs: `{}` couples documentation to past sprint/wave history.",
                    m.as_str()
                ),
                "Describe current-state behavior directly without Wave/Phase/Sprint labels (see `AGENTS.md` invariant 4).",
            ));
        }
    }
}

fn is_subcommand_ident(s: &str) -> bool {
    let mut chars = s.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    first.is_ascii_alphabetic() && chars.all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
}

/// Validates `bistre-tool <subcommand>` invocations in shell fences or inline code spans
/// against the live `CLI_SUBCOMMANDS` table in `tools/bistre-tool/src/main.rs`.
pub(crate) fn scan_bistre_tool_subcommands(
    rel: &str,
    line_no: usize,
    snippet: &str,
    findings: &mut Vec<Finding>,
) {
    let tokens: Vec<&str> = snippet.split_whitespace().collect();
    for (idx, &tok) in tokens.iter().enumerate() {
        let cmd_tok = tok.trim_start_matches(['(', '[', '"', '\'']);
        let is_bistre_tool = cmd_tok == "bistre-tool" || cmd_tok.ends_with("/bistre-tool");
        if !is_bistre_tool {
            continue;
        }
        let Some(&raw_next) = tokens.get(idx + 1) else {
            continue;
        };
        let next = raw_next.trim_end_matches([',', '.', ';', ')', ']', '"', '\'']);
        if next.is_empty()
            || next.starts_with('-')
            || next.contains(['<', '>', '{', '}', '$', '*', '[', ']'])
            || !is_subcommand_ident(next)
        {
            continue;
        }
        if !CLI_SUBCOMMANDS.contains(&next) {
            findings.push(Finding::error(
                rel,
                line_no,
                "doc-bistre-tool-subcommand",
                format!(
                    "Unknown CLI subcommand: `bistre-tool {next}` is not in live `CLI_SUBCOMMANDS` ({}).",
                    CLI_SUBCOMMANDS.join(", ")
                ),
                "Update the command to a live subcommand in `tools/bistre-tool/src/main.rs` or remove the stale reference (see `docs/CI_RELEASE.md`).",
            ));
        }
    }
}

fn capture_first<'a>(
    re: &StaticRegex,
    name: &str,
    text: &'a str,
    findings: &mut Vec<Finding>,
) -> Option<(usize, &'a str)> {
    let compiled = resolve_re(re, name, findings)?;
    let caps = compiled.captures(text)?;
    let m = caps.get(1)?;
    Some((line_number_at(text, m.start()), m.as_str()))
}

fn check_readme_tool_version(
    readme: &str,
    label: &str,
    readme_re: &StaticRegex,
    readme_re_name: &str,
    expected: &str,
    source: &str,
    findings: &mut Vec<Finding>,
) {
    let Some((line, found)) = capture_first(readme_re, readme_re_name, readme, findings) else {
        findings.push(Finding::error(
            "README.md",
            1,
            "readme-toolchain-sync",
            format!(
                "Missing README toolchain pin: {label} version `{expected}` (from `{source}`) is absent from `README.md`."
            ),
            format!(
                "Document `{label} {expected}` in `README.md` matching `{source}` (see `docs/CI_RELEASE.md`)."
            ),
        ));
        return;
    };
    if found != expected {
        findings.push(Finding::error(
            "README.md",
            line,
            "readme-toolchain-sync",
            format!(
                "README toolchain drift: {label} version `{found}` differs from `{expected}` in `{source}`."
            ),
            format!(
                "Update the {label} version in `README.md` to `{expected}` to match `{source}` (see `docs/CI_RELEASE.md`)."
            ),
        ));
    }
}

/// Validates `README.md` Rust, Flutter, and Android NDK toolchain versions against
/// `rust-toolchain.toml` and `.github/workflows/ci.yml`.
pub(crate) fn verify_readme_toolchain_parity(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    let Some(readme) = idx.get("README.md") else {
        return;
    };
    let toolchain = idx.get("rust-toolchain.toml");
    if let Some(tc) = toolchain
        && let Some(expected_rust) = extract_rust_toolchain_channel(tc, findings)
    {
        check_readme_tool_version(
            readme,
            "Rust",
            &README_RUST_VERSION_RE,
            "README_RUST_VERSION_RE",
            expected_rust,
            "rust-toolchain.toml",
            findings,
        );
    }
    if let Some(ci_yml) = idx.get(".github/workflows/ci.yml") {
        if toolchain.is_none()
            && let Some((_, ci_rust)) =
                capture_first(&CI_RUST_VERSION_RE, "CI_RUST_VERSION_RE", ci_yml, findings)
        {
            check_readme_tool_version(
                readme,
                "Rust",
                &README_RUST_VERSION_RE,
                "README_RUST_VERSION_RE",
                ci_rust,
                ".github/workflows/ci.yml",
                findings,
            );
        }
        if let Some((_, expected_flutter)) = capture_first(
            &CI_FLUTTER_VERSION_RE,
            "CI_FLUTTER_VERSION_RE",
            ci_yml,
            findings,
        ) {
            check_readme_tool_version(
                readme,
                "Flutter",
                &README_FLUTTER_VERSION_RE,
                "README_FLUTTER_VERSION_RE",
                expected_flutter,
                ".github/workflows/ci.yml",
                findings,
            );
        }
        if let Some((_, expected_ndk)) = capture_first(
            &CI_ANDROID_NDK_VERSION_RE,
            "CI_ANDROID_NDK_VERSION_RE",
            ci_yml,
            findings,
        ) {
            check_readme_tool_version(
                readme,
                "Android NDK",
                &README_NDK_VERSION_RE,
                "README_NDK_VERSION_RE",
                expected_ndk,
                ".github/workflows/ci.yml",
                findings,
            );
        }
    }
}
