//! Dart key enum, English-only `const` catalog, and compressed binary locale asset generation.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;
use std::fs;
use std::io::Write as _;
use std::path::Path;

use flate2::{Compression, GzBuilder};

use crate::Finding;
use crate::io_util::{read_bytes_opt, read_string_opt};

use super::catalog::CatalogFile;
use super::{GENERATED_ASSETS_DIR, GENERATED_CATALOGS_DART, GENERATED_KEYS_DART};

pub(super) const LOCALE_BIN_MAGIC: &[u8; 4] = b"BL10";
pub(super) const LOCALE_BIN_VERSION: u8 = 1;
pub(super) const LOCALE_BIN_FLAG_RTL: u8 = 1;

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

pub(super) fn render_l10n_keys_dart(en: &CatalogFile, dynamic_keys: &BTreeSet<String>) -> String {
    let mut out = String::with_capacity(en.entries.len() * 36 + dynamic_keys.len() * 64 + 512);
    out.push_str("// GENERATED CODE. DO NOT MODIFY BY HAND.\n");
    out.push_str("// Source: l10n/catalog/en.bistre-l10n.json\n");
    out.push_str("// Run: just i18n-gen\n");
    out.push_str("// dart format off\n\n");
    out.push_str("/// Compile-time checked localization keys backed by indexed catalogs.\n");
    out.push_str("enum L10nKey {\n");

    let keys: Vec<&String> = en.entries.keys().collect();
    for (idx, key) in keys.iter().enumerate() {
        let ident = key_to_dart_ident(key);
        let suffix = if idx + 1 == keys.len() { ";" } else { "," };
        let _ = writeln!(out, "  {ident}{suffix}");
    }

    out.push_str(
        "\n  /// Resolves a runtime wire dot-key (diagnostics, settings projection, dynamic errors).\n",
    );
    out.push_str("  static L10nKey? tryFromKey(String? raw) =>\n");
    out.push_str("      (raw == null || raw.isEmpty) ? null : kDynamicL10nKeys[raw];\n");
    out.push_str("}\n\n");
    out.push_str(
        "/// Sparse lookup table of runtime wire keys (`diag.*`, settings projection, dynamic errors).\n",
    );
    out.push_str("const Map<String, L10nKey> kDynamicL10nKeys = <String, L10nKey>{\n");
    for key in dynamic_keys {
        if en.entries.contains_key(key) {
            let ident = key_to_dart_ident(key);
            let _ = writeln!(out, "  '{key}': L10nKey.{ident},");
        }
    }
    out.push_str("};\n");
    out
}

pub(super) fn render_l10n_catalogs_dart(
    catalogs: &BTreeMap<String, CatalogFile>,
    en: &CatalogFile,
) -> String {
    let mut out = String::with_capacity(en.entries.len() * 44 + 512);
    out.push_str("// GENERATED CODE. DO NOT MODIFY BY HAND.\n");
    out.push_str("// Source: l10n/catalog/en.bistre-l10n.json\n");
    out.push_str("// Run: just i18n-gen\n");
    out.push_str("// dart format off\n\n");
    out.push_str("/// Non-English locale codes packaged as lazy gzip-compressed assets under `assets/l10n/`.\n");
    out.push_str("const Set<String> kLazyLocaleAssets = <String>{\n");
    for locale in catalogs.keys() {
        if locale != "en" {
            let _ = writeln!(out, "  '{locale}',");
        }
    }
    out.push_str("};\n\n");
    out.push_str(
        "/// Compile-time English localization messages indexed 1-to-1 with `L10nKey.values`.\n",
    );
    out.push_str("const List<String> kEnglishLocaleMessages = <String>[\n");
    for key in en.entries.keys() {
        let msg = en.entries.get(key).map_or("", |e| e.message.as_str());
        let escaped = escape_dart_single_quoted(msg);
        let _ = writeln!(out, "  '{escaped}',");
    }
    out.push_str("];\n");
    out
}

