//! Dead localization key detection across production Dart, Rust, and Android sources.

use std::collections::BTreeSet;
use std::path::Path;

use crate::Finding;
use crate::io_util::{collect_files, read_string_opt};
use crate::workspace::WorkspaceIndex;

use super::codegen::key_to_dart_ident;
use super::dart_lexer::scan_ident_end;
use super::{CATALOG_DIR, CATALOG_SUFFIX, collect_dart_lib_files};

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

/// Validates that every key in `en_keys` is referenced in production Dart, Rust, or
/// Android code (`L10nKey.<camel>` or string literal) or covered by `dynamic_prefixes`.
pub fn check_unused_keys_with_prefixes(
    repo_root: &Path,
    en_keys: &BTreeSet<&str>,
    dynamic_prefixes: &[(&str, &str)],
    findings: &mut Vec<Finding>,
) {
    let (used_idents, used_literals) = collect_prod_key_refs(repo_root);
    check_unused_keys_with_refs(
        en_keys,
        dynamic_prefixes,
        &used_idents,
        &used_literals,
        findings,
    );
}

pub(super) fn check_unused_keys_with_refs(
    en_keys: &BTreeSet<&str>,
    dynamic_prefixes: &[(&str, &str)],
    used_idents: &BTreeSet<String>,
    used_literals: &BTreeSet<String>,
    findings: &mut Vec<Finding>,
) {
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
            "Remove the dead key from all l10n catalogs and run `just i18n-gen`, or document its dynamic prefix in `tools/bistre-tool/src/i18n/unused_keys.rs`.",
        ));
    }
}

/// Derives dynamic wire keys from pre-collected production literal references.
pub(super) fn derive_dynamic_keys(
    en_keys: &BTreeSet<&str>,
    used_literals: &BTreeSet<String>,
) -> BTreeSet<String> {
    let mut out = BTreeSet::new();
    for &key in en_keys {
        if key.starts_with("diag.") || used_literals.contains(key) {
            out.insert(key.to_owned());
        }
    }
    out
}

/// Collects dynamic wire keys from disk for `i18n-gen`.
pub(super) fn collect_dynamic_keys(repo_root: &Path, en_keys: &BTreeSet<&str>) -> BTreeSet<String> {
    let (_, used_literals) = collect_prod_key_refs(repo_root);
    derive_dynamic_keys(en_keys, &used_literals)
}

pub(super) fn collect_prod_key_refs_from_index(
    idx: &WorkspaceIndex,
) -> (BTreeSet<String>, BTreeSet<String>) {
    let mut idents = BTreeSet::new();
    let mut literals = BTreeSet::new();

    for (_, src) in idx.dart_lib_files() {
        extract_l10n_idents(src, &mut idents);
        extract_key_literals(src, true, &mut literals);
    }

    for (rel, src) in &idx.files {
        if crate::scan_util::is_prod_rust_crate_file(rel) {
            let prod = crate::checks::strip_inline_cfg_test(src);
            extract_key_literals(prod, false, &mut literals);
        } else if rel.starts_with("apps/bistre_app/android/")
            && Path::new(rel)
                .extension()
                .and_then(|e| e.to_str())
                .is_some_and(|e| matches!(e, "kt" | "java" | "xml"))
        {
            extract_key_literals(src, false, &mut literals);
        }
    }

    (idents, literals)
}

pub(super) fn collect_prod_key_refs(repo_root: &Path) -> (BTreeSet<String>, BTreeSet<String>) {
    let mut idents = BTreeSet::new();
    let mut literals = BTreeSet::new();

    for path in collect_dart_lib_files(repo_root) {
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
            let prod = crate::checks::strip_inline_cfg_test(&src);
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

fn is_rust_test_file(path: &Path) -> bool {
    if path.components().any(|c| c.as_os_str() == "tests") {
        return true;
    }
    path.file_name()
        .and_then(|n| n.to_str())
        .is_some_and(|n| n == "tests.rs" || n.ends_with("_tests.rs"))
}

fn extract_l10n_idents(src: &str, out: &mut BTreeSet<String>) {
    let marker = "L10nKey.";
    let bytes = src.as_bytes();
    let mut from = 0;
    while let Some(rel) = src.get(from..).and_then(|s| s.find(marker)) {
        let start = from + rel + marker.len();
        let end = scan_ident_end(bytes, start);
        if end > start
            && let Some(ident) = src.get(start..end)
        {
            out.insert(ident.to_owned());
        }
        from = end;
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
