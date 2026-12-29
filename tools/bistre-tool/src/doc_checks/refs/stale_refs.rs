//! Stale spec/ADR, retired legacy identifier, workflow/CLI flag, and retired
//! Dart helper reference scanners.

use std::path::Path;
use std::sync::LazyLock;

use regex_lite::Regex;

use crate::Finding;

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

pub(super) fn scan_stale_spec_refs(
    rel: &str,
    line_no: usize,
    line: &str,
    findings: &mut Vec<Finding>,
) {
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
            "Provider SSE decoding was consolidated into `crates/bistre-core/src/providers/wire_stream/` and `wire_decode_*.rs`; update or remove the reference (see `docs/PROVIDERS_AND_AGENT.md`)."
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

pub(super) fn scan_stale_legacy_refs(
    rel: &str,
    line_no: usize,
    line: &str,
    findings: &mut Vec<Finding>,
) {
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

pub(super) fn scan_stale_workflow_or_cli_refs(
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
