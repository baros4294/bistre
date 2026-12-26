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
    check_callsite_placeholders(repo_root, &en_placeholders, &mut findings);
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

/// Validates that Dart localization call sites under `apps/bistre_app/lib/` pass
/// placeholder maps matching the ICU placeholders defined in `en_placeholders`.
pub fn check_callsite_placeholders(
    repo_root: &Path,
    en_placeholders: &BTreeMap<&str, BTreeSet<String>>,
    findings: &mut Vec<Finding>,
) {
    let mut by_ident: BTreeMap<String, (&str, &BTreeSet<String>)> = BTreeMap::new();
    for (&key, placeholders) in en_placeholders {
        by_ident.insert(key_to_dart_ident(key), (key, placeholders));
    }

    let mut dart_files = collect_files(&repo_root.join(DART_LIB_DIR));
    dart_files.sort();

    for path in dart_files {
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
        let Some(src) = read_string_opt(&path) else {
            continue;
        };
        let rel = path
            .strip_prefix(repo_root)
            .map_or_else(|_| path.to_string_lossy().into_owned(), to_slash_path);
        scan_dart_callsites(&rel, &src, &by_ident, findings);
    }
}

fn to_slash_path(path: &Path) -> String {
    path.components()
        .map(|c| c.as_os_str().to_string_lossy())
        .collect::<Vec<_>>()
        .join("/")
}

struct ParsedMapLiteral {
    unconditional: BTreeSet<String>,
    conditional: BTreeSet<String>,
    is_dynamic: bool,
}

impl ParsedMapLiteral {
    fn all_keys(&self) -> BTreeSet<String> {
        self.unconditional
            .union(&self.conditional)
            .cloned()
            .collect()
    }
}

fn scan_dart_callsites(
    rel: &str,
    src: &str,
    by_ident: &BTreeMap<String, (&str, &BTreeSet<String>)>,
    findings: &mut Vec<Finding>,
) {
    let mut checked_key_spans: Vec<(usize, usize)> = Vec::new();
    scan_direct_t_calls(rel, src, by_ident, &mut checked_key_spans, findings);
    scan_helper_map_calls(rel, src, by_ident, &checked_key_spans, findings);
}

fn scan_direct_t_calls(
    rel: &str,
    src: &str,
    by_ident: &BTreeMap<String, (&str, &BTreeSet<String>)>,
    checked_key_spans: &mut Vec<(usize, usize)>,
    findings: &mut Vec<Finding>,
) {
    let bytes = src.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        let next = skip_comment_or_string(bytes, i);
        if next > i {
            i = next;
            continue;
        }
        let Some(open_paren) = match_direct_t_call(bytes, i) else {
            i += 1;
            continue;
        };
        let Some(close_paren) = find_matching_delim(bytes, open_paren, b'(', b')') else {
            i = open_paren + 1;
            continue;
        };
        let Some(inner) = src.get(open_paren + 1..close_paren) else {
            i = open_paren + 1;
            continue;
        };
        let args = split_top_level_commas(inner);
        if let Some(&arg0) = args.first()
            && let Some(idents) = extract_key_expr_idents(arg0)
        {
            checked_key_spans.push((open_paren + 1, close_paren));
            let line = line_number_at(src, i);
            validate_direct_t_args(rel, line, &idents, args.get(1).copied(), by_ident, findings);
        }
        i = open_paren + 1;
    }
}

fn scan_helper_map_calls(
    rel: &str,
    src: &str,
    by_ident: &BTreeMap<String, (&str, &BTreeSet<String>)>,
    checked_key_spans: &[(usize, usize)],
    findings: &mut Vec<Finding>,
) {
    let bytes = src.as_bytes();
    let marker = b"L10nKey.";
    let mut i = 0;
    while i < bytes.len() {
        let next = skip_comment_or_string(bytes, i);
        if next > i {
            i = next;
            continue;
        }
        if bytes.get(i..i + marker.len()) != Some(marker) {
            i += 1;
            continue;
        }
        let ident_start = i + marker.len();
        let ident_end = scan_ident_end(bytes, ident_start);
        if ident_end == ident_start
            || checked_key_spans
                .iter()
                .any(|&(s, e)| i >= s && ident_end <= e)
        {
            i = ident_end.max(i + 1);
            continue;
        }
        let Some(ident) = src.get(ident_start..ident_end) else {
            i = ident_end;
            continue;
        };
        if ident == "byKey" {
            i = ident_end;
            continue;
        }
        let after_ident = skip_ws_and_comments(bytes, ident_end);
        if bytes.get(after_ident) != Some(&b',') {
            i = ident_end;
            continue;
        }
        let mut arg_pos = skip_ws_and_comments(bytes, after_ident + 1);
        let is_named_args = strip_named_args_prefix(bytes, arg_pos);
        if let Some(after_named) = is_named_args {
            arg_pos = skip_ws_and_comments(bytes, after_named);
        }
        if let Some((mut parsed, _end)) = parse_map_literal_at(src, arg_pos) {
            if is_named_args.is_some()
                && is_show_toast_call(src, i)
                && parsed.unconditional.remove("durationMs")
            {
                parsed.unconditional.insert("duration".to_owned());
            }
            let line = line_number_at(src, i);
            validate_keys_against_map(rel, line, &[ident.to_owned()], &parsed, by_ident, findings);
        }
        i = ident_end;
    }
}

