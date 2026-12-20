//! Rust `DiagnosticKey` consistency and byte-for-byte sync checks for generated Dart keys and assets.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use serde::Serialize;
use serde_json::Value;

use crate::Finding;
use crate::guard::fs_util::{lazy_re, normalize_lf, push_fmt, read_string_opt};
use crate::guard::gates::i18n_catalog::ParsedCatalog;

lazy_re!(
    RE_RUST_DIAG_KEY,
    r#"#\[serde\(rename\s*=\s*"(diag\.[a-z0-9_.]+)"\)\]"#
);
lazy_re!(RE_KEY_SPLIT, r"[._-]+");

#[derive(Serialize)]
struct CompactCatalog<'a> {
    locale: &'a str,
    direction: &'a str,
    entries: BTreeMap<String, String>,
}

#[derive(Serialize)]
struct AssetManifest<'a> {
    locales: &'a [String],
}

pub(crate) fn validate_rust_diagnostic_keys(
    repo_root: &Path,
    master_entries: &serde_json::Map<String, Value>,
    findings: &mut Vec<Finding>,
) {
    let rel = "crates/bistre-protocol/src/lib.rs";
    let Some(src) = read_string_opt(&repo_root.join(rel)) else {
        findings.push(Finding::error(
            rel,
            1,
            "rust-diag-sync",
            format!("Missing Rust protocol file: {rel}"),
            "Restore crates/bistre-protocol/src/lib.rs.",
        ));
        return;
    };
    let rust_keys: BTreeSet<String> = RE_RUST_DIAG_KEY.as_ref().map_or_else(BTreeSet::new, |re| {
        re.captures_iter(&src)
            .filter_map(|c| c.get(1).map(|m| m.as_str().to_owned()))
            .collect()
    });
    if rust_keys.is_empty() {
        findings.push(Finding::error(
            rel,
            1,
            "rust-diag-sync",
            format!("Failed to discover any DiagnosticKey entries in {rel}"),
            "Ensure DiagnosticKey serde renames are present in bistre-protocol.",
        ));
        return;
    }
    for key in &rust_keys {
        if !master_entries.contains_key(key) {
            findings.push(Finding::error(
                "l10n/catalog/en.bistre-l10n.json",
                1,
                "rust-diag-sync",
                format!("Rust DiagnosticKey \"{key}\" is missing from en.bistre-l10n.json"),
                "Add the diagnostic key to l10n/catalog/*.bistre-l10n.json and run `just i18n-gen`.",
            ));
        }
    }
    for key in master_entries.keys() {
        if key.starts_with("diag.") && !rust_keys.contains(key) {
            findings.push(Finding::error(
                "l10n/catalog/en.bistre-l10n.json",
                1,
                "rust-diag-sync",
                format!("Orphaned diagnostic key \"{key}\" in en.bistre-l10n.json has no Rust DiagnosticKey"),
                "Remove orphaned diag.* entries from l10n catalogs and run `just i18n-gen`.",
            ));
        }
    }
}

pub(crate) fn validate_generated_sync(
    repo_root: &Path,
    master_entries: &serde_json::Map<String, Value>,
    catalogs: &[ParsedCatalog],
    findings: &mut Vec<Finding>,
) {
    let dart_rel = "apps/bistre_app/lib/l10n/l10n_keys.g.dart";
    let expected_dart = normalize_lf(&render_l10n_keys_dart(master_entries));
    match read_string_opt(&repo_root.join(dart_rel)) {
        None => findings.push(Finding::error(
            dart_rel,
            1,
            "i18n-sync",
            format!("Missing generated file {dart_rel}; run `just i18n-gen`."),
            "Run `just i18n-gen` to regenerate l10n keys and assets.",
        )),
        Some(actual) if normalize_lf(&actual) != expected_dart => findings.push(Finding::error(
            dart_rel,
            1,
            "i18n-sync",
            format!("Stale generated file {dart_rel}; run `just i18n-gen`."),
            "Run `just i18n-gen` to update generated l10n keys.",
        )),
        Some(_) => {}
    }

    let mut locales = Vec::new();
    for cat in catalogs {
        locales.push(cat.locale.clone());
        let asset_rel = format!("apps/bistre_app/assets/l10n/{}", cat.file_name);
        let expected = normalize_lf(&render_compact_catalog_json(cat));
        match read_string_opt(&repo_root.join(&asset_rel)) {
            None => findings.push(Finding::error(
                &asset_rel,
                1,
                "i18n-sync",
                format!("Missing bundled asset {asset_rel}; run `just i18n-gen`."),
                "Run `just i18n-gen` to regenerate bundled locale assets.",
            )),
            Some(actual) if normalize_lf(&actual) != expected => findings.push(Finding::error(
                &asset_rel,
                1,
                "i18n-sync",
                format!(
                    "Bundled asset {asset_rel} is out of sync with {}; run `just i18n-gen`.",
                    cat.rel
                ),
                "Run `just i18n-gen` to sync bundled locale assets.",
            )),
            Some(_) => {}
        }
    }
    check_manifest_sync(repo_root, &mut locales, findings);
}

