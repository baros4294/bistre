//! Canonical buzzword stem and inflection patterns shared across documentation,
//! UI/localization, and production/tooling code comment guards.

use std::sync::LazyLock;

use regex_lite::Regex;

/// Repo-relative path to this canonical buzzword definition file, skipped when
/// scanning `tools/bistre-tool/src/` comments for buzzwords.
pub(crate) const BUZZWORDS_SOURCE_REL: &str = "tools/bistre-tool/src/slop_checks/buzzwords.rs";

/// Core buzzword stems and inflections banned in docs, UI strings, and code comments.
/// Excludes domain/technical tokens (`magic`, `parity`, `unlock`, `elevated`) that
/// legitimately appear in binary protocol, vault, or surface-elevation code.
const CORE_BUZZWORD_TERMS: &[&str] = &[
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
    r"thin\s+(?:(?:flutter|cross-platform)\s+)?glass",
    r"flutter[\s-]+glass",
    r"soulful",
    r"carpet",
    r"bespoke",
    r"pill[\s-]+soup",
    r"soot-and-wash",
];

/// Additional terms banned in scoped documentation prose (`doc-technical-writing`)
/// outside inline code spans, fenced blocks, and `SOUL.md` file references.
const DOC_ONLY_TECHNICAL_WRITING_TERMS: &[&str] = &[
    r"unlock(?:s|ed|ing)?",
    r"magic(?:al)?",
    r"crisp",
    r"ai[\s-]+slop",
    r"anti[\s-]+slop",
    r"soul",
    r"atelier",
    r"box-in-box\s+soup",
    r"parity",
];

/// Marketing hype terms and phrases banned across UI strings, l10n catalogs, and docs.
const AI_MARKETING_TERMS: &[&str] = &[
    r"ai[- ]powered",
    r"supercharg(?:e|es|ed|ing)",
    r"seamless(?:ly)?",
    r"unlock(?:s|ed|ing)?\s+(?:the\s+power|your|full|new|endless|limitless)",
    r"elevat(?:e|es|ing)\s+your",
    r"revolutioniz(?:e|es|ed|ing)",
    r"effortless(?:ly)?",
    r"next[- ]gen",
    r"game[- ]chang(?:er|ers|ing)",
    r"delv(?:e|es|ed|ing)",
    r"tapestr(?:y|ies)",
    r"cutting[- ]edge",
    r"streamline\s+your\s+workflow",
    r"empowers?\s+you\s+to",
    r"everything\s+you\s+need",
];

fn compile_word_alternation(groups: &[&[&str]]) -> Option<Regex> {
    let mut joined = String::from(r"(?i)\b(?:");
    let mut first = true;
    for group in groups {
        for term in *group {
            if !first {
                joined.push('|');
            }
            joined.push_str(term);
            first = false;
        }
    }
    joined.push_str(r")\b");
    match Regex::new(&joined) {
        Ok(re) => Some(re),
        Err(_) => None,
    }
}

static CODE_BUZZWORD_RE: LazyLock<Option<Regex>> =
    LazyLock::new(|| compile_word_alternation(&[CORE_BUZZWORD_TERMS]));

static TECHNICAL_WRITING_BANNED_RE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    compile_word_alternation(&[CORE_BUZZWORD_TERMS, DOC_ONLY_TECHNICAL_WRITING_TERMS])
});

static AI_MARKETING_RE: LazyLock<Option<Regex>> =
    LazyLock::new(|| compile_word_alternation(&[AI_MARKETING_TERMS]));

pub(crate) fn code_buzzword_re() -> Option<&'static Regex> {
    CODE_BUZZWORD_RE.as_ref()
}

pub(crate) fn technical_writing_banned_re() -> Option<&'static Regex> {
    TECHNICAL_WRITING_BANNED_RE.as_ref()
}

pub(crate) fn ai_marketing_re() -> Option<&'static Regex> {
    AI_MARKETING_RE.as_ref()
}