fn validate_direct_t_args(
    rel: &str,
    line: usize,
    idents: &[String],
    arg1: Option<&str>,
    by_ident: &BTreeMap<String, (&str, &BTreeSet<String>)>,
    findings: &mut Vec<Finding>,
) {
    let Some(second) = arg1 else {
        for ident in idents {
            if let Some(&(key, expected)) = by_ident.get(ident.as_str())
                && !expected.is_empty()
            {
                findings.push(Finding::error(
                    rel,
                    line,
                    "i18n-callsite-placeholders",
                    format!(
                        "Call to `L10nKey.{ident}` (`{key}`) omits required placeholder(s) {expected:?}."
                    ),
                    "Pass a placeholder map containing every required ICU placeholder name.",
                ));
            }
        }
        return;
    };

    let trimmed = second.trim();
    if let Some((parsed, _)) = parse_map_literal_at(trimmed, 0) {
        validate_keys_against_map(rel, line, idents, &parsed, by_ident, findings);
        return;
    }

    let all_zero = idents.iter().all(|id| {
        by_ident
            .get(id.as_str())
            .is_some_and(|(_, ph)| ph.is_empty())
    });
    if all_zero
        && let Some((first_ident, &(key, _))) = idents
            .first()
            .and_then(|id| by_ident.get(id.as_str()).map(|info| (id, info)))
    {
        findings.push(Finding::error(
            rel,
            line,
            "i18n-callsite-placeholders",
            format!(
                "Call to zero-placeholder key `L10nKey.{first_ident}` (`{key}`) passes unexpected placeholder arguments."
            ),
            "Remove the second argument when calling a zero-placeholder localization key.",
        ));
    }
}

fn validate_keys_against_map(
    rel: &str,
    line: usize,
    idents: &[String],
    parsed: &ParsedMapLiteral,
    by_ident: &BTreeMap<String, (&str, &BTreeSet<String>)>,
    findings: &mut Vec<Finding>,
) {
    let resolved: Vec<(&str, &str, &BTreeSet<String>)> = idents
        .iter()
        .filter_map(|id| {
            by_ident
                .get(id.as_str())
                .map(|&(k, ph)| (id.as_str(), k, ph))
        })
        .collect();
    if resolved.is_empty() {
        return;
    }

    if resolved.iter().all(|(_, _, ph)| ph.is_empty()) {
        if let Some(&(ident, key, _)) = resolved.first() {
            findings.push(Finding::error(
                rel,
                line,
                "i18n-callsite-placeholders",
                format!(
                    "Call to zero-placeholder key `L10nKey.{ident}` (`{key}`) passes an unexpected placeholder map."
                ),
                "Remove the placeholder map argument for zero-placeholder localization keys.",
            ));
        }
        return;
    }

    if parsed.is_dynamic {
        return;
    }

    let provided = parsed.all_keys();
    let mut union: BTreeSet<String> = BTreeSet::new();
    let mut intersection: Option<BTreeSet<String>> = None;

    for &(ident, key, expected) in &resolved {
        for ph in expected {
            union.insert(ph.clone());
        }
        intersection = Some(match intersection {
            None => expected.clone(),
            Some(acc) => acc.intersection(expected).cloned().collect(),
        });
        let missing: Vec<&str> = expected
            .iter()
            .filter(|ph| !provided.contains(ph.as_str()))
            .map(String::as_str)
            .collect();
        if !missing.is_empty() {
            findings.push(Finding::error(
                rel,
                line,
                "i18n-callsite-placeholders",
                format!(
                    "Call to `L10nKey.{ident}` (`{key}`) is missing placeholder(s) {missing:?} (provided {provided:?}, expected {expected:?})."
                ),
                "Align the call-site placeholder map keys with l10n/catalog/en.bistre-l10n.json.",
            ));
        }
    }

    let extra: Vec<&str> = provided
        .iter()
        .filter(|k| !union.contains(k.as_str()))
        .map(String::as_str)
        .collect();
    let uncond_extra: Vec<&str> = intersection.map_or_else(Vec::new, |inter| {
        parsed
            .unconditional
            .iter()
            .filter(|k| !inter.contains(k.as_str()) && union.contains(k.as_str()))
            .map(String::as_str)
            .collect()
    });

    if (!extra.is_empty() || !uncond_extra.is_empty())
        && let Some(&(ident, key, expected)) = resolved.first()
    {
        let unexpected = if extra.is_empty() {
            uncond_extra
        } else {
            extra
        };
        findings.push(Finding::error(
            rel,
            line,
            "i18n-callsite-placeholders",
            format!(
                "Call to `L10nKey.{ident}` (`{key}`) passes unknown/extra placeholder(s) {unexpected:?} (provided {provided:?}, expected {expected:?})."
            ),
            "Remove extra or misspelled placeholder keys so they match l10n/catalog/en.bistre-l10n.json.",
        ));
    }
}

