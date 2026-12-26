//! Dart key enum, manifest, and compact locale asset generation and drift checks.

use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::path::Path;

use serde::Serialize;

use crate::Finding;
use crate::io_util::read_string_opt;

use super::catalog::CatalogFile;
use super::{ASSETS_L10N_DIR, CATALOG_SUFFIX, GENERATED_KEYS_DART};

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

pub(super) fn render_l10n_keys_dart(en: &CatalogFile) -> String {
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

pub(super) fn render_manifest_json(locales: &[String]) -> Result<String, String> {
    let manifest = L10nManifest {
        locales: locales.to_vec(),
    };
    let mut json = serde_json::to_string_pretty(&manifest)
        .map_err(|e| format!("failed to encode manifest.json: {e}"))?;
    json.push('\n');
    Ok(json)
}

pub(super) fn render_compiled_catalog(cat: &CatalogFile) -> Result<String, String> {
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

pub(super) fn check_generated_artifacts(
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
