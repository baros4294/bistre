//! Structural budget and diagnostic-hint tests for `tools/bistre-tool/src/i18n/`.

use std::collections::BTreeSet;
use std::fs;
use std::path::Path;

use super::check_unused_keys_with_prefixes;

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
