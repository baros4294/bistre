//! Structural budget and diagnostic-hint tests for `tools/bistre-tool/src/i18n/`.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::Path;

use super::catalog::{CatalogEntry, CatalogFile};
use super::check_unused_keys_with_prefixes;
use super::codegen::{
    LOCALE_BIN_FLAG_RTL, LOCALE_BIN_MAGIC, LOCALE_BIN_VERSION, encode_locale_bin_gz,
    render_l10n_catalogs_dart, render_l10n_keys_dart,
};

const MAX_PROD_SLOC: usize = 450;
const MIN_PROD_SLOC: usize = 30;

fn count_prod_sloc(src: &str) -> usize {
    let mut in_block_comment = false;
    let mut count = 0;
    for line in src.lines() {
        let trimmed = line.trim();
        if in_block_comment {
            if let Some(idx) = trimmed.find("*/") {
                in_block_comment = false;
                let rest = trimmed.get(idx + 2..).unwrap_or("").trim();
                if !rest.is_empty() && !rest.starts_with("//") {
                    count += 1;
                }
            }
            continue;
        }
        if trimmed.is_empty() || trimmed.starts_with("//") {
            continue;
        }
        if trimmed.starts_with("/*") {
            if !trimmed.contains("*/") {
                in_block_comment = true;
            }
            continue;
        }
        count += 1;
    }
    count
}

#[test]
fn i18n_prod_submodules_stay_within_sloc_budget() -> Result<(), String> {
    let i18n_dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("src/i18n");
    let entries = fs::read_dir(&i18n_dir)
        .map_err(|err| format!("failed to read {}: {err}", i18n_dir.display()))?;

    let mut checked = 0usize;
    for entry in entries {
        let entry = entry.map_err(|err| format!("dir entry error: {err}"))?;
        let path = entry.path();
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if path
            .extension()
            .is_none_or(|ext| !ext.eq_ignore_ascii_case("rs"))
            || name == "tests.rs"
        {
            continue;
        }
        let src = fs::read_to_string(&path)
            .map_err(|err| format!("failed to read {}: {err}", path.display()))?;
        let sloc = count_prod_sloc(&src);
        assert!(
            sloc <= MAX_PROD_SLOC,
            "tools/bistre-tool/src/i18n/{name} has {sloc} prod SLOC (budget <= {MAX_PROD_SLOC})"
        );
        assert!(
            sloc >= MIN_PROD_SLOC,
            "tools/bistre-tool/src/i18n/{name} has {sloc} prod SLOC (no <{MIN_PROD_SLOC}-SLOC splinters)"
        );
        checked += 1;
    }

    assert!(
        checked >= 5,
        "expected at least 5 production submodules under src/i18n/, found {checked}"
    );
    Ok(())
}

#[test]
fn unused_key_diagnostic_points_to_unused_keys_submodule() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_i18n_hint_test")?;
    let en_keys: BTreeSet<&str> = ["dead.example.key"].into_iter().collect();
    let mut findings = Vec::new();
    check_unused_keys_with_prefixes(&root, &en_keys, &[], &mut findings);
    let _cleanup = fs::remove_dir_all(&root);

    assert_eq!(findings.len(), 1);
    let hint = findings.first().map_or("", |f| f.fix_hint.as_str());
    assert!(
        hint.contains("tools/bistre-tool/src/i18n/unused_keys.rs"),
        "expected updated submodule path in fix_hint, got: {hint}"
    );
    assert!(
        !hint.contains("tools/bistre-tool/src/i18n.rs"),
        "stale monolithic path still present in fix_hint: {hint}"
    );
    Ok(())
}

