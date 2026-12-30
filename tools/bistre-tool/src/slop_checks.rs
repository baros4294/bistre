//! Anti-AI-slop guards for UI copy, docs, code comments, and deprecated compatibility shims.

use std::path::Path;
use std::sync::LazyLock;

use regex_lite::Regex;

use crate::Finding;
use crate::scan_util::{StaticRegex, is_prod_dart_file, is_prod_rust_crate_file, resolve_re};

pub(crate) static AI_MARKETING_RE: StaticRegex = LazyLock::new(|| {
    Regex::new(concat!(
        "(?i)\\b(?:",
        "ai[- ]powered|",
        "supercharg(?:e|es|ed|ing)|",
        "seamless(?:ly)?|",
        "unlock(?:s|ed|ing)?\\s+(?:the\\s+power|your|full|new|endless|limitless)|",
        "elevat(?:e|es|ing)\\s+your|",
        "revolutioniz(?:e|es|ed|ing)|",
        "effortless(?:ly)?|",
        "next[- ]gen|",
        "game[- ]chang(?:er|ing)|",
        "delv(?:e|es|ed|ing)|",
        "tapestry|",
        "cutting[- ]edge|",
        "streamline\\s+your\\s+workflow|",
        "empowers?\\s+you\\s+to|",
        "everything\\s+you\\s+need",
        ")\\b"
    ))
});

pub(crate) static INSTRUCTIONAL_FILLER_RE: StaticRegex = LazyLock::new(|| {
    Regex::new(concat!(
        "(?i)\\b(?:",
        "click\\s+here\\s+to|",
        "tap\\s+here\\s+to|",
        "allows?\\s+you\\s+to|",
        "this\\s+lets\\s+you|",
        "here\\s+you\\s+can|",
        "use\\s+this\\s+to",
        ")\\b"
    ))
});

pub(crate) static LLM_NARRATION_RE: StaticRegex = LazyLock::new(|| {
    Regex::new(concat!(
        "(?i)^(?:",
        "here\\s+we\\s+|",
        "now\\s+we\\s+|",
        "step\\s+\\d+:|",
        "in\\s+a\\s+real\\s+implementation|",
        "placeholder\\s+for\\b|",
        "for\\s+now,\\s+we\\b|",
        "feel\\s+free\\s+to\\b|",
        "helper\\s+function\\s+to\\b",
        ")"
    ))
});

pub(crate) static DEAD_COMPAT_COMMENT_RE: StaticRegex = LazyLock::new(|| {
    Regex::new(concat!(
        "(?i)\\b(?:",
        "backwards?[\\s-]+compat(?:ible|ibility)?|",
        "legacy\\s+alias|",
        "kept\\s+for\\s+compatibility",
        ")\\b"
    ))
});

pub(crate) static CODE_BUZZWORD_RE: StaticRegex = LazyLock::new(|| {
    Regex::new(concat!(
        "(?i)\\b(?:",
        "me[\\s-]+too|",
        "breakthrough|",
        "editorial|",
        "polish|",
        "craftsmanship|",
        "elevate|",
        "delight|",
        "seamless|",
        "bespoke|",
        "soulful|",
        "world[\\s-]+class|",
        "cutting[\\s-]+edge|",
        "next[\\s-]+gen|",
        "game[\\s-]+changer",
        ")\\b"
    ))
});

/// Returns true if `text` contains a decorative emoji codepoint.
#[must_use]
pub fn contains_decorative_emoji(text: &str) -> bool {
    text.chars().any(|c| {
        let cp = c as u32;
        (0x1F300..=0x1FAFF).contains(&cp)
            || (0x1F000..=0x1F2FF).contains(&cp)
            || (0x2600..=0x26FF).contains(&cp)
            || (0x2700..=0x27BF).contains(&cp)
            || cp == 0xFE0F
    })
}

fn is_arb_file(rel: &str) -> bool {
    Path::new(rel)
        .extension()
        .is_some_and(|e| e.eq_ignore_ascii_case("arb"))
}

