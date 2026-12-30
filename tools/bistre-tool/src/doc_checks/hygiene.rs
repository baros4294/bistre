//! Scoped documentation hygiene guards: temporal-label ban, technical writing
//! buzzword ban, `bistre-tool` subcommand validation, README toolchain version
//! parity, and single-source MP4 walkthrough ffmpeg specification enforcement.

use std::path::Path;
use std::sync::LazyLock;

use regex_lite::Regex;

use super::minimal_markdown::{is_fence_closer, parse_fence_opener, strip_inline_code};
use crate::io_util::read_string_opt;
use crate::scan_util::{StaticRegex, line_number_at, resolve_re};
use crate::{CLI_SUBCOMMANDS, Finding};

const CANONICAL_MP4_DOC: &str = "docs/UI_DESIGN.md";
const CANONICAL_MP4_HEADING: &str = "## MP4 Walkthrough Verification";

const MP4_FFMPEG_MARKERS: &[&str] = &[
    "-c:v libx264",
    "-profile:v high",
    "-level:v 4.2",
    "-pix_fmt yuv420p",
    "-color_range pc",
    "-movflags +faststart",
    "out_color_matrix=bt709",
];

pub(crate) static TEMPORAL_LABEL_RE: StaticRegex =
    LazyLock::new(|| Regex::new(r"(?i)\b(?:wave|phase|sprint)\s+\d+\b"));

pub(crate) static TECHNICAL_WRITING_BANNED_RE: StaticRegex = LazyLock::new(|| {
    Regex::new(concat!(
        "(?i)\\b(?:",
        "me[\\s-]+too|",
        "editorial|",
        "masterpiece|",
        "breakthroughs?|",
        "polish(?:ed|ing)?|",
        "craftsmanship|",
        "elevat(?:e|es|ing)|",
        "delight(?:s|ed|ful|ing)?|",
        "seamless(?:ly)?|",
        "world[\\s-]+class|",
        "cutting[\\s-]+edge|",
        "next[\\s-]+gen|",
        "game[\\s-]+chang(?:er|ers|ing)|",
        "paradigms?|",
        "synerg(?:y|ies|istic)|",
        "holistic(?:ally)?|",
        "leverag(?:e|es|ed|ing)|",
        "empower(?:s|ed|ing)?|",
        "unlock(?:s|ed|ing)?|",
        "revolutioniz(?:e|es|ed|ing)|",
        "supercharg(?:e|es|ed|ing)|",
        "turbocharg(?:e|es|ed|ing)|",
        "skyrocket(?:s|ed|ing)?|",
        "unleash(?:es|ed|ing)?|",
        "north[\\s-]+star|",
        "tapestr(?:y|ies)|",
        "symphon(?:y|ies)|",
        "beacons?|",
        "extraordinary|",
        "step[\\s-]+change|",
        "magic(?:al)?|",
        "timeless|",
        "crisp|",
        "ai[\\s-]+slop|",
        "anti[\\s-]+slop|",
        "thin\\s+(?:(?:flutter|cross-platform)\\s+)?glass|",
        "flutter[\\s-]+glass|",
        "soul(?:ful)?|",
        "carpet|",
        "bespoke|",
        "atelier|",
        "box-in-box\\s+soup|",
        "pill[\\s-]+soup|",
        "soot-and-wash|",
        "parity",
        ")\\b"
    ))
});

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

/// Flags temporal labels (`Wave N`, `Phase N`, `Sprint N`) in scoped documentation files.
pub(crate) fn scan_temporal_labels(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    if !is_scoped_doc(rel) {
        return;
    }
    let Some(re) = resolve_re(&TEMPORAL_LABEL_RE, "TEMPORAL_LABEL_RE", findings) else {
        return;
    };
    for (idx, line) in text.lines().enumerate() {
        for m in re.find_iter(line) {
            findings.push(Finding::error(
                rel,
                idx + 1,
                "doc-temporal-label",
                format!("Forbidden temporal label `{}` in documentation.", m.as_str()),
                "Describe current-state behavior directly without Wave/Phase/Sprint labels (see `AGENTS.md` invariant 4).",
            ));
        }
    }
}

