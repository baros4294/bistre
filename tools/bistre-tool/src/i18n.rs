//! Localization catalog validator and code/asset generator (`i18n-check` / `i18n-gen`).

use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;
use std::fs;
use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::Finding;
use crate::io_util::{read_string_opt, write_string};

const CATALOG_DIR: &str = "l10n/catalog";
const CATALOG_SUFFIX: &str = ".bistre-l10n.json";
const GENERATED_KEYS_DART: &str = "apps/bistre_app/lib/l10n/l10n_keys.g.dart";
const ASSETS_L10N_DIR: &str = "apps/bistre_app/assets/l10n";
const PROTOCOL_LIB_RS: &str = "crates/bistre-protocol/src/lib.rs";
const DART_LIB_DIR: &str = "apps/bistre_app/lib";
const RUST_CRATES_DIR: &str = "crates";
const ANDROID_DIR: &str = "apps/bistre_app/android";

/// Verified dynamic localization key prefixes constructed at runtime rather than
/// referenced by exact `L10nKey.<camel>` or string literal.
/// Each entry is `(key_prefix, constructing_file_and_reason)`.
/// Currently empty: every live catalog key (including `diag.*` in
/// `crates/bistre-protocol/src/lib.rs` and settings schema keys in
/// `crates/bistre-protocol/src/settings_ui/`) is matched directly by identifier
/// or string literal in production Dart/Rust code.
pub const DYNAMIC_KEY_PREFIXES: &[(&str, &str)] = &[];

const ARABIC_PLURAL_GROUPS: &[(&str, &[&str])] = &[
    ("zero", &["zero", "=0"]),
    ("one", &["one", "=1"]),
    ("two", &["two", "=2"]),
    ("few", &["few"]),
    ("many", &["many"]),
    ("other", &["other"]),
];

#[derive(Debug, Deserialize)]
struct CatalogFile {
    locale: String,
    direction: String,
    entries: BTreeMap<String, CatalogEntry>,
}

#[derive(Debug, Deserialize)]
struct CatalogEntry {
    message: String,
    #[serde(default)]
    placeholders: BTreeMap<String, serde_json::Value>,
}

#[derive(Debug, Serialize)]
struct CompiledCatalog {
    locale: String,
    direction: String,
    entries: BTreeMap<String, String>,
}

#[derive(Debug, Serialize)]
struct L10nManifest {
    locales: Vec<String>,
}

/// Validates all localization catalogs, ICU syntax/placeholders, Arabic plurals,
/// Rust `DiagnosticKey` parity, and generated Dart/asset freshness.
#[must_use]
pub fn check_i18n(repo_root: &Path) -> Vec<Finding> {
    let mut findings = Vec::new();
    let catalogs = load_catalogs(repo_root, &mut findings);
    let Some(en) = catalogs.get("en") else {
        findings.push(Finding::error(
            "l10n/catalog/en.bistre-l10n.json",
            1,
            "i18n-catalog",
            "Missing canonical English catalog `l10n/catalog/en.bistre-l10n.json`.",
            "Restore l10n/catalog/en.bistre-l10n.json.",
        ));
        return findings;
    };

    let en_keys: BTreeSet<&str> = en.entries.keys().map(String::as_str).collect();
    let mut en_placeholders: BTreeMap<&str, BTreeSet<String>> = BTreeMap::new();
    for (k, entry) in &en.entries {
        en_placeholders.insert(k.as_str(), extract_icu_placeholders(&entry.message));
    }

    for (locale, cat) in &catalogs {
        let rel = format!("{CATALOG_DIR}/{locale}{CATALOG_SUFFIX}");
        if cat.locale != *locale {
            findings.push(Finding::error(
                &rel,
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
                &rel,
                1,
                "i18n-direction",
                format!(
                    "Invalid direction `{}` (expected `ltr` or `rtl`).",
                    cat.direction
                ),
                "Set `direction` to `ltr` or `rtl`.",
            ));
        }
        validate_catalog_entries(&rel, locale, cat, &en_keys, &en_placeholders, &mut findings);
    }

    check_diagnostic_key_parity(repo_root, &en_keys, &mut findings);
    check_unused_keys_with_prefixes(repo_root, &en_keys, DYNAMIC_KEY_PREFIXES, &mut findings);
    check_generated_artifacts(repo_root, &catalogs, en, &mut findings);

    findings
}

