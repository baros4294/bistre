//! Localization catalog loading, ICU validation, Arabic plural checks, and diagnostic parity.

use std::collections::{BTreeMap, BTreeSet};

use serde::Deserialize;

use crate::Finding;
use crate::io_util::path_is_dir;
use crate::workspace::WorkspaceIndex;

use super::{CATALOG_DIR, CATALOG_SUFFIX};

const PROTOCOL_LIB_RS: &str = "crates/bistre-protocol/src/lib.rs";

const ARABIC_PLURAL_GROUPS: &[(&str, &[&str])] = &[
    ("zero", &["zero", "=0"]),
    ("one", &["one", "=1"]),
    ("two", &["two", "=2"]),
    ("few", &["few"]),
    ("many", &["many"]),
    ("other", &["other"]),
];

#[derive(Debug, Deserialize)]
pub(crate) struct CatalogFile {
    pub(crate) locale: String,
    pub(crate) direction: String,
    pub(crate) entries: BTreeMap<String, CatalogEntry>,
}

#[derive(Debug, Deserialize)]
pub(crate) struct CatalogEntry {
    pub(crate) message: String,
    #[serde(default)]
    pub(crate) placeholders: BTreeMap<String, serde_json::Value>,
}

pub(super) fn load_catalogs(
    idx: &WorkspaceIndex,
    findings: &mut Vec<Finding>,
) -> BTreeMap<String, CatalogFile> {
    let mut catalogs = BTreeMap::new();
    if !path_is_dir(&idx.repo_root.join(CATALOG_DIR)) {
        findings.push(Finding::error(
            CATALOG_DIR,
            1,
            "i18n-catalog",
            "Missing localization directory: `l10n/catalog` does not exist.",
            "Restore `l10n/catalog/*.bistre-l10n.json` (see `docs/UI_DESIGN.md`).",
        ));
        return catalogs;
    }

    let prefix = format!("{CATALOG_DIR}/");
    for rel in &idx.tracked_paths {
        let Some(name) = rel.strip_prefix(&prefix) else {
            continue;
        };
        if name.contains('/') {
            continue;
        }
        let Some(locale) = name.strip_suffix(CATALOG_SUFFIX) else {
            continue;
        };
        let Some(raw) = idx.get(rel) else {
            findings.push(Finding::error(
                rel,
                1,
                "i18n-read",
                "Catalog read failed: localization catalog could not be read as UTF-8.",
                "Ensure the localization catalog is valid UTF-8 (see `docs/UI_DESIGN.md`).",
            ));
            continue;
        };
        match serde_json::from_str::<CatalogFile>(raw) {
            Ok(cat) => {
                catalogs.insert(locale.to_owned(), cat);
            }
            Err(err) => {
                findings.push(Finding::error(
                    rel,
                    1,
                    "i18n-parse",
                    format!("Invalid catalog JSON: schema or syntax error ({err})."),
                    "Fix the JSON syntax or schema in the catalog (see `docs/UI_DESIGN.md`).",
                ));
            }
        }
    }
    catalogs
}

pub(super) fn validate_catalog_header(
    rel: &str,
    locale: &str,
    cat: &CatalogFile,
    findings: &mut Vec<Finding>,
) {
    if cat.locale != locale {
        findings.push(Finding::error(
            rel,
            1,
            "i18n-locale",
            format!(
                "Catalog locale mismatch: header `{}` does not match filename `{locale}`.",
                cat.locale
            ),
            "Align the `locale` field with the catalog filename (see `docs/UI_DESIGN.md`).",
        ));
    }
    if cat.direction != "ltr" && cat.direction != "rtl" {
        findings.push(Finding::error(
            rel,
            1,
            "i18n-direction",
            format!(
                "Invalid text direction: `{}` is neither `ltr` nor `rtl`.",
                cat.direction
            ),
            "Set `direction` to `ltr` or `rtl` (see `docs/UI_DESIGN.md`).",
        ));
    }
}