/// Flags banned buzzwords, marketing keywords, metaphors, and similes across
/// scoped documentation and skill files (outside YAML frontmatter, fenced code
/// blocks, inline code spans, and exact `SOUL.md` file path references).
pub(crate) fn scan_technical_writing(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    if !is_scoped_doc(rel) {
        return;
    }
    let Some(re) = resolve_re(
        &TECHNICAL_WRITING_BANNED_RE,
        "TECHNICAL_WRITING_BANNED_RE",
        findings,
    ) else {
        return;
    };
    let mut fence: Option<(u8, usize)> = None;
    let mut in_frontmatter = false;
    for (idx, line) in text.lines().enumerate() {
        let trimmed = line.trim_start();
        if idx == 0 && trimmed.trim_end() == "---" {
            in_frontmatter = true;
            continue;
        }
        if in_frontmatter {
            if trimmed.trim_end() == "---" {
                in_frontmatter = false;
            }
            continue;
        }
        if let Some((marker, min_len)) = fence {
            if is_fence_closer(trimmed, marker, min_len) {
                fence = None;
            }
            continue;
        }
        if let Some(opened) = parse_fence_opener(trimmed) {
            fence = Some(opened);
            continue;
        }
        let stripped = strip_inline_code(line);
        for m in re.find_iter(&stripped) {
            let matched = m.as_str();
            if matched.eq_ignore_ascii_case("soul")
                && stripped.get(m.end()..).is_some_and(|rest| {
                    rest.as_bytes()
                        .get(..3)
                        .is_some_and(|b| b.eq_ignore_ascii_case(b".md"))
                })
            {
                continue;
            }
            findings.push(Finding::error(
                rel,
                idx + 1,
                "doc-technical-writing",
                format!(
                    "Forbidden buzzword, marketing term, or figurative phrase `{matched}` in documentation."
                ),
                "Use concrete nouns, active voice, and direct technical terms (see `SOUL.md` and `CONTRIBUTING.md`).",
            ));
        }
    }
}

/// Flags verbatim MP4 ffmpeg encoding flag blocks outside the canonical
/// `## MP4 Walkthrough Verification` section of `docs/UI_DESIGN.md`.
pub(crate) fn scan_duplicate_mp4_ffmpeg_spec(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    if !is_scoped_doc(rel) {
        return;
    }
    let is_canonical_doc = rel == CANONICAL_MP4_DOC;
    let mut in_canonical_section = false;
    for (idx, line) in text.lines().enumerate() {
        let trimmed = line.trim();
        if is_canonical_doc && trimmed.starts_with("## ") {
            in_canonical_section = trimmed == CANONICAL_MP4_HEADING;
        }
        if is_canonical_doc && in_canonical_section {
            continue;
        }
        let hits = MP4_FFMPEG_MARKERS
            .iter()
            .filter(|&&marker| line.contains(marker))
            .count();
        if hits >= 2 {
            findings.push(Finding::error(
                rel,
                idx + 1,
                "doc-duplicate-mp4-spec",
                "Duplicated MP4 walkthrough ffmpeg flag block outside the canonical section.",
                format!(
                    "Keep the MP4 encoding specification single-sourced under `{CANONICAL_MP4_HEADING}` in `{CANONICAL_MP4_DOC}` and link to it instead."
                ),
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
                    "Unknown `bistre-tool {next}` subcommand (valid: {}).",
                    CLI_SUBCOMMANDS.join(", ")
                ),
                "Update the command to a live subcommand in `tools/bistre-tool/src/main.rs` or remove the stale reference.",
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
                "Missing {label} version in README.md (expected `{expected}` from `{source}`)."
            ),
            format!("Document `{label} {expected}` in `README.md` matching `{source}`."),
        ));
        return;
    };
    if found != expected {
        findings.push(Finding::error(
            "README.md",
            line,
            "readme-toolchain-sync",
            format!("README.md {label} version `{found}` differs from `{expected}` in `{source}`."),
            format!(
                "Update the {label} version in `README.md` to `{expected}` to match `{source}`."
            ),
        ));
    }
}

/// Validates `README.md` Rust, Flutter, and Android NDK toolchain versions against
/// `rust-toolchain.toml` and `.github/workflows/ci.yml`.
pub(crate) fn verify_readme_toolchain_parity(repo_root: &Path, findings: &mut Vec<Finding>) {
    let Some(readme) = read_string_opt(&repo_root.join("README.md")) else {
        return;
    };
    let toolchain = read_string_opt(&repo_root.join("rust-toolchain.toml"));
    if let Some(ref tc) = toolchain
        && let Some(expected_rust) = extract_rust_toolchain_channel(tc, findings)
    {
        check_readme_tool_version(
            &readme,
            "Rust",
            &README_RUST_VERSION_RE,
            "README_RUST_VERSION_RE",
            expected_rust,
            "rust-toolchain.toml",
            findings,
        );
    }
    if let Some(ci_yml) = read_string_opt(&repo_root.join(".github/workflows/ci.yml")) {
        if toolchain.is_none()
            && let Some((_, ci_rust)) =
                capture_first(&CI_RUST_VERSION_RE, "CI_RUST_VERSION_RE", &ci_yml, findings)
        {
            check_readme_tool_version(
                &readme,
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
            &ci_yml,
            findings,
        ) {
            check_readme_tool_version(
                &readme,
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
            &ci_yml,
            findings,
        ) {
            check_readme_tool_version(
                &readme,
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
