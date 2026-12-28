//! Dart key enum and compressed binary locale asset generation.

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

pub(super) fn render_l10n_keys_dart(en: &CatalogFile, dynamic_keys: &BTreeSet<String>) -> String {
    let mut out = String::with_capacity(en.entries.len() * 64 + dynamic_keys.len() * 64 + 512);
    out.push_str("// GENERATED CODE. DO NOT MODIFY BY HAND.\n");
    out.push_str("// Source: l10n/catalog/en.bistre-l10n.json\n");
    out.push_str("// Run: just i18n-gen\n");
    out.push_str("// dart format off\n\n");
    out.push_str("/// Compile-time checked localization keys backed by indexed catalogs.\n");
    out.push_str("extension type const L10nKey(int index) {\n");

    let keys: Vec<&String> = en.entries.keys().collect();
    for (idx, key) in keys.iter().enumerate() {
        let ident = key_to_dart_ident(key);
        let _ = writeln!(out, "  static const L10nKey {ident} = L10nKey({idx});");
    }

    let _ = writeln!(
        out,
        "\n  /// Total number of localization keys in catalog order."
    );
    let _ = writeln!(out, "  static const int count = {};", keys.len());
    out.push_str("\n  /// Returns all localization keys in catalog index order.\n");
    out.push_str("  static List<L10nKey> get values =>\n");
    out.push_str("      List<L10nKey>.generate(count, L10nKey.new, growable: false);\n");
    out.push_str(
        "\n  /// Resolves a runtime wire dot-key (diagnostics, settings projection, dynamic errors).\n",
    );
    out.push_str("  static L10nKey? tryFromKey(String? raw) =>\n");
    out.push_str("      (raw == null || raw.isEmpty) ? null : kDynamicL10nKeys[raw];\n");
    out.push_str("}\n\n");
    out.push_str(
        "/// Packed sparse lookup table of runtime wire keys (`diag.*`, settings projection, dynamic errors).\n",
    );
    out.push_str("const String _kDynamicL10nKeysPacked =\n");
    let key_indices: BTreeMap<&str, usize> = keys
        .iter()
        .enumerate()
        .map(|(idx, key)| (key.as_str(), idx))
        .collect();
    let dynamic_entries: Vec<(&str, usize)> = dynamic_keys
        .iter()
        .filter_map(|key| {
            key_indices
                .get(key.as_str())
                .map(|&idx| (key.as_str(), idx))
        })
        .collect();
    if dynamic_entries.is_empty() {
        out.push_str("    '';\n\n");
    } else {
        for (pos, (key, idx)) in dynamic_entries.iter().enumerate() {
            let suffix = if pos + 1 < dynamic_entries.len() {
                "\\x00'\n"
            } else {
                "';\n\n"
            };
            let _ = write!(out, "    '{key}\\x00{idx}{suffix}");
        }
    }
    out.push_str("Map<String, L10nKey>? _kDynamicL10nKeysCache;\n\n");
    out.push_str(
        "/// Sparse lookup table of runtime wire keys (`diag.*`, settings projection, dynamic errors).\n",
    );
    out.push_str("Map<String, L10nKey> get kDynamicL10nKeys => _kDynamicL10nKeysCache ??= () {\n");
    out.push_str("  if (_kDynamicL10nKeysPacked.isEmpty) return const <String, L10nKey>{};\n");
    out.push_str("  final parts = _kDynamicL10nKeysPacked.split('\\x00');\n");
    out.push_str("  final map = <String, L10nKey>{};\n");
    out.push_str("  for (var i = 0; i + 1 < parts.length; i += 2) {\n");
    out.push_str("    map[parts[i]] = L10nKey(int.parse(parts[i + 1]));\n");
    out.push_str("  }\n");
    out.push_str("  return Map<String, L10nKey>.unmodifiable(map);\n");
    out.push_str("}();\n");
    out
}

fn write_latin1_bytes_literal(out: &mut String, bytes: &[u8]) {
    if bytes.is_empty() {
        out.push_str("    '';\n\n");
        return;
    }
    for (chunk_idx, chunk) in bytes.chunks(32).enumerate() {
        out.push_str("    '");
        for &b in chunk {
            match b {
                b'\\' => out.push_str("\\\\"),
                b'\'' => out.push_str("\\'"),
                b'$' => out.push_str("\\$"),
                0x20..=0x7E => out.push(char::from(b)),
                _ => {
                    let _ = write!(out, "\\x{b:02x}");
                }
            }
        }
        if (chunk_idx + 1) * 32 < bytes.len() {
            out.push_str("'\n");
        } else {
            out.push_str("';\n\n");
        }
    }
}

pub(super) fn render_l10n_catalogs_dart(
    catalogs: &BTreeMap<String, CatalogFile>,
    en: &CatalogFile,
) -> Result<String, String> {
    let mut out = String::with_capacity(en.entries.len() * 24 + catalogs.len() * 16 + 512);
    out.push_str("// GENERATED CODE. DO NOT MODIFY BY HAND.\n");
    out.push_str("// Source: l10n/catalog/*.bistre-l10n.json\n");
    out.push_str("// Run: just i18n-gen\n");
    out.push_str("// dart format off\n\n");
    out.push_str(
        "/// Gzip-compressed NUL-delimited English message table embedded synchronously for zero-I/O boot.\n",
    );
    out.push_str("const String kEnglishMessagesGzipLatin1 =\n");
    let mut packed = String::with_capacity(en.entries.len() * 24);
    for (idx, entry) in en.entries.values().enumerate() {
        if idx > 0 {
            packed.push('\0');
        }
        packed.push_str(&entry.message);
    }
    let mut encoder = GzBuilder::new()
        .mtime(0)
        .operating_system(255)
        .write(Vec::new(), Compression::best());
    encoder
        .write_all(packed.as_bytes())
        .map_err(|err| format!("gzip write failed for embedded `en` catalog: {err}"))?;
    let compressed = encoder
        .finish()
        .map_err(|err| format!("gzip finish failed for embedded `en` catalog: {err}"))?;
    write_latin1_bytes_literal(&mut out, &compressed);
    out.push_str(
        "/// Non-English locale codes packaged as gzip-compressed binary assets under `assets/l10n/`.\n",
    );
    out.push_str("const Set<String> kLazyLocaleAssets = <String>{\n");
    for locale in catalogs.keys().filter(|l| l.as_str() != "en") {
        let _ = writeln!(out, "  '{locale}',");
    }
    out.push_str("};\n");
    Ok(out)
}

/// Encodes a locale catalog into a deterministic gzip-compressed binary table.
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

    match render_l10n_catalogs_dart(catalogs, en) {
        Ok(expected_catalogs) => {
            let actual_catalogs =
                read_string_opt(&repo_root.join(GENERATED_CATALOGS_DART)).unwrap_or_default();
            if normalize_eol(&actual_catalogs) != normalize_eol(&expected_catalogs) {
                findings.push(Finding::error(
                    GENERATED_CATALOGS_DART,
                    1,
                    "i18n-drift",
                    "Generated Dart localization asset registry is out of date.",
                    "Run `just i18n-gen` and commit the updated file.",
                ));
            }
        }
        Err(err) => {
            findings.push(Finding::error(
                GENERATED_CATALOGS_DART,
                1,
                "i18n-encode",
                format!("Failed to render embedded English catalog: {err}"),
                "Fix the English catalog encoding error and re-run `just i18n-gen`.",
            ));
        }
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