#[test]
fn codegen_emits_sparse_dynamic_keys_english_list_and_compressed_assets() -> Result<(), String> {
    let mut en_entries = BTreeMap::new();
    en_entries.insert(
        "beta.label".to_owned(),
        CatalogEntry {
            message: "Beta".to_owned(),
            placeholders: BTreeMap::new(),
        },
    );
    en_entries.insert(
        "alpha.title".to_owned(),
        CatalogEntry {
            message: "Alpha".to_owned(),
            placeholders: BTreeMap::new(),
        },
    );
    let en = CatalogFile {
        locale: "en".to_owned(),
        direction: "ltr".to_owned(),
        entries: en_entries,
    };

    let mut ar_entries = BTreeMap::new();
    ar_entries.insert(
        "alpha.title".to_owned(),
        CatalogEntry {
            message: "ألفا".to_owned(),
            placeholders: BTreeMap::new(),
        },
    );
    let ar = CatalogFile {
        locale: "ar".to_owned(),
        direction: "rtl".to_owned(),
        entries: ar_entries,
    };

    let dynamic_keys: BTreeSet<String> = ["alpha.title".to_owned()].into_iter().collect();
    let keys_dart = render_l10n_keys_dart(&en, &dynamic_keys);
    assert!(keys_dart.contains("extension type const L10nKey(int index)"));
    assert!(keys_dart.contains("static const L10nKey alphaTitle = L10nKey(0);"));
    assert!(keys_dart.contains("static L10nKey? tryFromKey(String? raw)"));
    assert!(keys_dart.contains("Map<String, L10nKey> get kDynamicL10nKeys"));
    assert!(!keys_dart.contains("final String key;"));
    assert!(keys_dart.contains("'alpha.title\\x000';"));
    assert!(!keys_dart.contains("'beta.label"));

    let mut catalogs = BTreeMap::new();
    catalogs.insert("ar".to_owned(), ar);
    catalogs.insert("en".to_owned(), en);
    let en_cat = catalogs.get("en").ok_or("missing en")?;
    let ar_cat = catalogs.get("ar").ok_or("missing ar")?;

    let catalogs_dart = render_l10n_catalogs_dart(&catalogs, en_cat)?;
    assert!(catalogs_dart.contains("const String kEnglishMessagesGzipLatin1 ="));
    assert!(catalogs_dart.contains("BL10 binary English message table"));
    assert!(catalogs_dart.contains("\\x1f\\x8b"));
    assert!(!catalogs_dart.contains("ألفا"));
    assert!(catalogs_dart.contains("const Set<String> kLazyLocaleAssets = <String>{\n  'ar',\n};"));

    let gz_en = encode_locale_bin_gz(en_cat, en_cat)?;
    assert_ne!(gz_en.len(), 0);
    let mut expected_literal = String::new();
    super::codegen::write_latin1_bytes_literal(&mut expected_literal, &gz_en);
    assert!(
        catalogs_dart.contains(&expected_literal),
        "kEnglishMessagesGzipLatin1 must embed the BL10 gzip payload"
    );

    let gz_a = encode_locale_bin_gz(ar_cat, en_cat)?;
    let gz_b = encode_locale_bin_gz(ar_cat, en_cat)?;
    assert_eq!(gz_a, gz_b, "compressed locale assets must be deterministic");

    let mut decoder = flate2::read::GzDecoder::new(gz_a.as_slice());
    let mut raw = Vec::new();
    std::io::Read::read_to_end(&mut decoder, &mut raw)
        .map_err(|err| format!("gzip decode failed: {err}"))?;
    assert_eq!(raw.get(..4), Some(LOCALE_BIN_MAGIC.as_slice()));
    assert_eq!(raw.get(4), Some(&LOCALE_BIN_VERSION));
    assert_eq!(raw.get(5), Some(&LOCALE_BIN_FLAG_RTL));
    assert_eq!(raw.get(6..10), Some(2_u32.to_le_bytes().as_slice()));
    Ok(())
}

#[test]
fn callsites_forbids_l10n_key_enum_name_access() -> Result<(), String> {
    let root = crate::io_util::create_scratch_dir("bistre_i18n_no_enum_name")?;
    let lib_dir = root.join("apps/bistre_app/lib");
    fs::create_dir_all(&lib_dir).map_err(|err| format!("mkdir failed: {err}"))?;
    let sample = "String a(L10nKey key) => key.name;\nString b() => L10nKey.appTitle.name;\nString ok(L10nKey key) => '#${key.index}';\n";
    crate::io_util::write_string(&lib_dir.join("sample.dart"), sample)?;
    let en_placeholders: BTreeMap<&str, BTreeSet<String>> = BTreeMap::new();
    let mut findings = Vec::new();
    super::check_callsite_placeholders(&root, &en_placeholders, &mut findings);
    let _cleanup = fs::remove_dir_all(&root);

    let name_findings: Vec<_> = findings
        .iter()
        .filter(|f| f.rule == "i18n-no-enum-name")
        .collect();
    assert_eq!(name_findings.len(), 2, "got findings: {findings:?}");
    Ok(())
}
