//! Permanent anti-AI-slop guards for UI copy, docs, comments, docstrings, and compatibility shims.

pub(crate) mod buzzwords;
mod code_comments;

use std::path::Path;
use std::sync::LazyLock;

use regex_lite::Regex;

use crate::Finding;

pub(super) fn compile_re(pat: &str) -> Option<Regex> {
    match Regex::new(pat) {
        Ok(re) => Some(re),
        Err(_) => None,
    }
}

static INSTRUCTIONAL_FILLER_RE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    compile_re(concat!(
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

fn is_prod_rust(rel: &str) -> bool {
    rel.starts_with("crates/")
        && Path::new(rel)
            .extension()
            .is_some_and(|e| e.eq_ignore_ascii_case("rs"))
        && !rel.contains("/tests/")
        && !rel.ends_with("_tests.rs")
}

fn is_prod_dart(rel: &str) -> bool {
    rel.starts_with("apps/bistre_app/lib/")
        && Path::new(rel)
            .extension()
            .is_some_and(|e| e.eq_ignore_ascii_case("dart"))
        && !rel.ends_with(".g.dart")
}

fn is_tooling_rust(rel: &str) -> bool {
    rel.starts_with("tools/bistre-tool/src/")
        && Path::new(rel)
            .extension()
            .is_some_and(|e| e.eq_ignore_ascii_case("rs"))
        && !rel.starts_with("tools/bistre-tool/src/tests/")
        && !rel.ends_with("_tests.rs")
        && rel != buzzwords::BUZZWORDS_SOURCE_REL
}

fn is_tooling_dart(rel: &str) -> bool {
    rel.starts_with("tools/bistre_lints/lib/")
        && Path::new(rel)
            .extension()
            .is_some_and(|e| e.eq_ignore_ascii_case("dart"))
        && !rel.ends_with(".g.dart")
}

fn is_tooling_script(rel: &str) -> bool {
    rel.starts_with(".github/scripts/")
        && Path::new(rel)
            .extension()
            .is_some_and(|e| e.eq_ignore_ascii_case("py") || e.eq_ignore_ascii_case("sh"))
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
    if let Some(re) = buzzwords::ai_marketing_re()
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
    if let Some(re) = INSTRUCTIONAL_FILLER_RE.as_ref()
        && let Some(m) = re.find(msg)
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

/// Scans a tracked source, tooling, ARB, or documentation file for anti-AI-slop violations.
pub fn scan_slop_file(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    let prod_rust = is_prod_rust(rel);
    let prod_dart = is_prod_dart(rel);
    let tooling_rust = is_tooling_rust(rel);
    let tooling_dart = is_tooling_dart(rel);
    let tooling_script = is_tooling_script(rel);
    let arb = is_arb_file(rel);
    let doc_md = crate::doc_checks::is_scoped_doc(rel);

    if !(prod_rust || prod_dart || tooling_rust || tooling_dart || tooling_script || arb || doc_md)
    {
        return;
    }

    if prod_dart || arb {
        scan_ui_text_slop(rel, text, findings);
    }
    if doc_md {
        scan_doc_marketing_slop(rel, text, findings);
    }
    if prod_rust || prod_dart {
        code_comments::scan_code_comment_and_compat_slop(rel, text, prod_rust, findings);
        code_comments::scan_code_buzzwords(rel, text, prod_rust, prod_dart, findings);
        crate::slop_parrot::scan_parrot_docstrings(rel, text, prod_rust, findings);
    }
    if tooling_rust || tooling_dart {
        code_comments::scan_code_buzzwords(rel, text, tooling_rust, false, findings);
    }
    if tooling_script {
        code_comments::scan_script_buzzwords(rel, text, findings);
    }
}

fn scan_ui_text_slop(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    for (idx, line) in text.lines().enumerate() {
        let line_no = idx + 1;
        if contains_decorative_emoji(line) {
            findings.push(Finding::error(
                rel,
                line_no,
                "no-decorative-emoji",
                "Decorative emoji found in UI source or localization file.",
                "Remove decorative emoji and use pre-compiled `.vec` icons from `BistreUiIcon` (see `docs/UI_DESIGN.md`).",
            ));
        }
        if let Some(re) = buzzwords::ai_marketing_re()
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
        if let Some(re) = INSTRUCTIONAL_FILLER_RE.as_ref()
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
    let Some(re) = buzzwords::ai_marketing_re() else {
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