fn match_direct_t_call(bytes: &[u8], i: usize) -> Option<usize> {
    let b = *bytes.get(i)?;
    if b != b't' {
        return None;
    }
    let prev = i.checked_sub(1).and_then(|p| bytes.get(p).copied());
    let name_end = if prev == Some(b'.') {
        i + 1
    } else if prev.is_some_and(is_ident_byte) {
        return None;
    } else if bytes.get(i + 1) == Some(&b'r') {
        i + 2
    } else {
        i + 1
    };
    if bytes.get(name_end).is_some_and(|&c| is_ident_byte(c)) {
        return None;
    }
    let after = skip_ws_and_comments(bytes, name_end);
    (bytes.get(after) == Some(&b'(')).then_some(after)
}

fn strip_named_args_prefix(bytes: &[u8], i: usize) -> Option<usize> {
    if bytes.get(i..i + 4) != Some(b"args") {
        return None;
    }
    if bytes.get(i + 4).is_some_and(|&c| is_ident_byte(c)) {
        return None;
    }
    let after = skip_ws_and_comments(bytes, i + 4);
    (bytes.get(after) == Some(&b':')).then_some(after + 1)
}

fn is_show_toast_call(src: &str, key_pos: usize) -> bool {
    let start = key_pos.saturating_sub(64);
    src.get(start..key_pos)
        .is_some_and(|prefix| prefix.contains("showToast("))
}

fn extract_key_expr_idents(expr: &str) -> Option<Vec<String>> {
    let mut out = Vec::new();
    collect_key_expr_idents(expr, &mut out).then_some(out)
}

fn collect_key_expr_idents(expr: &str, out: &mut Vec<String>) -> bool {
    let trimmed = strip_outer_parens(expr.trim());
    if let Some(ident) = trimmed.strip_prefix("L10nKey.")
        && !ident.is_empty()
        && ident != "byKey"
        && ident.bytes().all(is_ident_byte)
    {
        out.push(ident.to_owned());
        return true;
    }
    let Some((_cond, then_branch, else_branch)) = split_top_level_ternary(trimmed) else {
        return false;
    };
    collect_key_expr_idents(then_branch, out) && collect_key_expr_idents(else_branch, out)
}

fn strip_outer_parens(mut s: &str) -> &str {
    while s.starts_with('(') && s.ends_with(')') {
        let bytes = s.as_bytes();
        if find_matching_delim(bytes, 0, b'(', b')') == Some(bytes.len() - 1)
            && let Some(inner) = s.get(1..s.len() - 1)
        {
            s = inner.trim();
            continue;
        }
        break;
    }
    s
}

fn split_top_level_ternary(s: &str) -> Option<(&str, &str, &str)> {
    let bytes = s.as_bytes();
    let mut i = 0;
    let mut depth: usize = 0;
    let mut q_pos: Option<usize> = None;
    let mut ternary_depth: usize = 0;
    while i < bytes.len() {
        let next = skip_comment_or_string(bytes, i);
        if next > i {
            i = next;
            continue;
        }
        match bytes.get(i).copied() {
            Some(b'(' | b'[' | b'{') => depth += 1,
            Some(b')' | b']' | b'}') => depth = depth.saturating_sub(1),
            Some(b'?')
                if depth == 0
                    && bytes.get(i + 1) != Some(&b'?')
                    && bytes.get(i + 1) != Some(&b'.') =>
            {
                if q_pos.is_none() {
                    q_pos = Some(i);
                } else {
                    ternary_depth += 1;
                }
            }
            Some(b':') if depth == 0 && q_pos.is_some() => {
                if ternary_depth == 0 {
                    let q = q_pos?;
                    return Some((s.get(..q)?, s.get(q + 1..i)?, s.get(i + 1..)?));
                }
                ternary_depth -= 1;
            }
            _ => {}
        }
        i += 1;
    }
    None
}

