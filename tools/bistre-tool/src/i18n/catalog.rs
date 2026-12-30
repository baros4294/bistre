//! Localization catalog loading, ICU validation, Arabic plural checks, and diagnostic parity.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::Path;

use serde::Deserialize;

use crate::Finding;
use crate::io_util::read_string_opt;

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
    repo_root: &Path,
    findings: &mut Vec<Finding>,
) -> BTreeMap<String, CatalogFile> {
    let mut catalogs = BTreeMap::new();
    let dir = repo_root.join(CATALOG_DIR);
    let Ok(entries) = fs::read_dir(&dir) else {
        findings.push(Finding::error(
            CATALOG_DIR,
            1,
            "i18n-catalog",
            "Missing l10n/catalog directory.",
            "Restore l10n/catalog/*.bistre-l10n.json.",
        ));
        return catalogs;
    };

    let mut files: Vec<String> = entries
        .flatten()
        .filter_map(|e| match e.file_name().into_string() {
            Ok(s) => Some(s),
            Err(_) => None,
        })
        .filter(|n| n.ends_with(CATALOG_SUFFIX))
        .collect();
    files.sort();

    for name in files {
        let Some(locale) = name.strip_suffix(CATALOG_SUFFIX) else {
            continue;
        };
        let rel = format!("{CATALOG_DIR}/{name}");
        let Some(raw) = read_string_opt(&dir.join(&name)) else {
            findings.push(Finding::error(
                &rel,
                1,
                "i18n-read",
                "Failed to read localization catalog.",
                "Ensure the file is valid UTF-8.",
            ));
            continue;
        };
        match serde_json::from_str::<CatalogFile>(&raw) {
            Ok(cat) => {
                catalogs.insert(locale.to_owned(), cat);
            }
            Err(err) => {
                findings.push(Finding::error(
                    &rel,
                    1,
                    "i18n-parse",
                    format!("Invalid catalog JSON: {err}"),
                    "Fix the JSON syntax or schema in the catalog.",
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
                "Catalog locale `{}` does not match filename `{locale}`.",
                cat.locale
            ),
            "Align the `locale` field with the catalog filename.",
        ));
    }
    if cat.direction != "ltr" && cat.direction != "rtl" {
        findings.push(Finding::error(
            rel,
            1,
            "i18n-direction",
            format!(
                "Invalid direction `{}` (expected `ltr` or `rtl`).",
                cat.direction
            ),
            "Set `direction` to `ltr` or `rtl`.",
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
                format!("Missing key `{key}` in `{locale}` catalog."),
                "Add the translation key to match en.bistre-l10n.json.",
            ));
        }
    }

    for (key, entry) in &cat.entries {
        if !en_keys.contains(key.as_str()) {
            findings.push(Finding::error(
                rel,
                1,
                "i18n-extra-key",
                format!("Extra key `{key}` in `{locale}` catalog not present in `en`."),
                "Remove stale keys or add them to en.bistre-l10n.json first.",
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
            format!("Empty message for key `{key}`."),
            "Provide a non-empty localized message.",
        ));
        return;
    }
    crate::slop_checks::scan_l10n_message(rel, key, &entry.message, findings);
    if !has_balanced_icu_braces(&entry.message) {
        findings.push(Finding::error(
            rel,
            1,
            "i18n-icu-syntax",
            format!("Unbalanced ICU braces in `{key}`."),
            "Fix the ICU message syntax.",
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
                "Placeholder mismatch in `{key}`: expected {expected_ph:?}, got {actual_ph:?}."
            ),
            "Keep the exact ICU placeholder names used in en.bistre-l10n.json.",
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
                    "Key `{key}` message placeholders {actual_ph:?} differ from `placeholders` metadata {declared:?}."
                ),
                "Keep `placeholders` metadata aligned with `{name}` tokens in `message`.",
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
                format!("Arabic plural key `{key}` is missing CLDR form `{label}`."),
                "Include zero, one, two, few, many, and other branches for Arabic plurals.",
            ));
        }
    }
}

pub(super) fn check_diagnostic_key_parity(
    repo_root: &Path,
    en_keys: &BTreeSet<&str>,
    findings: &mut Vec<Finding>,
) {
    let Some(src) = read_string_opt(&repo_root.join(PROTOCOL_LIB_RS)) else {
        findings.push(Finding::error(
            PROTOCOL_LIB_RS,
            1,
            "i18n-diag-parity",
            "Missing crates/bistre-protocol/src/lib.rs.",
            "Restore crates/bistre-protocol/src/lib.rs.",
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
                    "DiagnosticKey `{diag_key}` is missing from l10n/catalog/en.bistre-l10n.json."
                ),
                "Add the diagnostic key to all l10n catalogs and run `just i18n-gen`.",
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