/// Encodes one non-English locale catalog into a deterministic gzip-compressed binary table.
///
/// Format before gzip:
/// - 4 bytes magic `"BL10"`
/// - 1 byte version (`1`)
/// - 1 byte flags (`bit 0 = 1` for RTL, `0` for LTR)
/// - 4 bytes little-endian `u32` entry count (aligned 1-to-1 with `L10nKey.values`)
/// - For each key in `en.entries.keys()`: `u32` LE byte length + UTF-8 message bytes
pub(super) fn encode_locale_bin_gz(cat: &CatalogFile, en: &CatalogFile) -> Result<Vec<u8>, String> {
    let count = u32::try_from(en.entries.len())
        .map_err(|_| "l10n catalog entry count exceeds u32".to_owned())?;
    let mut raw = Vec::with_capacity(en.entries.len() * 32 + 16);
    raw.extend_from_slice(LOCALE_BIN_MAGIC);
    raw.push(LOCALE_BIN_VERSION);
    let flags = if cat.direction == "rtl" {
        LOCALE_BIN_FLAG_RTL
    } else {
        0
    };
    raw.push(flags);
    raw.extend_from_slice(&count.to_le_bytes());

    for key in en.entries.keys() {
        let msg = cat.entries.get(key).map_or("", |e| e.message.as_str());
        let bytes = msg.as_bytes();
        let len = u32::try_from(bytes.len())
            .map_err(|_| format!("l10n message `{key}` exceeds u32 length"))?;
        raw.extend_from_slice(&len.to_le_bytes());
        raw.extend_from_slice(bytes);
    }

    let mut encoder = GzBuilder::new()
        .mtime(0)
        .operating_system(255)
        .write(Vec::new(), Compression::best());
    encoder
        .write_all(&raw)
        .map_err(|err| format!("gzip write failed for `{}`: {err}", cat.locale))?;
    encoder
        .finish()
        .map_err(|err| format!("gzip finish failed for `{}`: {err}", cat.locale))
}

pub(super) fn locale_asset_rel_path(locale: &str) -> String {
    format!("{GENERATED_ASSETS_DIR}/{locale}.bin.gz")
}

pub(super) fn check_generated_artifacts(
    repo_root: &Path,
    catalogs: &BTreeMap<String, CatalogFile>,
    en: &CatalogFile,
    dynamic_keys: &BTreeSet<String>,
    findings: &mut Vec<Finding>,
) {
    let expected_keys = render_l10n_keys_dart(en, dynamic_keys);
    let actual_keys = read_string_opt(&repo_root.join(GENERATED_KEYS_DART)).unwrap_or_default();
    if normalize_eol(&actual_keys) != normalize_eol(&expected_keys) {
        findings.push(Finding::error(
            GENERATED_KEYS_DART,
            1,
            "i18n-drift",
            "Generated Dart keys and sparse dynamic key table are out of date.",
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
            "Generated Dart English const localization catalog is out of date.",
            "Run `just i18n-gen` and commit the updated file.",
        ));
    }

    let mut expected_assets = BTreeSet::new();
    for (locale, cat) in catalogs {
        if locale == "en" {
            continue;
        }
        let rel = locale_asset_rel_path(locale);
        expected_assets.insert(format!("{locale}.bin.gz"));
        match encode_locale_bin_gz(cat, en) {
            Ok(expected_bytes) => {
                let actual_bytes = read_bytes_opt(&repo_root.join(&rel));
                if actual_bytes.as_deref() != Some(expected_bytes.as_slice()) {
                    findings.push(Finding::error(
                        &rel,
                        1,
                        "i18n-drift",
                        format!(
                            "Generated compressed locale asset `{rel}` is missing or out of date."
                        ),
                        "Run `just i18n-gen` and commit the updated asset.",
                    ));
                }
            }
            Err(err) => {
                findings.push(Finding::error(
                    &rel,
                    1,
                    "i18n-encode",
                    format!("Failed to encode compressed locale asset: {err}"),
                    "Fix the catalog entries and re-run `just i18n-gen`.",
                ));
            }
        }
    }

    if let Ok(entries) = fs::read_dir(repo_root.join(GENERATED_ASSETS_DIR)) {
        for entry in entries.flatten() {
            if let Ok(name) = entry.file_name().into_string()
                && name.ends_with(".bin.gz")
                && !expected_assets.contains(&name)
            {
                let rel = format!("{GENERATED_ASSETS_DIR}/{name}");
                findings.push(Finding::error(
                    &rel,
                    1,
                    "i18n-drift",
                    format!("Stale compressed locale asset `{rel}` has no matching catalog."),
                    "Delete the stale asset and run `just i18n-gen`.",
                ));
            }
        }
    }
}

fn normalize_eol(s: &str) -> String {
    s.replace("\r\n", "\n")
}
