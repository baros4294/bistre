//! ICU placeholder/brace checks and plain-language glossary rules for i18n catalogs.

use std::collections::BTreeSet;

use serde_json::Value;

use crate::Finding;
use crate::guard::fs_util::lazy_re;
use crate::guard::gates::i18n_catalog::EntryRef;

const BANNED_UI_WORDS: &[&str] = &[
    "Inscribe",
    "Folio",
    "Passage",
    "Author",
    "Parchment",
    "Candlelight",
    "Guided Craft",
    "Unchained",
    "Wax Seal",
    "Quill",
];

const PLAIN_WORD_GLOSSARY: &[(&str, &str)] = &[
    ("base url", "Server URL"),
    ("endpoint", "Server URL"),
    ("compaction", "Shorten the conversation"),
    ("compact context", "Shorten the conversation"),
    ("context window", "Conversation limit"),
    ("steer", "Send now"),
    ("reasoning effort", "Thinking"),
    ("auto-retrying", "Trying again"),
    ("protocol", "API format"),
    ("wire dialect", "API format"),
    ("reasoning", "Thinking"),
    ("sqlite", "Local storage"),
    ("schema", "Storage format"),
    ("daemon", "Background service"),
    ("stdio", "Local command"),
    ("streamable http", "Web server (HTTP)"),
    ("run_command", "Command permission"),
    ("glob", "Find files"),
    ("grep", "Search files"),
    ("prefill", "Starting reply text"),
];

lazy_re!(RE_ICU_VAR, r"\{([a-zA-Z_][a-zA-Z0-9_]*)\s*(?:,|\})");

pub(crate) fn validate_icu_placeholders(
    ctx: &EntryRef<'_>,
    message: &str,
    master_entry: &serde_json::Map<String, Value>,
    entry: &serde_json::Map<String, Value>,
    findings: &mut Vec<Finding>,
) {
    let Some(placeholders) = entry.get("placeholders").and_then(Value::as_object) else {
        findings.push(Finding::error(
            ctx.rel,
            1,
            "i18n",
            format!(
                "[{}][{}] \"placeholders\" must be an object",
                ctx.locale, ctx.key
            ),
            "Provide a JSON object for `placeholders`.",
        ));
        return;
    };
    if !validate_icu_braces(ctx, message, findings) {
        return;
    }
    validate_placeholder_types(ctx, master_entry, placeholders, findings);
    let referenced: BTreeSet<String> = RE_ICU_VAR.as_ref().map_or_else(BTreeSet::new, |re| {
        re.captures_iter(message)
            .filter_map(|c| c.get(1).map(|m| m.as_str().to_owned()))
            .collect()
    });
    for var in &referenced {
        if !placeholders.contains_key(var) {
            findings.push(Finding::error(
                ctx.rel,
                1,
                "i18n",
                format!(
                    "[{}][{}] undeclared ICU variable \"{{{var}}}\"",
                    ctx.locale, ctx.key
                ),
                "Declare every ICU variable in `placeholders`.",
            ));
        }
    }
    for decl in placeholders.keys() {
        if !referenced.contains(decl) {
            findings.push(Finding::error(
                ctx.rel,
                1,
                "i18n",
                format!(
                    "[{}][{}] declared placeholder \"{decl}\" not used in message",
                    ctx.locale, ctx.key
                ),
                "Use or remove unused placeholders.",
            ));
        }
    }
}

fn validate_icu_braces(ctx: &EntryRef<'_>, message: &str, findings: &mut Vec<Finding>) -> bool {
    let mut depth: isize = 0;
    for ch in message.chars() {
        if ch == '{' {
            depth += 1;
        } else if ch == '}' {
            depth -= 1;
            if depth < 0 {
                findings.push(Finding::error(
                    ctx.rel,
                    1,
                    "i18n",
                    format!(
                        "[{}][{}] unbalanced closing brace \"}}\" in ICU message",
                        ctx.locale, ctx.key
                    ),
                    "Balance all `{}` braces in the ICU message.",
                ));
                return false;
            }
        }
    }
    if depth != 0 {
        findings.push(Finding::error(
            ctx.rel,
            1,
            "i18n",
            format!(
                "[{}][{}] unclosed opening brace \"{{\" in ICU message",
                ctx.locale, ctx.key
            ),
            "Close every `{` brace in the ICU message.",
        ));
        return false;
    }
    true
}