/// Scans a single localization catalog message value for decorative emoji,
/// AI marketing buzzwords, and redundant instructional filler.
pub fn scan_l10n_message(rel: &str, key: &str, msg: &str, findings: &mut Vec<Finding>) {
    if contains_decorative_emoji(msg) {
        findings.push(Finding::error(
            rel,
            1,
            "no-decorative-emoji",
            format!("Decorative emoji found in localization key `{key}`."),
            "Remove decorative emoji and use pre-compiled `.vec` icons from `BistreUiIcon` (see `docs/UI_DESIGN.md`).",
        ));
    }
    if let Some(re) = resolve_re(&AI_MARKETING_RE, "AI_MARKETING_RE", findings)
        && let Some(m) = re.find(msg)
    {
        findings.push(Finding::error(
            rel,
            1,
            "no-ai-marketing-slop",
            format!(
                "AI marketing buzzword `{}` found in localization key `{key}`.",
                m.as_str()
            ),
            "Replace hype phrasing with plain, concrete words (see `SOUL.md` and `docs/UI_DESIGN.md`).",
        ));
    }
    if let Some(re) = resolve_re(
        &INSTRUCTIONAL_FILLER_RE,
        "INSTRUCTIONAL_FILLER_RE",
        findings,
    ) && let Some(m) = re.find(msg)
    {
        findings.push(Finding::error(
            rel,
            1,
            "no-instructional-filler",
            format!(
                "Redundant instructional filler `{}` found in localization key `{key}`.",
                m.as_str()
            ),
            "Communicate actions visually or name the action directly without filler (see `docs/UI_DESIGN.md` Show, Don't Tell).",
        ));
    }
}

/// Scans a tracked source, ARB, or documentation file for anti-AI-slop violations.
///
/// Dart decorative emoji and standalone left-border callout rules are enforced by
/// `bistre_forbid_ai_slop_chrome` in `tools/bistre_lints`; this scanner covers
/// localization files, documentation, comments, buzzwords, and deprecated shims.
pub fn scan_slop_file(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    let prod_rust = is_prod_rust_crate_file(rel);
    let prod_dart = is_prod_dart_file(rel);
    let arb = is_arb_file(rel);
    let doc_md = crate::doc_checks::is_scoped_doc(rel);

    if !(prod_rust || prod_dart || arb || doc_md) {
        return;
    }

    if prod_dart || arb {
        scan_ui_text_slop(rel, text, arb, findings);
    }
    if doc_md {
        scan_doc_marketing_slop(rel, text, findings);
    }
    if prod_rust || prod_dart {
        let scan_text = if prod_rust {
            crate::checks::strip_inline_cfg_test(text)
        } else {
            text
        };
        scan_code_comment_and_compat_slop(rel, scan_text, prod_rust, findings);
        scan_code_buzzwords(rel, scan_text, prod_rust, findings);
    }
}

fn scan_ui_text_slop(rel: &str, text: &str, check_emoji: bool, findings: &mut Vec<Finding>) {
    let marketing_re = resolve_re(&AI_MARKETING_RE, "AI_MARKETING_RE", findings);
    let filler_re = resolve_re(
        &INSTRUCTIONAL_FILLER_RE,
        "INSTRUCTIONAL_FILLER_RE",
        findings,
    );
    for (idx, line) in text.lines().enumerate() {
        let line_no = idx + 1;
        if check_emoji && contains_decorative_emoji(line) {
            findings.push(Finding::error(
                rel,
                line_no,
                "no-decorative-emoji",
                "Decorative emoji found in localization file.",
                "Remove decorative emoji and use pre-compiled `.vec` icons from `BistreUiIcon` (see `docs/UI_DESIGN.md`).",
            ));
        }
        if let Some(re) = marketing_re
            && let Some(m) = re.find(line)
        {
            findings.push(Finding::error(
                rel,
                line_no,
                "no-ai-marketing-slop",
                format!("AI marketing buzzword `{}` found in UI source.", m.as_str()),
                "Replace hype phrasing with plain, concrete words (see `SOUL.md` and `docs/UI_DESIGN.md`).",
            ));
        }
        if let Some(re) = filler_re
            && let Some(m) = re.find(line)
        {
            findings.push(Finding::error(
                rel,
                line_no,
                "no-instructional-filler",
                format!(
                    "Redundant instructional filler `{}` found in UI source.",
                    m.as_str()
                ),
                "Communicate actions visually or name the action directly without filler (see `docs/UI_DESIGN.md` Show, Don't Tell).",
            ));
        }
    }
}

fn scan_doc_marketing_slop(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    let Some(re) = resolve_re(&AI_MARKETING_RE, "AI_MARKETING_RE", findings) else {
        return;
    };
    for (idx, line) in text.lines().enumerate() {
        if let Some(m) = re.find(line) {
            findings.push(Finding::error(
                rel,
                idx + 1,
                "no-ai-marketing-slop",
                format!(
                    "AI marketing buzzword `{}` found in documentation.",
                    m.as_str()
                ),
                "Replace hype phrasing with plain, grounded engineering prose (see `SOUL.md`).",
            ));
        }
    }
}

fn extract_line_comment(line: &str) -> Option<&str> {
    let trimmed = line.trim_start();
    trimmed
        .strip_prefix("///")
        .or_else(|| trimmed.strip_prefix("//!"))
        .or_else(|| trimmed.strip_prefix("//"))
        .map(str::trim)
}