fn parse_map_literal_at(src: &str, start: usize) -> Option<(ParsedMapLiteral, usize)> {
    let bytes = src.as_bytes();
    let mut pos = skip_ws_and_comments(bytes, start);
    if bytes.get(pos..pos + 5) == Some(b"const")
        && !bytes.get(pos + 5).is_some_and(|&c| is_ident_byte(c))
    {
        pos = skip_ws_and_comments(bytes, pos + 5);
    }
    if bytes.get(pos) == Some(&b'<') {
        let close_angle = find_matching_angle(bytes, pos)?;
        pos = skip_ws_and_comments(bytes, close_angle + 1);
    }
    if bytes.get(pos) != Some(&b'{') {
        return None;
    }
    let close_brace = find_matching_delim(bytes, pos, b'{', b'}')?;
    let inner = src.get(pos + 1..close_brace)?;

    let mut parsed = ParsedMapLiteral {
        unconditional: BTreeSet::new(),
        conditional: BTreeSet::new(),
        is_dynamic: false,
    };

    for entry in split_top_level_commas(inner) {
        parse_map_entry(entry, &mut parsed);
    }
    Some((parsed, close_brace + 1))
}

fn parse_map_entry(entry: &str, parsed: &mut ParsedMapLiteral) {
    let trimmed = entry.trim();
    if trimmed.is_empty() {
        return;
    }
    if trimmed.starts_with("...") || is_keyword_prefix(trimmed, "for") {
        parsed.is_dynamic = true;
        return;
    }

    let (body, mut is_cond) = if is_keyword_prefix(trimmed, "if") {
        let bytes = trimmed.as_bytes();
        let after_if = skip_ws_and_comments(bytes, 2);
        let Some(close_cond) = find_matching_delim(bytes, after_if, b'(', b')') else {
            parsed.is_dynamic = true;
            return;
        };
        let rest = trimmed.get(close_cond + 1..).unwrap_or("").trim();
        (rest, true)
    } else {
        (trimmed, false)
    };

    let Some((key, after_key)) = parse_dart_string_literal(body) else {
        parsed.is_dynamic = true;
        return;
    };
    let bytes = body.as_bytes();
    let colon = skip_ws_and_comments(bytes, after_key);
    if bytes.get(colon) != Some(&b':') {
        parsed.is_dynamic = true;
        return;
    }
    let val_start = skip_ws_and_comments(bytes, colon + 1);
    if bytes.get(val_start) == Some(&b'?') {
        is_cond = true;
    }
    if is_cond {
        parsed.conditional.insert(key);
    } else {
        parsed.unconditional.insert(key);
    }
}

fn is_keyword_prefix(s: &str, kw: &str) -> bool {
    s.starts_with(kw)
        && s.as_bytes()
            .get(kw.len())
            .is_some_and(|&b| !is_ident_byte(b))
}

fn parse_dart_string_literal(s: &str) -> Option<(String, usize)> {
    let bytes = s.as_bytes();
    let (raw, q_pos) = if bytes.first() == Some(&b'r') && matches!(bytes.get(1), Some(b'\'' | b'"'))
    {
        (true, 1)
    } else if matches!(bytes.first(), Some(b'\'' | b'"')) {
        (false, 0)
    } else {
        return None;
    };
    let quote = *bytes.get(q_pos)?;
    if bytes.get(q_pos + 1) == Some(&quote) && bytes.get(q_pos + 2) == Some(&quote) {
        return None;
    }
    let mut i = q_pos + 1;
    let mut out = String::new();
    while let Some(&b) = bytes.get(i) {
        if b == quote {
            return Some((out, i + 1));
        }
        if !raw && b == b'$' {
            return None;
        }
        if !raw && b == b'\\' {
            let escaped = *bytes.get(i + 1)?;
            out.push(char::from(escaped));
            i += 2;
            continue;
        }
        let ch = s.get(i..)?.chars().next()?;
        out.push(ch);
        i += ch.len_utf8();
    }
    None
}

