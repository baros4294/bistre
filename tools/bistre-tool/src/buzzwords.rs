//! Canonical technical-writing and code-comment buzzword patterns for `bistre-tool`.
//!
//! Single source of truth shared across `doc_checks::hygiene`, `slop_checks`, and
//! `slop_checks::code_comments` so banned stems and inflections never drift.

use std::sync::LazyLock;

use regex_lite::Regex;

/// Repo-relative path of this canonical buzzword definition file, excluded from
/// self-matching when scanning `tools/bistre-tool/src/`.
pub(crate) const BUZZWORD_DEFINITION_FILE: &str = "tools/bistre-tool/src/buzzwords.rs";

/// Core buzzword stems and inflected forms banned across documentation, UI copy,
/// and production/tooling code comments.
const CORE_BUZZWORD_STEMS: &[&str] = &[
    r"me[\s-]+too",
    r"editorial",
    r"masterpiece",
    r"breakthroughs?",
    r"polish(?:ed|ing)?",
    r"craftsmanship",
    r"elevat(?:e|es|ing)",
    r"delight(?:s|ed|ful|ing)?",
    r"seamless(?:ly)?",
    r"world[\s-]+class",
    r"cutting[\s-]+edge",
    r"next[\s-]+gen",
    r"game[\s-]+chang(?:er|ers|ing)",
    r"paradigms?",
    r"synerg(?:y|ies|istic)",
    r"holistic(?:ally)?",
    r"leverag(?:e|es|ed|ing)",
    r"empower(?:s|ed|ing)?",
    r"revolutioniz(?:e|es|ed|ing)",
    r"supercharg(?:e|es|ed|ing)",
    r"turbocharg(?:e|es|ed|ing)",
    r"skyrocket(?:s|ed|ing)?",
    r"unleash(?:es|ed|ing)?",
    r"north[\s-]+star",
    r"tapestr(?:y|ies)",
    r"symphon(?:y|ies)",
    r"beacons?",
    r"extraordinary",
    r"step[\s-]+change",
    r"timeless",
    r"bespoke",
    r"soulful",
    r"ai[\s-]+powered",
    r"effortless(?:ly)?",
    r"delv(?:e|es|ed|ing)",
];

/// Context-qualified marketing phrases banned in docs, UI copy, and comments without
/// flagging technical strings such as `"Unlock vault"`.
const MARKETING_PHRASES: &[&str] = &[
    r"unlock(?:s|ed|ing)?\s+(?:the\s+power|your|full|new|endless|limitless)",
    r"streamline\s+your\s+workflow",
    r"everything\s+you\s+need",
];

/// Additional terms banned in scoped documentation prose but allowed in code comments
/// where they carry literal technical meanings (for example, `magic` bytes, `parity`
/// bits, `unlock` mutex/vault, or `SOUL.md` / lint rule descriptions).
const DOC_ONLY_TERMS: &[&str] = &[
    r"unlock(?:s|ed|ing)?",
    r"magic(?:al)?",
    r"crisp",
    r"ai[\s-]+slop",
    r"anti[\s-]+slop",
    r"thin\s+(?:(?:flutter|cross-platform)\s+)?glass",
    r"flutter[\s-]+glass",
    r"soul",
    r"carpet",
    r"atelier",
    r"box-in-box\s+soup",
    r"pill[\s-]+soup",
    r"soot-and-wash",
    r"parity",
];

fn build_word_boundary_regex(groups: &[&[&str]]) -> Option<Regex> {
    let mut pattern = String::from(r"(?i)\b(?:");
    let mut first = true;
    for group in groups {
        for term in *group {
            if !first {
                pattern.push('|');
            }
            pattern.push_str(term);
            first = false;
        }
    }
    pattern.push_str(r")\b");
    match Regex::new(&pattern) {
        Ok(re) => Some(re),
        Err(_) => None,
    }
}

static CODE_AND_UI_BUZZWORD_RE: LazyLock<Option<Regex>> =
    LazyLock::new(|| build_word_boundary_regex(&[CORE_BUZZWORD_STEMS, MARKETING_PHRASES]));

static DOC_TECHNICAL_WRITING_RE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    build_word_boundary_regex(&[CORE_BUZZWORD_STEMS, MARKETING_PHRASES, DOC_ONLY_TERMS])
});

/// Returns the unified buzzword regex for production/tooling code comments and UI copy.
#[must_use]
pub(crate) fn code_and_ui_buzzword_regex() -> Option<&'static Regex> {
    CODE_AND_UI_BUZZWORD_RE.as_ref()
}

/// Returns the unified technical-writing buzzword regex for scoped documentation files.
#[must_use]
pub(crate) fn doc_technical_writing_regex() -> Option<&'static Regex> {
    DOC_TECHNICAL_WRITING_RE.as_ref()
}
