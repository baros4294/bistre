//! Allocation-free text rules (prose/emoji, external mentions, credentials, and
//! hardcoded models/brands) invoked by `workspace_scan`.

use crate::Finding;
use crate::checks::{find_banned_brand, is_hardcoded_model_literal};
use crate::workspace_scan::{BANNED_ARTIFACT_EXTS, BINARY_ASSET_EXTS, EXACT_GENERATED_FILES};

const PROSE_SELF_FILES: &[&str] = &[
    "tools/bistre-lint-ast/src/workspace_scan.rs",
    "tools/bistre-lint-ast/src/workspace_text_rules.rs",
    "tools/bistre-lint-ast/src/tests.rs",
    "tools/bistre-lint-ast/src/guard/guard_tests.rs",
    "tools/bistre-lint-ast/src/guard/guard_precommit_tests.rs",
];

const SIMPLE_SLOP_WORDS: &[&str] = &[
    "seamless",
    "seamlessly",
    "effortless",
    "effortlessly",
    "delve",
    "delves",
    "delved",
    "delving",
    "supercharge",
    "supercharges",
    "supercharged",
    "supercharging",
    "unleash",
    "unleashes",
    "unleashed",
    "unleashing",
    "leverage",
    "leverages",
    "leveraged",
    "leveraging",
    "utilize",
    "utilizes",
    "utilized",
    "utilizing",
    "utilization",
    "robust",
    "robustly",
    "robustness",
    "bulletproof",
    "blazing",
    "blazingly",
    "tapestry",
    "streamline",
    "streamlines",
    "streamlined",
    "streamlining",
    "empower",
    "empowers",
    "empowered",
    "empowering",
    "holistic",
    "holistically",
    "synergy",
    "synergies",
    "synergistic",
    "paradigm",
    "meticulous",
    "meticulously",
    "gamechanger",
    "gamechangers",
];

const HYPHENATED_SLOP_WORDS: &[&str] = &[
    "world-class",
    "cutting-edge",
    "state-of-the-art",
    "best-in-class",
    "game-changer",
    "game-changers",
    "bullet-proof",
    "rock-solid",
    "battle-tested",
    "next-gen",
    "future-proof",
];

/// Precomputed literal fragments built once per run so inner loops perform zero heap allocations.
pub(crate) struct TextPatterns {
    pub(crate) cred_prefixes: [(String, usize); 5],
    pub(crate) pk_begin: &'static str,
    pub(crate) pk_end: &'static str,
    pub(crate) external_brands: Vec<String>,
    pub(crate) forbidden_env: String,
    pub(crate) slop_markers: [String; 4],
    pub(crate) icon_refs: [String; 5],
}

impl TextPatterns {
    pub(crate) fn new() -> Self {
        Self {
            cred_prefixes: [
                (["sk-", "proj-"].concat(), 20),
                (["sk-", "ant-"].concat(), 20),
                (["AI", "zaSy"].concat(), 33),
                (["gh", "p_"].concat(), 36),
                (["github", "_pat_"].concat(), 22),
            ],
            pk_begin: "-----BEGIN ",
            pk_end: "PRIVATE KEY-----",
            external_brands: vec![
                ["open", "code"].concat(),
                ["keli", "vo"].concat(),
                ["her", "mes"].concat(),
                ["silly", "tavern"].concat(),
                ["ma", "nus"].concat(),
                ["lobe", "chat"].concat(),
                ["open", "webui"].concat(),
                ["libre", "chat"].concat(),
                ["cherry", "studio"].concat(),
                ["cherry", " studio"].concat(),
            ],
            forbidden_env: ["AGENT_", "ALLOW_", "GATE_", "EDIT"].concat(),
            slop_markers: [
                ["TO", "DO"].concat(),
                ["FIX", "ME"].concat(),
                ["HA", "CK"].concat(),
                ["XX", "X"].concat(),
            ],
            icon_refs: [
                ["lobe", "hub"].concat(),
                ["lobe-", "icons"].concat(),
                ["unpkg.", "com"].concat(),
                ["jsdel", "ivr.net"].concat(),
                ["svgl.", "app"].concat(),
            ],
        }
    }
}

