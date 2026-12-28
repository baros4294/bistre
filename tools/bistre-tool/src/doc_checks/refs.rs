//! `just` recipe parsing, inline code span extraction, repo path validation,
//! stale spec/legacy/retired Dart ref scanning, and `AGENTS.md` budget checks.

use std::path::Path;
use std::sync::LazyLock;

use regex_lite::Regex;

use super::cli_flags::{
    DEMO_MP4_SCRIPT_REL, parse_argparse_long_flags, parse_justfile_recipes,
    scan_demo_mp4_cli_flags_in_line, scan_just_invocations,
};
use super::{collect_doc_files, collect_workflow_files, scan_bistre_tool_subcommands};
use crate::Finding;
use crate::io_util::read_string_opt;

static STALE_SPEC_REF_RE: LazyLock<Option<Regex>> =
    LazyLock::new(
        || match Regex::new(r"(?i)\b(?:spec\s+\d+|adr-\d+|docs/specs)\b") {
            Ok(re) => Some(re),
            Err(_) => None,
        },
    );

static STALE_LEGACY_REF_RE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    let pat = r"(?i)\b(?:frb|flutter_rust_bridge|layout_mode|bistre[-_]lint[-_]ast|imara[-_]diff|tracing[-_]subscriber|dartstreamfallback|streaming_markdown_fallback|stripmarkdownsnippet|wire_stream_blocks|wire_stream_gemini)\b";
    match Regex::new(pat) {
        Ok(re) => Some(re),
        Err(_) => None,
    }
});

static STALE_WORKFLOW_OR_CLI_REF_RE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    match Regex::new(r"(?i)(?:\b(?:mutants\.yml|nightly-fuzz\.yml)\b|--max-bytes\b)") {
        Ok(re) => Some(re),
        Err(_) => None,
    }
});

static RETIRED_DART_REF_RE: LazyLock<Option<Regex>> =
    LazyLock::new(|| match Regex::new(r"(?i)\bstripmarkdownsnippet\b") {
        Ok(re) => Some(re),
        Err(_) => None,
    });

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

fn scan_stale_spec_refs(rel: &str, line_no: usize, line: &str, findings: &mut Vec<Finding>) {
    let Some(re) = STALE_SPEC_REF_RE.as_ref() else {
        return;
    };
    for m in re.find_iter(line) {
        findings.push(Finding::error(
            rel,
            line_no,
            "doc-stale-spec-ref",
            format!("Deleted internal spec/ADR citation `{}`.", m.as_str()),
            "Remove deleted Spec/ADR or `docs/specs` citations and link canonical docs (`docs/ARCHITECTURE.md`, `docs/UI_DESIGN.md`, `docs/PROVIDERS_AND_AGENT.md`, `docs/CI_AND_RELEASE.md`) instead.",
        ));
    }
}

fn retired_ref_fix_hint(matched: &str) -> &'static str {
    let lower = matched.to_ascii_lowercase();
    match lower.as_str() {
        "frb" | "flutter_rust_bridge" => {
            "Bistre uses a direct `dart:ffi` C ABI bridge (`crates/bistre-ffi/src/c_abi/`); update the reference (see `docs/ARCHITECTURE.md` and `docs/CI_AND_RELEASE.md`)."
        }
        "layout_mode" => {
            "Bistre uses the Living Folio reading stream without `layout_mode`; update or remove the reference (see `docs/UI_DESIGN.md`)."
        }
        "imara-diff" | "imara_diff" => {
            "Bistre uses the built-in pure-Rust unified diff formatter (`crates/bistre-core/src/tools/diff.rs`) without `imara-diff`; update or remove the reference (see `docs/PROVIDERS_AND_AGENT.md`)."
        }
        "tracing-subscriber" | "tracing_subscriber" => {
            "Bistre uses a direct `tracing` subscriber in `crates/bistre-daemon/src/log_init.rs` without `tracing-subscriber`; update or remove the reference (see `docs/ARCHITECTURE.md`)."
        }
        "dartstreamfallback" | "streaming_markdown_fallback" => {
            "Streaming Markdown projection is owned by Rust (`bistre_protocol::StreamFrameProjector` via `StreamingMarkdownTracker`); remove retired Dart fallback references (see `docs/ARCHITECTURE.md`)."
        }
        "stripmarkdownsnippet" => {
            "Search-snippet Markdown stripping is owned by Rust (`bistre_protocol::strip_markdown_snippet` via `build_search_snippet`); remove retired Dart `stripMarkdownSnippet` references (see `docs/ARCHITECTURE.md`)."
        }
        "wire_stream_blocks" | "wire_stream_gemini" => {
            "Provider SSE decoding was consolidated into `crates/bistre-core/src/providers/wire_stream.rs` and `wire_decode_*.rs`; update or remove the reference (see `docs/PROVIDERS_AND_AGENT.md`)."
        }
        "mutants.yml" | "nightly-fuzz.yml" => {
            "Workflows `mutants.yml` and `nightly-fuzz.yml` were retired and removed; update or remove the stale workflow reference (see `docs/CI_AND_RELEASE.md`)."
        }
        "--max-bytes" => {
            "`tools/assemble_demo_mp4.py` always encodes at visually lossless `-crf 1` with no file-size cap and does not accept `--max-bytes`; remove the stale CLI flag reference."
        }
        _ => {
            "AST and hygiene checks were consolidated into `tools/bistre-tool` (`just check`); update the reference (see `docs/CI_AND_RELEASE.md`)."
        }
    }
}

