//! Dart key enum and compile-time `const` locale catalog generation and drift checks.

use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::path::Path;

use crate::Finding;
use crate::io_util::read_string_opt;

use super::catalog::CatalogFile;
use super::{GENERATED_CATALOGS_DART, GENERATED_KEYS_DART};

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

fn escape_dart_single_quoted(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 8);
    for ch in s.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '\'' => out.push_str("\\'"),
            '$' => out.push_str("\\$"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c => out.push(c),
        }
    }
    out
}

pub(super) fn render_l10n_keys_dart(en: &CatalogFile) -> String {
    let mut out = String::with_capacity(en.entries.len() * 100 + 512);
    out.push_str("// GENERATED CODE. DO NOT MODIFY BY HAND.\n");
    out.push_str("// Source: l10n/catalog/en.bistre-l10n.json\n");
    out.push_str("// Run: just i18n-gen\n");
    out.push_str("// dart format off\n\n");
    out.push_str("/// Compile-time checked localization keys backed by const ICU catalogs.\n");
    out.push_str("enum L10nKey {\n");

    let keys: Vec<&String> = en.entries.keys().collect();
    for (idx, key) in keys.iter().enumerate() {
        let ident = key_to_dart_ident(key);
        let suffix = if idx + 1 == keys.len() { ";" } else { "," };
        let _ = writeln!(out, "  {ident}('{key}'){suffix}");
    }

    out.push_str("\n  const L10nKey(this.key);\n");
    out.push_str("  final String key;\n\n");
    out.push_str("  static const Map<String, L10nKey> byKey = <String, L10nKey>{\n");
    for key in &keys {
        let ident = key_to_dart_ident(key);
        let _ = writeln!(out, "    '{key}': L10nKey.{ident},");
    }
    out.push_str("  };\n");
    out.push_str("}\n");
    out
}

pub(super) fn render_l10n_catalogs_dart(catalogs: &BTreeMap<String, CatalogFile>) -> String {
    let total_entries: usize = catalogs.values().map(|c| c.entries.len()).sum();
    let mut out = String::with_capacity(total_entries * 64 + 1024);
    out.push_str("// GENERATED CODE. DO NOT MODIFY BY HAND.\n");
    out.push_str("// Source: l10n/catalog/*.bistre-l10n.json\n");
    out.push_str("// Run: just i18n-gen\n");
    out.push_str("// dart format off\n\n");
    out.push_str("import 'dart:ui' show TextDirection;\n\n");
    out.push_str("import 'bistre_localizations.dart' show BistreLocaleCatalog;\n\n");
    out.push_str(
        "/// Compile-time bundled localization catalogs (zero runtime JSON decoding or heap maps).\n",
    );
    out.push_str(
        "const Map<String, BistreLocaleCatalog> kBundledLocaleCatalogs = <String, BistreLocaleCatalog>{\n",
    );
    for (locale, cat) in catalogs {
        let dir = if cat.direction == "rtl" {
            "TextDirection.rtl"
        } else {
            "TextDirection.ltr"
        };
        let _ = writeln!(out, "  '{locale}': BistreLocaleCatalog(");
        let _ = writeln!(out, "    locale: '{locale}',");
        let _ = writeln!(out, "    direction: {dir},");
        out.push_str("    messages: <String, String>{\n");
        for (key, entry) in &cat.entries {
            let escaped = escape_dart_single_quoted(&entry.message);
            let _ = writeln!(out, "      '{key}': '{escaped}',");
        }
        out.push_str("    },\n");
        out.push_str("  ),\n");
    }
    out.push_str("};\n");
    out
}

pub(super) fn check_generated_artifacts(
    repo_root: &Path,
    catalogs: &BTreeMap<String, CatalogFile>,
    en: &CatalogFile,
    findings: &mut Vec<Finding>,
) {
    let expected_keys = render_l10n_keys_dart(en);
    let actual_keys = read_string_opt(&repo_root.join(GENERATED_KEYS_DART)).unwrap_or_default();
    if normalize_eol(&actual_keys) != normalize_eol(&expected_keys) {
        findings.push(Finding::error(
            GENERATED_KEYS_DART,
            1,
            "i18n-drift",
            "Generated Dart keys file is out of date.",
            "Run `just i18n-gen` and commit the updated file.",
        ));
    }

    let expected_catalogs = render_l10n_catalogs_dart(catalogs);
    let actual_catalogs =
        read_string_opt(&repo_root.join(GENERATED_CATALOGS_DART)).unwrap_or_default();
    if normalize_eol(&actual_catalogs) != normalize_eol(&expected_catalogs) {
        findings.push(Finding::error(
            GENERATED_CATALOGS_DART,
            1,
            "i18n-drift",
            "Generated Dart const localization catalogs file is out of date.",
            "Run `just i18n-gen` and commit the updated file.",
        ));
    }
}

fn normalize_eol(s: &str) -> String {
    s.replace("\r\n", "\n")
}