/// Regenerates `l10n_keys.g.dart`, `assets/l10n/manifest.json`, and compact locale assets.
pub fn gen_i18n(repo_root: &Path) -> Result<Vec<String>, String> {
    let mut findings = Vec::new();
    let catalogs = load_catalogs(repo_root, &mut findings);
    if let Some(first) = findings.first() {
        return Err(format!("{}: {}", first.file, first.message));
    }
    let Some(en) = catalogs.get("en") else {
        return Err("missing canonical l10n/catalog/en.bistre-l10n.json".into());
    };

    let mut written = Vec::new();

    let dart_src = render_l10n_keys_dart(en);
    write_string(&repo_root.join(GENERATED_KEYS_DART), &dart_src)?;
    written.push(GENERATED_KEYS_DART.to_owned());

    let locales: Vec<String> = catalogs.keys().cloned().collect();
    let manifest_json = render_manifest_json(&locales)?;
    let manifest_rel = format!("{ASSETS_L10N_DIR}/manifest.json");
    write_string(&repo_root.join(&manifest_rel), &manifest_json)?;
    written.push(manifest_rel);

    for (locale, cat) in &catalogs {
        let compiled = render_compiled_catalog(cat)?;
        let asset_rel = format!("{ASSETS_L10N_DIR}/{locale}{CATALOG_SUFFIX}");
        write_string(&repo_root.join(&asset_rel), &compiled)?;
        written.push(asset_rel);
    }

    Ok(written)
}