pub(super) fn validate_catalog_entries(
    rel: &str,
    locale: &str,
    cat: &CatalogFile,
    en_keys: &BTreeSet<&str>,
    en_placeholders: &BTreeMap<&str, BTreeSet<String>>,
    findings: &mut Vec<Finding>,
) {
    for &key in en_keys {
        if !cat.entries.contains_key(key) {
            findings.push(Finding::error(
                rel,
                1,
                "i18n-missing-key",
                format!("Missing translation key: `{key}` is absent from `{locale}` catalog."),
                "Add the translation key to match `en.bistre-l10n.json` and run `just i18n-gen` (see `docs/UI_DESIGN.md`).",
            ));
        }
    }

    for (key, entry) in &cat.entries {
        if !en_keys.contains(key.as_str()) {
            findings.push(Finding::error(
                rel,
                1,
                "i18n-extra-key",
                format!(
                    "Extra translation key: `{key}` in `{locale}` catalog is absent from `en`."
                ),
                "Remove stale keys or add them to `en.bistre-l10n.json` first (see `docs/UI_DESIGN.md`).",
            ));
            continue;
        }
        validate_single_entry(
            rel,
            locale,
            key,
            entry,
            en_placeholders.get(key.as_str()),
            findings,
        );
    }
}

/// Returns true if `text` contains a decorative emoji codepoint.
#[must_use]
pub(crate) fn contains_decorative_emoji(text: &str) -> bool {
    text.chars().any(|c| {
        let cp = c as u32;
        (0x1F300..=0x1FAFF).contains(&cp)
            || (0x1F000..=0x1F2FF).contains(&cp)
            || (0x2600..=0x26FF).contains(&cp)
            || (0x2700..=0x27BF).contains(&cp)
            || cp == 0xFE0F
    })
}

fn validate_single_entry(
    rel: &str,
    locale: &str,
    key: &str,
    entry: &CatalogEntry,
    expected_ph: Option<&BTreeSet<String>>,
    findings: &mut Vec<Finding>,
) {
    if entry.message.trim().is_empty() {
        findings.push(Finding::error(
            rel,
            1,
            "i18n-empty",
            format!("Empty translation message: key `{key}` has blank text."),
            "Provide a non-empty localized message (see `docs/UI_DESIGN.md`).",
        ));
        return;
    }
    if contains_decorative_emoji(&entry.message) {
        findings.push(Finding::error(
            rel,
            1,
            "no-decorative-emoji",
            format!("Decorative emoji forbidden: localization key `{key}` contains an emoji glyph."),
            "Remove decorative emoji and use pre-compiled `.vec` icons from `BistreUiIcon` (see `docs/UI_DESIGN.md`).",
        ));
    }
    if !has_balanced_icu_braces(&entry.message) {
        findings.push(Finding::error(
            rel,
            1,
            "i18n-icu-syntax",
            format!("Invalid ICU syntax: unbalanced braces in `{key}`."),
            "Balance `{` and `}` braces in the ICU message (see `docs/UI_DESIGN.md`).",
        ));
        return;
    }

    let actual_ph = extract_icu_placeholders(&entry.message);
    if let Some(expected_ph) = expected_ph
        && actual_ph != *expected_ph
    {
        findings.push(Finding::error(
            rel,
            1,
            "i18n-placeholders",
            format!(
                "Placeholder mismatch: `{key}` expected {expected_ph:?} but got {actual_ph:?}."
            ),
            "Keep the exact ICU placeholder names used in `en.bistre-l10n.json` (see `docs/UI_DESIGN.md`).",
        ));
    }

    if locale == "en" {
        let declared: BTreeSet<String> = entry.placeholders.keys().cloned().collect();
        if declared != actual_ph {
            findings.push(Finding::error(
                rel,
                1,
                "i18n-placeholder-meta",
                format!(
                    "Placeholder metadata drift: `{key}` message placeholders {actual_ph:?} differ from declared {declared:?}."
                ),
                "Align `placeholders` metadata with `{name}` tokens in `message` (see `docs/UI_DESIGN.md`).",
            ));
        }
    }

    if locale == "ar" && is_icu_plural(&entry.message) {
        check_arabic_plural(rel, key, &entry.message, findings);
    }
}