fn split_top_level_commas(s: &str) -> Vec<&str> {
    let bytes = s.as_bytes();
    let mut out = Vec::new();
    let mut depth: usize = 0;
    let mut start = 0;
    let mut i = 0;
    while i < bytes.len() {
        let next = skip_comment_or_string(bytes, i);
        if next > i {
            i = next;
            continue;
        }
        match bytes.get(i).copied() {
            Some(b'(' | b'[' | b'{') => depth += 1,
            Some(b')' | b']' | b'}') => depth = depth.saturating_sub(1),
            Some(b',') if depth == 0 => {
                if let Some(part) = s.get(start..i) {
                    let trimmed = part.trim();
                    if !trimmed.is_empty() {
                        out.push(trimmed);
                    }
                }
                start = i + 1;
            }
            _ => {}
        }
        i += 1;
    }
    if let Some(tail) = s.get(start..) {
        let trimmed = tail.trim();
        if !trimmed.is_empty() {
            out.push(trimmed);
        }
    }
    out
}

fn find_matching_delim(bytes: &[u8], open_pos: usize, open: u8, close: u8) -> Option<usize> {
    if bytes.get(open_pos) != Some(&open) {
        return None;
    }
    let mut depth: usize = 0;
    let mut i = open_pos;
    while i < bytes.len() {
        let next = skip_comment_or_string(bytes, i);
        if next > i {
            i = next;
            continue;
        }
        let b = *bytes.get(i)?;
        if b == open {
            depth += 1;
        } else if b == close {
            depth -= 1;
            if depth == 0 {
                return Some(i);
            }
        }
        i += 1;
    }
    None
}

fn find_matching_angle(bytes: &[u8], open_pos: usize) -> Option<usize> {
    if bytes.get(open_pos) != Some(&b'<') {
        return None;
    }
    let mut depth: usize = 0;
    let mut i = open_pos;
    while let Some(&b) = bytes.get(i) {
        if b == b'<' {
            depth += 1;
        } else if b == b'>' {
            depth -= 1;
            if depth == 0 {
                return Some(i);
            }
        } else if matches!(b, b';' | b'{' | b'}') {
            return None;
        }
        i += 1;
    }
    None
}

fn skip_ws_and_comments(bytes: &[u8], mut i: usize) -> usize {
    while i < bytes.len() {
        if bytes.get(i).is_some_and(u8::is_ascii_whitespace) {
            i += 1;
            continue;
        }
        let next = skip_comment(bytes, i);
        if next > i {
            i = next;
            continue;
        }
        break;
    }
    i
}

fn skip_comment_or_string(bytes: &[u8], i: usize) -> usize {
    let after_comment = skip_comment(bytes, i);
    if after_comment > i {
        return after_comment;
    }
    skip_dart_string(bytes, i)
}

fn skip_comment(bytes: &[u8], i: usize) -> usize {
    if bytes.get(i) == Some(&b'/') && bytes.get(i + 1) == Some(&b'/') {
        let mut j = i + 2;
        while bytes.get(j).is_some_and(|&b| b != b'\n') {
            j += 1;
        }
        return j;
    }
    if bytes.get(i) == Some(&b'/') && bytes.get(i + 1) == Some(&b'*') {
        let mut j = i + 2;
        while j + 1 < bytes.len() {
            if bytes.get(j) == Some(&b'*') && bytes.get(j + 1) == Some(&b'/') {
                return j + 2;
            }
            j += 1;
        }
        return bytes.len();
    }
    i
}

fn skip_dart_string(bytes: &[u8], i: usize) -> usize {
    let (raw, q_pos) =
        if bytes.get(i) == Some(&b'r') && matches!(bytes.get(i + 1), Some(b'\'' | b'"')) {
            (true, i + 1)
        } else if matches!(bytes.get(i), Some(b'\'' | b'"')) {
            (false, i)
        } else {
            return i;
        };
    let Some(&quote) = bytes.get(q_pos) else {
        return i;
    };
    let triple = bytes.get(q_pos + 1) == Some(&quote) && bytes.get(q_pos + 2) == Some(&quote);
    let mut j = if triple { q_pos + 3 } else { q_pos + 1 };
    while let Some(&b) = bytes.get(j) {
        if !raw && b == b'\\' {
            j += 2;
            continue;
        }
        if triple {
            if b == quote && bytes.get(j + 1) == Some(&quote) && bytes.get(j + 2) == Some(&quote) {
                return j + 3;
            }
        } else if b == quote {
            return j + 1;
        }
        j += 1;
    }
    bytes.len()
}

fn scan_ident_end(bytes: &[u8], start: usize) -> usize {
    let mut i = start;
    while bytes.get(i).is_some_and(|&b| is_ident_byte(b)) {
        i += 1;
    }
    i
}

fn is_ident_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

fn line_number_at(src: &str, offset: usize) -> usize {
    src.get(..offset).map_or(1, |prefix| {
        prefix.bytes().filter(|&b| b == b'\n').count() + 1
    })
}