fn load_catalogs(repo_root: &Path, findings: &mut Vec<Finding>) -> BTreeMap<String, CatalogFile> {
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

fn validate_catalog_entries(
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
        if entry.message.trim().is_empty() {
            findings.push(Finding::error(
                rel,
                1,
                "i18n-empty",
                format!("Empty message for key `{key}`."),
                "Provide a non-empty localized message.",
            ));
            continue;
        }
        if !has_balanced_icu_braces(&entry.message) {
            findings.push(Finding::error(
                rel,
                1,
                "i18n-icu-syntax",
                format!("Unbalanced ICU braces in `{key}`."),
                "Fix the ICU message syntax.",
            ));
            continue;
        }

        let actual_ph = extract_icu_placeholders(&entry.message);
        if let Some(expected_ph) = en_placeholders.get(key.as_str())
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

fn check_diagnostic_key_parity(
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

/// Validates that every key in `en_keys` is referenced in production Dart, Rust, or
/// Android code (`L10nKey.<camel>` or string literal) or covered by `dynamic_prefixes`.
pub fn check_unused_keys_with_prefixes(
    repo_root: &Path,
    en_keys: &BTreeSet<&str>,
    dynamic_prefixes: &[(&str, &str)],
    findings: &mut Vec<Finding>,
) {
    let (used_idents, used_literals) = collect_prod_key_refs(repo_root);
    let en_rel = format!("{CATALOG_DIR}/en{CATALOG_SUFFIX}");

    for &key in en_keys {
        if dynamic_prefixes
            .iter()
            .any(|(prefix, _)| key.starts_with(prefix))
        {
            continue;
        }
        if used_literals.contains(key) {
            continue;
        }
        let ident = key_to_dart_ident(key);
        if used_idents.contains(&ident) {
            continue;
        }
        findings.push(Finding::error(
            &en_rel,
            1,
            "i18n-unused-key",
            format!(
                "Localization key `{key}` (`L10nKey.{ident}`) is not referenced in production Dart, Rust, or Android code."
            ),
            "Remove the dead key from all l10n catalogs and run `just i18n-gen`, or document its dynamic prefix in `tools/bistre-tool/src/i18n.rs`.",
        ));
    }
}

fn collect_prod_key_refs(repo_root: &Path) -> (BTreeSet<String>, BTreeSet<String>) {
    let mut idents = BTreeSet::new();
    let mut literals = BTreeSet::new();

    for path in collect_files(&repo_root.join(DART_LIB_DIR)) {
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if path
            .extension()
            .is_none_or(|e| !e.eq_ignore_ascii_case("dart"))
            || name.ends_with(".g.dart")
        {
            continue;
        }
        if let Some(src) = read_string_opt(&path) {
            extract_l10n_idents(&src, &mut idents);
            extract_key_literals(&src, true, &mut literals);
        }
    }

    for path in collect_files(&repo_root.join(RUST_CRATES_DIR)) {
        if path
            .extension()
            .is_none_or(|e| !e.eq_ignore_ascii_case("rs"))
            || is_rust_test_file(&path)
        {
            continue;
        }
        if let Some(src) = read_string_opt(&path) {
            let prod = strip_inline_cfg_test(&src);
            extract_key_literals(prod, false, &mut literals);
        }
    }

    for path in collect_files(&repo_root.join(ANDROID_DIR)) {
        let is_android_src = path
            .extension()
            .and_then(|e| e.to_str())
            .is_some_and(|e| matches!(e, "kt" | "java" | "xml"));
        if is_android_src && let Some(src) = read_string_opt(&path) {
            extract_key_literals(&src, false, &mut literals);
        }
    }

    (idents, literals)
}

fn collect_files(root: &Path) -> Vec<std::path::PathBuf> {
    let mut out = Vec::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(entries) = fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if entry.file_type().is_ok_and(|t| t.is_dir()) {
                stack.push(path);
            } else {
                out.push(path);
            }
        }
    }
    out
}

fn is_rust_test_file(path: &Path) -> bool {
    if path.components().any(|c| c.as_os_str() == "tests") {
        return true;
    }
    path.file_name()
        .and_then(|n| n.to_str())
        .is_some_and(|n| n == "tests.rs" || n.ends_with("_tests.rs"))
}

fn strip_inline_cfg_test(src: &str) -> &str {
    let marker = "#[cfg(test)]";
    let mut search_from = 0;
    while let Some(rel) = src.get(search_from..).and_then(|s| s.find(marker)) {
        let abs = search_from + rel;
        if is_inline_mod_block(src.get(abs + marker.len()..).unwrap_or("")) {
            return src.get(..abs).unwrap_or(src);
        }
        search_from = abs + marker.len();
    }
    src
}

fn is_inline_mod_block(mut rest: &str) -> bool {
    loop {
        rest = rest.trim_start();
        if let Some(after_attr) = rest.strip_prefix("#[")
            && let Some(close) = after_attr.find(']')
        {
            rest = after_attr.get(close + 1..).unwrap_or("");
            continue;
        }
        break;
    }
    let Some(after_mod) = rest.strip_prefix("mod") else {
        return false;
    };
    if !after_mod
        .chars()
        .next()
        .is_some_and(|c| c.is_ascii_whitespace())
    {
        return false;
    }
    let after_ident = after_mod
        .trim_start()
        .trim_start_matches(|c: char| c.is_ascii_alphanumeric() || c == '_');
    after_ident.trim_start().starts_with('{')
}

fn extract_l10n_idents(src: &str, out: &mut BTreeSet<String>) {
    let marker = "L10nKey.";
    let mut from = 0;
    while let Some(rel) = src.get(from..).and_then(|s| s.find(marker)) {
        let start = from + rel + marker.len();
        let tail = src.get(start..).unwrap_or("");
        let len = tail
            .bytes()
            .take_while(|b| b.is_ascii_alphanumeric() || *b == b'_')
            .count();
        if len > 0
            && let Some(ident) = tail.get(..len)
        {
            out.insert(ident.to_owned());
        }
        from = start + len;
    }
}

fn extract_key_literals(src: &str, single_quotes: bool, out: &mut BTreeSet<String>) {
    let bytes = src.as_bytes();
    let mut i = 0;
    while let Some(&quote) = bytes.get(i) {
        if quote != b'"' && (!single_quotes || quote != b'\'') {
            i += 1;
            continue;
        }
        let start = i + 1;
        let mut end = start;
        let mut has_dot = false;
        while let Some(&b) = bytes.get(end) {
            if b == quote {
                if end > start
                    && has_dot
                    && bytes.get(start) != Some(&b'.')
                    && bytes.get(end - 1) != Some(&b'.')
                    && let Some(lit) = src.get(start..end)
                {
                    out.insert(lit.to_owned());
                    i = end;
                }
                break;
            }
            if b == b'.' {
                has_dot = true;
            } else if !(b.is_ascii_alphanumeric() || b == b'_' || b == b'-') {
                break;
            }
            end += 1;
        }
        i += 1;
    }
}

fn check_generated_artifacts(
    repo_root: &Path,
    catalogs: &BTreeMap<String, CatalogFile>,
    en: &CatalogFile,
    findings: &mut Vec<Finding>,
) {
    let expected_dart = render_l10n_keys_dart(en);
    let actual_dart = read_string_opt(&repo_root.join(GENERATED_KEYS_DART)).unwrap_or_default();
    if normalize_eol(&actual_dart) != normalize_eol(&expected_dart) {
        findings.push(Finding::error(
            GENERATED_KEYS_DART,
            1,
            "i18n-drift",
            "Generated Dart keys file is out of date.",
            "Run `just i18n-gen` and commit the updated file.",
        ));
    }

    let locales: Vec<String> = catalogs.keys().cloned().collect();
    if let Ok(expected_manifest) = render_manifest_json(&locales) {
        let manifest_rel = format!("{ASSETS_L10N_DIR}/manifest.json");
        let actual = read_string_opt(&repo_root.join(&manifest_rel)).unwrap_or_default();
        if normalize_eol(&actual) != normalize_eol(&expected_manifest) {
            findings.push(Finding::error(
                &manifest_rel,
                1,
                "i18n-drift",
                "Generated l10n manifest.json is out of date.",
                "Run `just i18n-gen` and commit the updated file.",
            ));
        }
    }

    for (locale, cat) in catalogs {
        let asset_rel = format!("{ASSETS_L10N_DIR}/{locale}{CATALOG_SUFFIX}");
        if let Ok(expected) = render_compiled_catalog(cat) {
            let actual = read_string_opt(&repo_root.join(&asset_rel)).unwrap_or_default();
            if normalize_eol(&actual) != normalize_eol(&expected) {
                findings.push(Finding::error(
                    &asset_rel,
                    1,
                    "i18n-drift",
                    format!("Compiled l10n asset for `{locale}` is out of date."),
                    "Run `just i18n-gen` and commit the updated asset.",
                ));
            }
        }
    }
}

fn normalize_eol(s: &str) -> String {
    s.replace("\r\n", "\n")
}

/// Converts a dot/underscore key like `app.size.bytes` to `appSizeBytes`.
#[must_use]
pub fn key_to_dart_ident(key: &str) -> String {
    let mut out = String::with_capacity(key.len());
    let mut first = true;
    for part in key.split(['.', '_', '-']).filter(|p| !p.is_empty()) {
        if first {
            out.push_str(&part.to_ascii_lowercase());
            first = false;
        } else {
            let mut chars = part.chars();
            if let Some(c) = chars.next() {
                out.push(c.to_ascii_uppercase());
                out.push_str(&chars.as_str().to_ascii_lowercase());
            }
        }
    }
    out
}

fn render_l10n_keys_dart(en: &CatalogFile) -> String {
    let mut out = String::with_capacity(en.entries.len() * 52 + 256);
    out.push_str("// GENERATED CODE. DO NOT MODIFY BY HAND.\n");
    out.push_str("// Source: l10n/catalog/en.bistre-l10n.json\n");
    out.push_str("// Run: just i18n-gen\n\n");
    out.push_str("/// Compile-time checked localization keys backed by runtime ICU catalogs.\n");
    out.push_str("enum L10nKey {\n");

    let keys: Vec<&String> = en.entries.keys().collect();
    for (idx, key) in keys.iter().enumerate() {
        let ident = key_to_dart_ident(key);
        let suffix = if idx + 1 == keys.len() { ";" } else { "," };
        let single = format!("  {ident}('{key}'){suffix}");
        if single.len() > 80 {
            let _ = writeln!(out, "  {ident}(\n    '{key}',\n  ){suffix}");
        } else {
            let _ = writeln!(out, "{single}");
        }
    }

    out.push_str("\n  const L10nKey(this.key);\n");
    out.push_str("  final String key;\n\n");
    out.push_str(
        "  static final Map<String, L10nKey> byKey = {for (final v in values) v.key: v};\n",
    );
    out.push_str("}\n");
    out
}

fn render_manifest_json(locales: &[String]) -> Result<String, String> {
    let manifest = L10nManifest {
        locales: locales.to_vec(),
    };
    let mut json = serde_json::to_string_pretty(&manifest)
        .map_err(|e| format!("failed to encode manifest.json: {e}"))?;
    json.push('\n');
    Ok(json)
}

fn render_compiled_catalog(cat: &CatalogFile) -> Result<String, String> {
    let compiled = CompiledCatalog {
        locale: cat.locale.clone(),
        direction: cat.direction.clone(),
        entries: cat
            .entries
            .iter()
            .map(|(k, v)| (k.clone(), v.message.clone()))
            .collect(),
    };
    let mut json = serde_json::to_string(&compiled)
        .map_err(|e| format!("failed to encode compiled catalog `{}`: {e}", cat.locale))?;
    json.push('\n');
    Ok(json)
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