fn validate_placeholder_types(
    ctx: &EntryRef<'_>,
    master_entry: &serde_json::Map<String, Value>,
    placeholders: &serde_json::Map<String, Value>,
    findings: &mut Vec<Finding>,
) {
    let Some(master_ph) = master_entry.get("placeholders").and_then(Value::as_object) else {
        return;
    };
    let m_keys: BTreeSet<&str> = master_ph.keys().map(String::as_str).collect();
    let e_keys: BTreeSet<&str> = placeholders.keys().map(String::as_str).collect();
    if m_keys != e_keys {
        findings.push(Finding::error(
            ctx.rel,
            1,
            "i18n",
            format!(
                "[{}][{}] placeholder mismatch (expected {m_keys:?}, got {e_keys:?})",
                ctx.locale, ctx.key
            ),
            "Match placeholder names exactly with en.bistre-l10n.json.",
        ));
        return;
    }
    for name in &m_keys {
        match (
            master_ph.get(*name).and_then(Value::as_object),
            placeholders.get(*name).and_then(Value::as_object),
        ) {
            (Some(mm), Some(em)) if mm.get("type") != em.get("type") => {
                findings.push(Finding::error(
                    ctx.rel,
                    1,
                    "i18n",
                    format!(
                        "[{}][{}] placeholder \"{name}\" type mismatch",
                        ctx.locale, ctx.key
                    ),
                    "Match placeholder type metadata with en.bistre-l10n.json.",
                ));
            }
            (None, _) | (_, None) => {
                findings.push(Finding::error(
                    ctx.rel,
                    1,
                    "i18n",
                    format!(
                        "[{}][{}] placeholder \"{name}\" metadata must be an object",
                        ctx.locale, ctx.key
                    ),
                    "Define placeholder metadata as a JSON object.",
                ));
            }
            _ => {}
        }
    }
}

pub(crate) fn validate_plain_words(ctx: &EntryRef<'_>, message: &str, findings: &mut Vec<Finding>) {
    let visible = RE_ICU_VAR.as_ref().map_or_else(
        || message.to_owned(),
        |re| re.replace_all(message, " ").into_owned(),
    );
    for &word in BANNED_UI_WORDS {
        if contains_word_exact(&visible, word) {
            findings.push(Finding::error(
                ctx.rel,
                1,
                "i18n",
                format!(
                    "[{}][{}] uses the banned UI word \"{word}\"",
                    ctx.locale, ctx.key
                ),
                "Use plain user-facing copy instead of internal/literary jargon.",
            ));
        }
    }
    if ctx.locale != "en" {
        return;
    }
    let lower = visible.to_lowercase();
    for &(term, plain) in PLAIN_WORD_GLOSSARY {
        if contains_word_exact(&lower, term) {
            findings.push(Finding::error(
                ctx.rel,
                1,
                "i18n",
                format!(
                    "[{}][{}] uses \"{term}\"; say \"{plain}\" (DESIGN.md §9)",
                    ctx.locale, ctx.key
                ),
                format!("Replace \"{term}\" with \"{plain}\"."),
            ));
        }
    }
}

fn contains_word_exact(haystack: &str, needle: &str) -> bool {
    let bytes = haystack.as_bytes();
    let mut start = 0;
    while let Some(rel) = haystack.get(start..).and_then(|s| s.find(needle)) {
        let pos = start + rel;
        let end = pos + needle.len();
        let left_ok = pos == 0
            || !bytes
                .get(pos - 1)
                .is_some_and(|&b| b.is_ascii_alphanumeric() || b == b'_');
        let right_ok = !bytes
            .get(end)
            .is_some_and(|&b| b.is_ascii_alphanumeric() || b == b'_');
        if left_ok && right_ok {
            return true;
        }
        start = pos + 1;
    }
    false
}