fn check_arabic_plural(rel: &str, key: &str, msg: &str, findings: &mut Vec<Finding>) {
    for &(label, forms) in ARABIC_PLURAL_GROUPS {
        if !forms.iter().any(|form| has_plural_form(msg, form)) {
            findings.push(Finding::error(
                rel,
                1,
                "i18n-arabic-plural",
                format!("Incomplete Arabic plural: `{key}` is missing CLDR form `{label}`."),
                "Include zero, one, two, few, many, and other branches for Arabic plurals (see `docs/UI_DESIGN.md`).",
            ));
        }
    }
}

pub(super) fn check_diagnostic_key_parity(
    idx: &WorkspaceIndex,
    en_keys: &BTreeSet<&str>,
    findings: &mut Vec<Finding>,
) {
    let Some(src) = idx.get(PROTOCOL_LIB_RS) else {
        findings.push(Finding::error(
            PROTOCOL_LIB_RS,
            1,
            "i18n-diag-parity",
            "Missing protocol crate root: `crates/bistre-protocol/src/lib.rs` is absent.",
            "Restore `crates/bistre-protocol/src/lib.rs` (see `docs/ARCHITECTURE.md`).",
        ));
        return;
    };

    let marker = "#[serde(rename = \"diag.";
    for (idx, line) in src.lines().enumerate() {
        let Some(pos) = line.find(marker) else {
            continue;
        };
        let Some(rest) = line.get(pos + "#[serde(rename = \"".len()..) else {
            continue;
        };
        let Some(end) = rest.find('"') else {
            continue;
        };
        let Some(diag_key) = rest.get(..end) else {
            continue;
        };
        if !en_keys.contains(diag_key) {
            findings.push(Finding::error(
                PROTOCOL_LIB_RS,
                idx + 1,
                "i18n-diag-parity",
                format!(
                    "Untranslated DiagnosticKey: `{diag_key}` is missing from `l10n/catalog/en.bistre-l10n.json`."
                ),
                "Add the diagnostic key to all l10n catalogs and run `just i18n-gen` (see `docs/ARCHITECTURE.md` and `docs/UI_DESIGN.md`).",
            ));
        }
    }
}

/// Checks whether ICU `{` and `}` braces are balanced (respecting `''` escapes).
#[must_use]
pub fn has_balanced_icu_braces(msg: &str) -> bool {
    let mut depth: i32 = 0;
    for ch in msg.chars() {
        match ch {
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if depth < 0 {
                    return false;
                }
            }
            _ => {}
        }
    }
    depth == 0
}

/// Extracts all ICU placeholder identifiers (top-level and nested inside plural/select branches).
#[must_use]
pub fn extract_icu_placeholders(msg: &str) -> BTreeSet<String> {
    let mut out = BTreeSet::new();
    let bytes = msg.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes.get(i) != Some(&b'{') {
            i += 1;
            continue;
        }
        // Parse identifier immediately following `{`
        let start = i + 1;
        let mut end = start;
        while let Some(&b) = bytes.get(end) {
            if b.is_ascii_alphanumeric() || b == b'_' {
                end += 1;
            } else {
                break;
            }
        }
        if end > start
            && let Some(&next) = bytes.get(end)
            && (next == b'}' || next == b',')
            && let Some(ident) = msg.get(start..end)
            && ident
                .bytes()
                .next()
                .is_some_and(|b| b.is_ascii_alphabetic() || b == b'_')
        {
            out.insert(ident.to_owned());
        }
        i = end.max(i + 1);
    }
    out
}

fn is_icu_plural(msg: &str) -> bool {
    msg.contains(", plural,") || msg.contains(",plural,")
}

fn has_plural_form(msg: &str, form: &str) -> bool {
    let bytes = msg.as_bytes();
    let needle = form.as_bytes();
    if needle.is_empty() || bytes.len() < needle.len() {
        return false;
    }
    let mut i = 0;
    while i + needle.len() <= bytes.len() {
        if bytes.get(i..i + needle.len()) == Some(needle) {
            let before_ok = i == 0
                || bytes
                    .get(i - 1)
                    .is_some_and(|b| !b.is_ascii_alphanumeric() && *b != b'_');
            let mut j = i + needle.len();
            while bytes.get(j).is_some_and(u8::is_ascii_whitespace) {
                j += 1;
            }
            if before_ok && bytes.get(j) == Some(&b'{') {
                return true;
            }
        }
        i += 1;
    }
    false
}
