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
    out.push_str(
        "  /// Resolves a raw dot-key to its [L10nKey] via binary search over [values].\n",
    );
    out.push_str("  static L10nKey? tryFromKey(String? raw) {\n");
    out.push_str("    if (raw == null || raw.isEmpty) return null;\n");
    out.push_str("    var lo = 0;\n");
    out.push_str("    var hi = values.length - 1;\n");
    out.push_str("    while (lo <= hi) {\n");
    out.push_str("      final mid = (lo + hi) >> 1;\n");
    out.push_str("      final candidate = values[mid];\n");
    out.push_str("      final cmp = candidate.key.compareTo(raw);\n");
    out.push_str("      if (cmp == 0) return candidate;\n");
    out.push_str("      if (cmp < 0) {\n");
    out.push_str("        lo = mid + 1;\n");
    out.push_str("      } else {\n");
    out.push_str("        hi = mid - 1;\n");
    out.push_str("      }\n");
    out.push_str("    }\n");
    out.push_str("    return null;\n");
    out.push_str("  }\n");
    out.push_str("}\n");
    out
}

pub(super) fn render_l10n_catalogs_dart(
    catalogs: &BTreeMap<String, CatalogFile>,
    en: &CatalogFile,
) -> String {
    let total_entries: usize = catalogs.len() * en.entries.len();
    let mut out = String::with_capacity(total_entries * 40 + 1024);
    out.push_str("// GENERATED CODE. DO NOT MODIFY BY HAND.\n");
    out.push_str("// Source: l10n/catalog/*.bistre-l10n.json\n");
    out.push_str("// Run: just i18n-gen\n");
    out.push_str("// dart format off\n\n");
    out.push_str("import 'dart:ui' show TextDirection;\n\n");
    out.push_str("import 'bistre_localizations.dart' show BistreLocaleCatalog;\n\n");
    out.push_str(
        "/// Compile-time bundled localization catalogs indexed 1-to-1 with L10nKey.values.\n",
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
        out.push_str("    messages: <String>[\n");
        for key in en.entries.keys() {
            let msg = cat.entries.get(key).map_or("", |e| e.message.as_str());
            let escaped = escape_dart_single_quoted(msg);
            let _ = writeln!(out, "      '{escaped}',");
        }
        out.push_str("    ],\n");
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

    let expected_catalogs = render_l10n_catalogs_dart(catalogs, en);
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