pub(crate) fn is_prose_file(rel: &str, ext: &str) -> bool {
    if PROSE_SELF_FILES.contains(&rel) || EXACT_GENERATED_FILES.contains(&rel) {
        return false;
    }
    if rel.contains("/fixtures/") || ext == ".lock" || rel.ends_with("verification-metadata.xml") {
        return false;
    }
    !BINARY_ASSET_EXTS.contains(&ext) && !BANNED_ARTIFACT_EXTS.contains(&ext)
}

pub(crate) fn check_credentials(
    rel: &str,
    text: &str,
    patterns: &TextPatterns,
    findings: &mut Vec<Finding>,
) {
    let maybe_hit = text.contains(patterns.pk_begin)
        || patterns
            .cred_prefixes
            .iter()
            .any(|(p, _)| text.contains(p.as_str()));
    if !maybe_hit {
        return;
    }
    for (idx, line) in text.lines().enumerate() {
        for (pat, min_tail) in &patterns.cred_prefixes {
            if let Some(pos) = line.find(pat.as_str())
                && let Some(tail) = line.get(pos + pat.len()..)
            {
                let count = tail
                    .bytes()
                    .take_while(|c| c.is_ascii_alphanumeric() || *c == b'_' || *c == b'-')
                    .count();
                if count >= *min_tail {
                    findings.push(Finding::error(
                        rel,
                        idx + 1,
                        "secrets",
                        format!(
                            "[secrets] {rel}:{} matches a real credential/key pattern.",
                            idx + 1
                        ),
                        "Remove the credential and rotate the key.",
                    ));
                }
            }
        }
        if let Some(p) = line.find(patterns.pk_begin)
            && line.get(p..).is_some_and(|s| s.contains(patterns.pk_end))
        {
            findings.push(Finding::error(
                rel,
                idx + 1,
                "secrets",
                format!(
                    "[secrets] {rel}:{} matches a real credential/key pattern.",
                    idx + 1
                ),
                "Remove the private key material.",
            ));
        }
    }
}

pub(crate) fn check_prose_text(rel: &str, text: &str, findings: &mut Vec<Finding>) {
    let has_non_ascii = !text.is_ascii();
    for (idx, line) in text.lines().enumerate() {
        if let Some(word) = find_slop_word(line) {
            findings.push(Finding::error(
                rel,
                idx + 1,
                "writing",
                format!(
                    "[writing] {rel}:{} uses \"{word}\"; say what it does instead.",
                    idx + 1
                ),
                "Use plain concrete wording.",
            ));
        }
        if has_non_ascii && !line.is_ascii() {
            if line.chars().any(is_emoji) {
                findings.push(Finding::error(
                    rel,
                    idx + 1,
                    "writing",
                    format!("[writing] {rel}:{} has an emoji; use words.", idx + 1),
                    "Replace emoji with plain text.",
                ));
            }
            if line.contains('\u{2014}') {
                findings.push(Finding::error(
                    rel,
                    idx + 1,
                    "writing",
                    format!(
                        "[writing] {rel}:{} uses an em dash (U+2014); use commas, colons, parentheses, periods, or hyphens instead.",
                        idx + 1
                    ),
                    "Replace the em dash with plain punctuation.",
                ));
            }
        }
    }
}

fn is_emoji(ch: char) -> bool {
    let cp = ch as u32;
    (0x1F300..=0x1FAFF).contains(&cp) || (0x2600..=0x27BF).contains(&cp)
}

fn find_slop_word(line: &str) -> Option<&str> {
    let bytes = line.as_bytes();
    let len = bytes.len();
    let mut i = 0;
    while i < len {
        if !bytes.get(i).is_some_and(|&b| is_word_byte(b)) {
            i += 1;
            continue;
        }
        let start = i;
        let mut has_hyphen = false;
        while let Some(&b) = bytes.get(i) {
            if is_word_byte(b) {
                i += 1;
            } else if b == b'-' {
                has_hyphen = true;
                i += 1;
            } else {
                break;
            }
        }
        let trimmed = line.get(start..i).unwrap_or("").trim_matches('-');
        if trimmed.len() < 5 || trimmed.len() > 20 {
            continue;
        }
        if has_hyphen {
            if HYPHENATED_SLOP_WORDS
                .iter()
                .any(|w| trimmed.eq_ignore_ascii_case(w))
            {
                return Some(trimmed);
            }
            for part in trimmed.split('-') {
                if part.len() >= 5
                    && SIMPLE_SLOP_WORDS
                        .iter()
                        .any(|w| part.eq_ignore_ascii_case(w))
                {
                    return Some(part);
                }
            }
        } else if SIMPLE_SLOP_WORDS
            .iter()
            .any(|w| trimmed.eq_ignore_ascii_case(w))
        {
            return Some(trimmed);
        }
    }
    None
}