fn scan_code_comment_and_compat_slop(
    rel: &str,
    scan_text: &str,
    prod_rust: bool,
    findings: &mut Vec<Finding>,
) {
    let narration_re = resolve_re(&LLM_NARRATION_RE, "LLM_NARRATION_RE", findings);
    let compat_re = resolve_re(&DEAD_COMPAT_COMMENT_RE, "DEAD_COMPAT_COMMENT_RE", findings);
    for (idx, line) in scan_text.lines().enumerate() {
        let trimmed = line.trim();
        let line_no = idx + 1;

        if (prod_rust && trimmed.starts_with("#[deprecated"))
            || (!prod_rust
                && (trimmed.starts_with("@Deprecated") || trimmed.starts_with("@deprecated")))
        {
            findings.push(Finding::error(
                rel,
                line_no,
                "no-dead-compat-shim",
                "Deprecated compatibility shim found in sole-user fresh-install repository.",
                "Delete dead aliases and update callers directly instead of keeping deprecated shims (see `SOUL.md`).",
            ));
        }

        let Some(comment) = extract_line_comment(line) else {
            continue;
        };
        if let Some(re) = narration_re
            && re.is_match(comment)
        {
            findings.push(Finding::error(
                rel,
                line_no,
                "no-llm-narration-comment",
                format!("LLM narration comment detected: `// {comment}`."),
                "Delete narration filler or explain the non-obvious invariant/why directly.",
            ));
        }
        if let Some(re) = compat_re
            && let Some(m) = re.find(comment)
        {
            findings.push(Finding::error(
                rel,
                line_no,
                "no-dead-compat-shim",
                format!(
                    "Backward-compatibility shim phrasing `{}` found in sole-user fresh-install codebase.",
                    m.as_str()
                ),
                "Delete legacy compatibility shims or describe the canonical wire/data format directly (see `SOUL.md`).",
            ));
        }
    }
}

fn find_quoted_end(bytes: &[u8], start: usize, quote: u8) -> usize {
    let mut i = start;
    while let Some(&b) = bytes.get(i) {
        if b == b'\\' {
            i = (i + 2).min(bytes.len());
            continue;
        }
        if b == quote {
            return i;
        }
        i += 1;
    }
    bytes.len()
}

fn find_line_buzzword<'a>(
    line: &'a str,
    prod_rust: bool,
    in_block_comment: &mut bool,
    re: &Regex,
) -> Option<&'a str> {
    let bytes = line.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if *in_block_comment {
            let start = i;
            let end =
                line.get(start..)
                    .and_then(|rest| rest.find("*/"))
                    .map_or(bytes.len(), |off| {
                        *in_block_comment = false;
                        start + off
                    });
            if let Some(m) = line.get(start..end).and_then(|s| re.find(s)) {
                return Some(m.as_str());
            }
            i = if *in_block_comment {
                bytes.len()
            } else {
                end + 2
            };
            continue;
        }
        let Some(&b) = bytes.get(i) else {
            break;
        };
        if b == b'/' && bytes.get(i + 1) == Some(&b'/') {
            return line
                .get(i + 2..)
                .and_then(|s| re.find(s))
                .map(|m| m.as_str());
        }
        if b == b'/' && bytes.get(i + 1) == Some(&b'*') {
            *in_block_comment = true;
            i += 2;
            continue;
        }
        if prod_rust && b == b'\'' {
            if bytes.get(i + 1) == Some(&b'\\') && bytes.get(i + 3) == Some(&b'\'') {
                i += 4;
                continue;
            }
            if bytes.get(i + 2) == Some(&b'\'') {
                i += 3;
                continue;
            }
        }
        if b == b'"' || (!prod_rust && b == b'\'') {
            let str_start = i + 1;
            let str_end = find_quoted_end(bytes, str_start, b);
            if !prod_rust && let Some(m) = line.get(str_start..str_end).and_then(|s| re.find(s)) {
                return Some(m.as_str());
            }
            i = (str_end + 1).min(bytes.len());
            continue;
        }
        i += 1;
    }
    None
}

fn scan_code_buzzwords(rel: &str, scan_text: &str, prod_rust: bool, findings: &mut Vec<Finding>) {
    let Some(re) = resolve_re(&CODE_BUZZWORD_RE, "CODE_BUZZWORD_RE", findings) else {
        return;
    };
    let mut in_block_comment = false;
    for (idx, line) in scan_text.lines().enumerate() {
        if let Some(matched) = find_line_buzzword(line, prod_rust, &mut in_block_comment, re) {
            findings.push(Finding::error(
                rel,
                idx + 1,
                "no-buzzword-comment",
                format!("Forbidden technical-writing buzzword `{matched}` in production code comment or UI string."),
                "Replace buzzwords with plain, concrete technical descriptions (see `SOUL.md`).",
            ));
        }
    }
}