fn scan_stale_legacy_refs(rel: &str, line_no: usize, line: &str, findings: &mut Vec<Finding>) {
    let Some(re) = STALE_LEGACY_REF_RE.as_ref() else {
        return;
    };
    let bytes = line.as_bytes();
    for m in re.find_iter(line) {
        if m.as_str().eq_ignore_ascii_case("frb")
            && (m.start().checked_sub(1).and_then(|i| bytes.get(i)) == Some(&b'-')
                || bytes.get(m.end()) == Some(&b'-'))
        {
            continue;
        }
        findings.push(Finding::error(
            rel,
            line_no,
            "doc-stale-ref",
            format!(
                "Retired legacy identifier `{}` in documentation.",
                m.as_str()
            ),
            retired_ref_fix_hint(m.as_str()),
        ));
    }
}

fn is_cli_flag_boundary_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'-' || b == b'_'
}

fn scan_stale_workflow_or_cli_refs(
    rel: &str,
    line_no: usize,
    line: &str,
    findings: &mut Vec<Finding>,
) {
    let Some(re) = STALE_WORKFLOW_OR_CLI_REF_RE.as_ref() else {
        return;
    };
    let bytes = line.as_bytes();
    for m in re.find_iter(line) {
        if m.as_str().eq_ignore_ascii_case("--max-bytes")
            && (m
                .start()
                .checked_sub(1)
                .and_then(|i| bytes.get(i))
                .is_some_and(|&b| is_cli_flag_boundary_byte(b))
                || bytes
                    .get(m.end())
                    .is_some_and(|&b| is_cli_flag_boundary_byte(b)))
        {
            continue;
        }
        findings.push(Finding::error(
            rel,
            line_no,
            "doc-stale-ref",
            format!(
                "Retired workflow or removed CLI flag `{}` referenced in `{rel}`.",
                m.as_str()
            ),
            retired_ref_fix_hint(m.as_str()),
        ));
    }
}

/// Flags retired Dart-side Markdown snippet helpers in `apps/bistre_app/**/*.dart`.
pub(crate) fn scan_retired_dart_refs(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    if !rel.starts_with("apps/bistre_app/")
        || !Path::new(rel)
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("dart"))
    {
        return;
    }
    let Some(re) = RETIRED_DART_REF_RE.as_ref() else {
        return;
    };
    for (idx, line) in text.lines().enumerate() {
        for m in re.find_iter(line) {
            findings.push(Finding::error(
                rel,
                idx + 1,
                "dart-retired-ref",
                format!(
                    "Retired Dart identifier `{}` must not be reintroduced.",
                    m.as_str()
                ),
                retired_ref_fix_hint(m.as_str()),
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

/// Verifies `just <recipe>` commands, explicit repo-relative paths in backticks,
/// absence of deleted internal spec/ADR or retired legacy citations, and the
/// `AGENTS.md` size/line budget across `AGENTS.md`, `SOUL.md`, `README.md`,
/// `CONTRIBUTING.md`, `SECURITY.md`, `THIRD_PARTY_NOTICES.md`, `docs/*.md`,
/// and `.agents/skills/*/SKILL.md`.
pub fn check_doc_refs(repo_root: &Path, findings: &mut Vec<Finding>) {
    let recipes = read_string_opt(&repo_root.join("justfile")).map(|t| parse_justfile_recipes(&t));
    let demo_mp4_flags = read_string_opt(&repo_root.join(DEMO_MP4_SCRIPT_REL))
        .map(|t| parse_argparse_long_flags(&t));
    for rel in collect_doc_files(repo_root) {
        let Some(text) = read_string_opt(&repo_root.join(&rel)) else {
            continue;
        };
        check_agents_md_budget(&rel, &text, findings);
        let mut in_fence = false;
        let mut fence_shell = false;
        for (idx, line) in text.lines().enumerate() {
            let line_no = idx + 1;
            scan_stale_spec_refs(&rel, line_no, line, findings);
            scan_stale_legacy_refs(&rel, line_no, line, findings);
            scan_stale_workflow_or_cli_refs(&rel, line_no, line, findings);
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
                    if let Some(ref set) = recipes {
                        scan_just_invocations(&rel, line_no, trimmed, set, findings);
                    }
                    scan_bistre_tool_subcommands(&rel, line_no, trimmed, findings);
                    if let Some(ref flags) = demo_mp4_flags {
                        scan_demo_mp4_cli_flags_in_line(
                            &rel, line_no, trimmed, true, flags, findings,
                        );
                    }
                }
                continue;
            }
            if let Some(ref flags) = demo_mp4_flags {
                scan_demo_mp4_cli_flags_in_line(&rel, line_no, line, false, flags, findings);
            }
            for span in extract_inline_code_spans(line) {
                if let Some(ref set) = recipes {
                    scan_just_invocations(&rel, line_no, span, set, findings);
                }
                scan_bistre_tool_subcommands(&rel, line_no, span, findings);
                scan_repo_paths(&rel, line_no, repo_root, span, findings);
            }
        }
    }
    for rel in collect_workflow_files(repo_root) {
        let Some(text) = read_string_opt(&repo_root.join(&rel)) else {
            continue;
        };
        for (idx, line) in text.lines().enumerate() {
            scan_stale_workflow_or_cli_refs(&rel, idx + 1, line, findings);
        }
    }
}