pub(crate) fn check_external_mentions(
    rel: &str,
    text: &str,
    patterns: &TextPatterns,
    findings: &mut Vec<Finding>,
) {
    for (idx, line) in text.lines().enumerate() {
        for brand in &patterns.external_brands {
            if contains_word_ci(line.as_bytes(), brand.as_bytes()) {
                findings.push(Finding::error(
                    rel,
                    idx + 1,
                    "external-mention",
                    format!(
                        "[external-mention] {rel}:{}: external inspiration mention `{brand}` is forbidden outside THIRD_PARTY_NOTICES.md.",
                        idx + 1
                    ),
                    "Keep external inspiration references strictly inside THIRD_PARTY_NOTICES.md.",
                ));
                break;
            }
        }
    }
}

pub(crate) fn check_models_and_brands_text(
    rel: &str,
    ext: &str,
    text: &str,
    findings: &mut Vec<Finding>,
) {
    let is_dart_lib = rel.starts_with("apps/bistre_app/lib/") && ext == ".dart";
    let is_android_src = rel.starts_with("apps/bistre_app/android/app/src/");
    let is_readme = rel == "README.md";
    if !(is_dart_lib || is_android_src || is_readme) {
        return;
    }
    for (idx, line) in text.lines().enumerate() {
        if line.trim_start().starts_with("//") {
            continue;
        }
        if is_dart_lib && has_quoted_model_literal(line) {
            findings.push(Finding::error(
                rel,
                idx + 1,
                "hardcoded-model",
                format!(
                    "[hardcoded-model] {rel}:{} hardcodes a model ID; read models from the provider registry.",
                    idx + 1
                ),
                "Read models from the provider registry instead of hardcoding IDs.",
            ));
        }
        if let Some(brand) = find_banned_brand(line) {
            findings.push(Finding::error(
                rel,
                idx + 1,
                "device-brand",
                format!(
                    "[device-brand] {rel}:{} names OEM brand \"{brand}\"; use generic platform behavior.",
                    idx + 1
                ),
                "Use generic platform capability checks instead of OEM brand names.",
            ));
        }
    }
}

fn has_quoted_model_literal(line: &str) -> bool {
    let bytes = line.as_bytes();
    let mut i = 0;
    while let Some(&q) = bytes.get(i) {
        if q == b'"' || q == b'\'' || q == b'`' {
            let start = i + 1;
            let mut j = start;
            while let Some(&c) = bytes.get(j) {
                if c == q {
                    break;
                }
                j += if c == b'\\' { 2 } else { 1 };
            }
            if let Some(lit) = line.get(start..j)
                && is_hardcoded_model_literal(lit)
            {
                return true;
            }
            i = j + 1;
        } else {
            i += 1;
        }
    }
    false
}

fn contains_word_ci(hay: &[u8], needle: &[u8]) -> bool {
    let Some(&first) = needle.first() else {
        return false;
    };
    if hay.len() < needle.len() {
        return false;
    }
    for (i, win) in hay.windows(needle.len()).enumerate() {
        if !win.first().is_some_and(|b| b.eq_ignore_ascii_case(&first)) {
            continue;
        }
        if i > 0 && hay.get(i - 1).is_some_and(|&b| is_word_byte(b)) {
            continue;
        }
        if hay.get(i + needle.len()).is_some_and(|&b| is_word_byte(b)) {
            continue;
        }
        if win.eq_ignore_ascii_case(needle) {
            return true;
        }
    }
    false
}

pub(crate) fn contains_substr_ci(hay: &[u8], needle: &[u8]) -> bool {
    let Some(&first) = needle.first() else {
        return false;
    };
    if hay.len() < needle.len() {
        return false;
    }
    hay.windows(needle.len()).any(|win| {
        win.first().is_some_and(|b| b.eq_ignore_ascii_case(&first))
            && win.eq_ignore_ascii_case(needle)
    })
}

pub(crate) const fn is_word_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}