fn check_manifest_sync(repo_root: &Path, locales: &mut [String], findings: &mut Vec<Finding>) {
    locales.sort();
    let manifest_rel = "apps/bistre_app/assets/l10n/manifest.json";
    let expected = match serde_json::to_string_pretty(&AssetManifest { locales }) {
        Ok(s) => format!("{s}\n"),
        Err(_) => String::new(),
    };
    match read_string_opt(&repo_root.join(manifest_rel)) {
        None => findings.push(Finding::error(
            manifest_rel,
            1,
            "i18n-sync",
            format!("Missing {manifest_rel}; run `just i18n-gen`."),
            "Run `just i18n-gen` to generate l10n manifest.json.",
        )),
        Some(actual) if normalize_lf(&actual) != normalize_lf(&expected) => {
            findings.push(Finding::error(
                manifest_rel,
                1,
                "i18n-sync",
                format!("Stale {manifest_rel}; run `just i18n-gen`."),
                "Run `just i18n-gen` to update l10n manifest.json.",
            ));
        }
        Some(_) => {}
    }
}

fn render_l10n_keys_dart(entries: &serde_json::Map<String, Value>) -> String {
    let mut keys: Vec<&str> = entries.keys().map(String::as_str).collect();
    keys.sort_unstable();
    let mut buf = String::from(
        "// GENERATED CODE. DO NOT MODIFY BY HAND.\n\
         // Source: l10n/catalog/en.bistre-l10n.json\n\
         // Run: dart run tools/bistre_i18n/bin/bistre_i18n.dart gen\n\n\
         /// Compile-time checked localization keys backed by runtime ICU catalogs.\n\
         enum L10nKey {\n",
    );
    for (i, &dot_key) in keys.iter().enumerate() {
        let enum_name = to_camel_case(dot_key);
        let sep = if i + 1 == keys.len() { ';' } else { ',' };
        let single = format!("  {enum_name}('{dot_key}'){sep}");
        if single.len() > 80 {
            push_fmt(
                &mut buf,
                format_args!("  {enum_name}(\n    '{dot_key}',\n  ){sep}\n"),
            );
        } else {
            push_fmt(&mut buf, format_args!("{single}\n"));
        }
    }
    buf.push_str(
        "\n  const L10nKey(this.key);\n\
         \x20 final String key;\n\n\
         \x20 static final Map<String, L10nKey> byKey = {for (final v in values) v.key: v};\n\
         }\n",
    );
    buf
}

fn render_compact_catalog_json(cat: &ParsedCatalog) -> String {
    let mut entries = BTreeMap::new();
    for (key, val) in &cat.entries {
        if let Some(msg) = val
            .as_object()
            .and_then(|o| o.get("message"))
            .and_then(Value::as_str)
        {
            entries.insert(key.clone(), msg.to_owned());
        } else if let Some(s) = val.as_str() {
            entries.insert(key.clone(), s.to_owned());
        }
    }
    match serde_json::to_string(&CompactCatalog {
        locale: &cat.locale,
        direction: &cat.direction,
        entries,
    }) {
        Ok(s) => format!("{s}\n"),
        Err(_) => String::new(),
    }
}

fn to_camel_case(dot_key: &str) -> String {
    let parts: Vec<&str> = match RE_KEY_SPLIT.as_ref() {
        Some(re) => re.split(dot_key).collect(),
        None => vec![dot_key],
    };
    let Some((first, rest)) = parts.split_first() else {
        return dot_key.to_owned();
    };
    let mut out = first.to_lowercase();
    for part in rest {
        let mut chars = part.chars();
        if let Some(c) = chars.next() {
            for up in c.to_uppercase() {
                out.push(up);
            }
            out.push_str(&chars.as_str().to_lowercase());
        }
    }
    out
}
