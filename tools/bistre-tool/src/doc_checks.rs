//! Documentation link, `just` recipe, and repository path checks for `bistre-tool`.

use std::collections::BTreeSet;
use std::path::Path;
use std::sync::LazyLock;

use regex_lite::Regex;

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

static RETIRED_DART_REF_RE: LazyLock<Option<Regex>> =
    LazyLock::new(|| match Regex::new(r"(?i)\bstripmarkdownsnippet\b") {
        Ok(re) => Some(re),
        Err(_) => None,
    });

const AGENTS_MD_MAX_LINES: usize = 70;
const AGENTS_MD_MAX_BYTES: usize = 7000;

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

/// Parses recipe names and aliases defined in a root `justfile`.
pub(crate) fn parse_justfile_recipes(text: &str) -> BTreeSet<String> {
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

fn scan_just_invocations(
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
            "Bistre uses a direct `dart:ffi` C ABI bridge (`crates/bistre-ffi/src/c_abi.rs`); update the reference (see `docs/ARCHITECTURE.md` and `docs/CI_AND_RELEASE.md`)."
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

fn check_agents_md_budget(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    if rel != "AGENTS.md" {
        return;
    }
    let line_count = text.lines().count();
    let byte_count = text.len();
    if line_count > AGENTS_MD_MAX_LINES || byte_count > AGENTS_MD_MAX_BYTES {
        findings.push(Finding::error(
            rel,
            1,
            "agents-md-budget",
            format!(
                "AGENTS.md exceeds budget ({line_count} lines, {byte_count} bytes; limit <= {AGENTS_MD_MAX_LINES} lines and <= {AGENTS_MD_MAX_BYTES} bytes)."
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
                if fence_shell
                    && !trimmed.starts_with('#')
                    && let Some(ref set) = recipes
                {
                    scan_just_invocations(&rel, line_no, trimmed, set, findings);
                }
                continue;
            }
            for span in extract_inline_code_spans(line) {
                if let Some(ref set) = recipes {
                    scan_just_invocations(&rel, line_no, span, set, findings);
                }
                scan_repo_paths(&rel, line_no, repo_root, span, findings);
            }
        }
    }
}

const MINIMAL_MD_FIX_HINT: &str = "Use plain paragraphs, simple bullet lists, # / ## / ### headings, and inline code only when needed (see AGENTS.md and CONTRIBUTING.md).";

fn is_minimal_markdown_doc(rel: &str) -> bool {
    matches!(rel, "AGENTS.md" | "CONTRIBUTING.md" | "SOUL.md")
        || (rel.starts_with("docs/")
            && Path::new(rel)
                .extension()
                .is_some_and(|ext| ext.eq_ignore_ascii_case("md")))
}

fn parse_fence_opener(trimmed: &str) -> Option<(u8, usize)> {
    let first = *trimmed.as_bytes().first()?;
    if first != b'`' && first != b'~' {
        return None;
    }
    let count = trimmed.bytes().take_while(|&b| b == first).count();
    if count < 3 {
        return None;
    }
    if first == b'`'
        && trimmed
            .as_bytes()
            .get(count..)
            .is_some_and(|rest| rest.contains(&b'`'))
    {
        return None;
    }
    Some((first, count))
}

fn is_fence_closer(trimmed: &str, marker: u8, min_len: usize) -> bool {
    let count = trimmed.bytes().take_while(|&b| b == marker).count();
    count >= min_len
        && trimmed
            .as_bytes()
            .get(count..)
            .is_none_or(|rest| rest.iter().all(u8::is_ascii_whitespace))
}

fn strip_inline_code(line: &str) -> String {
    let bytes = line.as_bytes();
    let mut out = String::with_capacity(line.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes.get(i) != Some(&b'`') {
            if let Some(ch) = line.get(i..).and_then(|s| s.chars().next()) {
                out.push(ch);
                i += ch.len_utf8();
            } else {
                break;
            }
            continue;
        }
        let open_start = i;
        while bytes.get(i) == Some(&b'`') {
            i += 1;
        }
        let ticks = i - open_start;
        let mut scan = i;
        let mut close_end = None;
        while scan < bytes.len() {
            if bytes.get(scan) == Some(&b'`') {
                let run_start = scan;
                while bytes.get(scan) == Some(&b'`') {
                    scan += 1;
                }
                if scan - run_start == ticks {
                    close_end = Some(scan);
                    break;
                }
            } else {
                scan += 1;
            }
        }
        if let Some(end) = close_end {
            out.push('x');
            i = end;
        } else if let Some(raw_ticks) = line.get(open_start..i) {
            out.push_str(raw_ticks);
        }
    }
    out
}

fn is_heading_level_4_plus(trimmed: &str) -> bool {
    let hashes = trimmed.bytes().take_while(|&b| b == b'#').count();
    hashes >= 4
        && trimmed
            .as_bytes()
            .get(hashes)
            .is_none_or(|b| *b == b' ' || *b == b'\t')
}

fn is_blockquote_line(trimmed: &str) -> bool {
    trimmed == ">"
        || trimmed.starts_with("> ")
        || trimmed.starts_with(">\t")
        || trimmed.starts_with(">>")
}

fn is_table_line(trimmed: &str) -> bool {
    if !trimmed.contains('|') {
        return false;
    }
    let pipe_count = trimmed.bytes().filter(|&b| b == b'|').count();
    if trimmed.starts_with('|') && pipe_count >= 2 {
        return true;
    }
    let has_dash = trimmed.bytes().any(|b| b == b'-');
    has_dash
        && trimmed
            .bytes()
            .all(|b| matches!(b, b'|' | b'-' | b':' | b' ' | b'\t'))
}

fn strip_leading_bullet(trimmed: &str) -> &str {
    for prefix in ["- ", "* ", "+ ", "-\t", "*\t", "+\t"] {
        if let Some(rest) = trimmed.strip_prefix(prefix) {
            return rest.trim_start();
        }
    }
    trimmed
}

fn is_word_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric()
}

fn has_double_delim_emphasis(bytes: &[u8], delim: u8, word_bounded: bool) -> bool {
    let mut i = 0;
    while i + 2 < bytes.len() {
        let is_pair = bytes.get(i) == Some(&delim) && bytes.get(i + 1) == Some(&delim);
        let left_ok = !word_bounded
            || i.checked_sub(1)
                .and_then(|p| bytes.get(p))
                .is_none_or(|&b| !is_word_byte(b));
        let open_inner_ok = bytes
            .get(i + 2)
            .is_some_and(|&b| !b.is_ascii_whitespace() && b != delim);
        if is_pair && left_ok && open_inner_ok {
            let mut j = i + 3;
            while j + 1 < bytes.len() {
                if bytes.get(j) == Some(&delim)
                    && bytes.get(j + 1) == Some(&delim)
                    && bytes.get(j - 1).is_some_and(|&b| !b.is_ascii_whitespace())
                    && (!word_bounded || bytes.get(j + 2).is_none_or(|&b| !is_word_byte(b)))
                {
                    return true;
                }
                j += 1;
            }
        }
        i += 1;
    }
    false
}

fn has_single_delim_emphasis(bytes: &[u8], delim: u8, word_bounded: bool) -> bool {
    let mut i = 0;
    while i + 1 < bytes.len() {
        let is_single = bytes.get(i) == Some(&delim)
            && i.checked_sub(1)
                .and_then(|p| bytes.get(p))
                .is_none_or(|&b| b != delim)
            && bytes.get(i + 1).is_none_or(|&b| b != delim);
        let left_ok = !word_bounded
            || i.checked_sub(1)
                .and_then(|p| bytes.get(p))
                .is_none_or(|&b| !is_word_byte(b));
        let open_inner_ok = bytes.get(i + 1).is_some_and(|&b| !b.is_ascii_whitespace());
        if is_single && left_ok && open_inner_ok {
            let mut j = i + 2;
            while j < bytes.len() {
                let close_single = bytes.get(j) == Some(&delim)
                    && bytes
                        .get(j - 1)
                        .is_some_and(|&b| b != delim && !b.is_ascii_whitespace())
                    && bytes.get(j + 1).is_none_or(|&b| b != delim);
                let right_ok = !word_bounded || bytes.get(j + 1).is_none_or(|&b| !is_word_byte(b));
                if close_single && right_ok {
                    return true;
                }
                j += 1;
            }
        }
        i += 1;
    }
    false
}

fn check_minimal_markdown_line(rel: &str, line_no: usize, line: &str, findings: &mut Vec<Finding>) {
    let trimmed = line.trim_start();
    if is_heading_level_4_plus(trimmed) {
        findings.push(Finding::error(
            rel,
            line_no,
            "doc-minimal-markdown",
            "Forbidden level-4+ heading (`####` or deeper) in core documentation.",
            MINIMAL_MD_FIX_HINT,
        ));
    }
    if is_blockquote_line(trimmed) {
        findings.push(Finding::error(
            rel,
            line_no,
            "doc-minimal-markdown",
            "Forbidden Markdown blockquote (`> ...`) in core documentation.",
            MINIMAL_MD_FIX_HINT,
        ));
    }
    let stripped = strip_inline_code(line);
    let stripped_trimmed = stripped.trim();
    if is_table_line(stripped_trimmed) {
        findings.push(Finding::error(
            rel,
            line_no,
            "doc-minimal-markdown",
            "Forbidden Markdown table (`| ... |`) in core documentation.",
            MINIMAL_MD_FIX_HINT,
        ));
    }
    let body_bytes = strip_leading_bullet(stripped.trim_start()).as_bytes();
    if has_double_delim_emphasis(body_bytes, b'*', false)
        || has_double_delim_emphasis(body_bytes, b'_', true)
    {
        findings.push(Finding::error(
            rel,
            line_no,
            "doc-minimal-markdown",
            "Forbidden Markdown bold (`**...**` or `__...__`) in core documentation.",
            MINIMAL_MD_FIX_HINT,
        ));
    }
    if has_single_delim_emphasis(body_bytes, b'*', false)
        || has_single_delim_emphasis(body_bytes, b'_', true)
    {
        findings.push(Finding::error(
            rel,
            line_no,
            "doc-minimal-markdown",
            "Forbidden Markdown italic (`*...*` or `_..._`) in core documentation.",
            MINIMAL_MD_FIX_HINT,
        ));
    }
}

/// Enforces minimal markdown formatting (no bold, italic, tables, blockquotes,
/// or level-4+ headings outside fenced code blocks and inline code spans) on
/// `AGENTS.md`, `CONTRIBUTING.md`, `SOUL.md`, and `docs/*.md`.
pub(crate) fn scan_minimal_markdown(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    if !is_minimal_markdown_doc(rel) {
        return;
    }
    let mut fence: Option<(u8, usize)> = None;
    for (idx, line) in text.lines().enumerate() {
        let trimmed = line.trim_start();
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
        check_minimal_markdown_line(rel, idx + 1, line, findings);
    }
}
