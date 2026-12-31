//! Localization catalog validator and code/asset generator (`i18n-check` / `i18n-gen`).

mod callsites;
pub(crate) mod catalog;
pub(crate) mod codegen;
mod dart_lexer;
mod unused_keys;

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use crate::Finding;
use crate::io_util::{write_bytes, write_string};
use crate::workspace::WorkspaceIndex;

pub use callsites::check_callsite_placeholders;
pub use catalog::{extract_icu_placeholders, has_balanced_icu_braces};
pub use codegen::key_to_dart_ident;
pub use unused_keys::{DYNAMIC_KEY_PREFIXES, check_unused_keys_with_prefixes};

pub(super) const CATALOG_DIR: &str = "l10n/catalog";
pub(super) const CATALOG_SUFFIX: &str = ".bistre-l10n.json";
pub(super) const GENERATED_KEYS_DART: &str = "apps/bistre_app/lib/l10n/l10n_keys.g.dart";
pub(super) const GENERATED_CATALOGS_DART: &str = "apps/bistre_app/lib/l10n/l10n_catalogs.g.dart";
pub(super) const GENERATED_ASSETS_DIR: &str = "apps/bistre_app/assets/l10n";

/// Validates all localization catalogs, ICU syntax/placeholders, Arabic plurals,
/// Rust `DiagnosticKey` parity, and generated Dart/asset freshness.
pub fn check_i18n(repo_root: &Path) -> Result<Vec<Finding>, String> {
    let idx = WorkspaceIndex::load_or_walk(repo_root)?;
    Ok(check_i18n_with_index(&idx))
}

/// Validates all localization catalogs and generated artifacts using a prebuilt [`WorkspaceIndex`].
#[must_use]
pub(crate) fn check_i18n_with_index(idx: &WorkspaceIndex) -> Vec<Finding> {
    let mut findings = Vec::new();
    let catalogs = catalog::load_catalogs(idx, &mut findings);
    let Some(en) = catalogs.get("en") else {
        findings.push(Finding::error(
            "l10n/catalog/en.bistre-l10n.json",
            1,
            "i18n-catalog",
            "Missing canonical catalog: `l10n/catalog/en.bistre-l10n.json` is absent.",
            "Restore `l10n/catalog/en.bistre-l10n.json` (see `docs/UI_DESIGN.md`).",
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
        catalog::validate_catalog_header(&rel, locale, cat, &mut findings);
        catalog::validate_catalog_entries(
            &rel,
            locale,
            cat,
            &en_keys,
            &en_placeholders,
            &mut findings,
        );
    }

    catalog::check_diagnostic_key_parity(idx, &en_keys, &mut findings);
    let (used_idents, used_literals) = unused_keys::collect_prod_key_refs(idx);
    unused_keys::check_unused_keys_with_refs(
        &en_keys,
        DYNAMIC_KEY_PREFIXES,
        &used_idents,
        &used_literals,
        &mut findings,
    );
    check_callsite_placeholders(idx, &en_placeholders, &mut findings);
    let dynamic_keys = unused_keys::derive_dynamic_keys(&en_keys, &used_literals);
    codegen::check_generated_artifacts(idx, &catalogs, en, &dynamic_keys, &mut findings);

    findings
}

/// Regenerates `l10n_keys.g.dart`, English-only `l10n_catalogs.g.dart`, and compressed `.bin.gz` locale assets.
pub fn gen_i18n(repo_root: &Path) -> Result<Vec<String>, String> {
    let idx = WorkspaceIndex::load_or_walk(repo_root)?;
    let mut findings = Vec::new();
    let catalogs = catalog::load_catalogs(&idx, &mut findings);
    if let Some(first) = findings.first() {
        return Err(format!("{}: {}", first.file, first.message));
    }
    let Some(en) = catalogs.get("en") else {
        return Err("missing canonical l10n/catalog/en.bistre-l10n.json".into());
    };

    let en_keys: BTreeSet<&str> = en.entries.keys().map(String::as_str).collect();
    let dynamic_keys = unused_keys::collect_dynamic_keys(&idx, &en_keys);
    let mut written = Vec::new();

    let dart_src = codegen::render_l10n_keys_dart(en, &dynamic_keys);
    write_string(&repo_root.join(GENERATED_KEYS_DART), &dart_src)?;
    written.push(GENERATED_KEYS_DART.to_owned());

    let catalogs_src = codegen::render_l10n_catalogs_dart(&catalogs, en)?;
    write_string(&repo_root.join(GENERATED_CATALOGS_DART), &catalogs_src)?;
    written.push(GENERATED_CATALOGS_DART.to_owned());

    for (locale, cat) in &catalogs {
        if locale == "en" {
            continue;
        }
        let rel = codegen::locale_asset_rel_path(locale);
        let bytes = codegen::encode_locale_bin_gz(cat, en)?;
        write_bytes(&repo_root.join(&rel), &bytes)?;
        written.push(rel);
    }

    Ok(written)
}
