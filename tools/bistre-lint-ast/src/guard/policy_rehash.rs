//! Deterministic policy lock rehash (`bistre-lint-ast --policy-rehash`).
//!
//! Recomputes `.guard/policy.lock.json` hashes and ratchets, prints changed paths,
//! and writes the lockfile atomically in both TTY and headless environments.

use std::collections::{BTreeMap, BTreeSet};
use std::io::{self, Write};
use std::path::Path;

use serde::Serialize;

use crate::Finding;
use crate::guard::fs_util::{
    atomic_write_bytes, has_ext_ci, list_workspace_files, read_bytes_opt, read_string_opt,
    sha256_hex,
};
use crate::guard::gates::naming_gates::{
    has_strict_file_name_violation, scan_dart_ident_naming, scan_rust_ident_naming,
};
use crate::guard::gates::rust_perf_gates::check_rust_static_perf_slop_file;
use crate::guard::gates::test_hygiene::scan_test_hygiene_file;
use crate::guard::policy_lock::{
    MAX_FILE_SLOC, MAX_FILES_PER_DIR, MIN_SPLINTER_SLOC, POLICY_LOCK_REL_PATH, PolicyLockData,
    RATCHETED_SUBSYSTEMS, REQUIRED_BANNED_LEGACY_SYMBOLS, ROOT_MD_ALLOWLIST,
    compiled_numeric_ratchets, is_policy_covered_file, load_policy_lock,
};
use crate::guard::ratchets::{compute_file_sloc_fields, is_source_code_dir};
use crate::guard::sloc::is_test_source_path;
use crate::guard::source_scanner::strip_rust_cfg_test_blocks;
use crate::workspace_scan::EXACT_GENERATED_FILES;

/// Serialized `.guard/policy.lock.json` schema.
#[derive(Debug, Clone, Serialize)]
pub(crate) struct PolicyLockPayload {
    pub(crate) schema_version: u32,
    pub(crate) ratchets: BTreeMap<String, usize>,
    pub(crate) root_md_allowlist: Vec<String>,
    pub(crate) dir_file_count_allowlist: BTreeMap<String, usize>,
    pub(crate) subsystem_sloc_ratchets: BTreeMap<String, usize>,
    pub(crate) splinter_file_allowlist: Vec<String>,
    pub(crate) file_lines_allowlist: BTreeMap<String, usize>,
    pub(crate) pre_2b_ast_allowlist: BTreeMap<String, usize>,
    pub(crate) legacy_hygiene_allowlist: BTreeMap<String, usize>,
    pub(crate) legacy_file_name_allowlist: Vec<String>,
    pub(crate) legacy_ident_naming_allowlist: BTreeMap<String, usize>,
    pub(crate) clippy_complexity_baseline: BTreeMap<String, usize>,
    pub(crate) banned_legacy_symbols: Vec<String>,
    pub(crate) files: BTreeMap<String, String>,
}

/// CLI entrypoint for `bistre-lint-ast --policy-rehash`.
pub(crate) fn run_policy_rehash_mode(repo_root: &Path) -> Result<usize, String> {
    let files = list_workspace_files(repo_root);
    let stdout = io::stdout();
    let mut out = stdout.lock();
    run_policy_rehash_with(repo_root, &files, &mut out)
}

pub(crate) fn run_policy_rehash_with<W: Write>(
    repo_root: &Path,
    files: &[String],
    out: &mut W,
) -> Result<usize, String> {
    let (existing, _) = load_policy_lock(repo_root);
    let next = build_policy_lock_payload(repo_root, files, existing.as_ref())?;
    let changed = diff_locked_files(existing.as_ref(), &next.files);

    writeln!(
        out,
        "Policy lock update summary ({} changed file(s)):",
        changed.len()
    )
    .map_err(|e| format!("stdout write failed: {e}"))?;
    for path in &changed {
        writeln!(out, "  - {path}").map_err(|e| format!("stdout write failed: {e}"))?;
    }

    let mut encoded = serde_json::to_string_pretty(&next)
        .map_err(|e| format!("failed encoding {POLICY_LOCK_REL_PATH}: {e}"))?;
    encoded.push('\n');
    atomic_write_bytes(&repo_root.join(POLICY_LOCK_REL_PATH), encoded.as_bytes())?;
    writeln!(
        out,
        "UPDATED: {POLICY_LOCK_REL_PATH} ({} locked files).",
        next.files.len()
    )
    .map_err(|e| format!("stdout write failed: {e}"))?;
    Ok(0)
}

/// Computes a fresh `.guard/policy.lock.json` payload from the current workspace files.
pub(crate) fn build_policy_lock_payload(
    repo_root: &Path,
    files: &[String],
    existing: Option<&PolicyLockData>,
) -> Result<PolicyLockPayload, String> {
    let mut file_hashes = BTreeMap::new();
    let mut dir_counts: BTreeMap<String, usize> = BTreeMap::new();
    let mut file_lines_allowlist = BTreeMap::new();
    let mut measured_subsystems: BTreeMap<String, usize> = RATCHETED_SUBSYSTEMS
        .iter()
        .map(|&s| (s.to_owned(), 0))
        .collect();

    for rel in files {
        if is_policy_covered_file(rel) {
            let bytes = read_bytes_opt(&repo_root.join(rel))
                .ok_or_else(|| format!("could not read policy-covered file {rel}"))?;
            file_hashes.insert(rel.clone(), sha256_hex(&bytes));
        }
        let dir = match rel.rsplit_once('/') {
            Some((d, _)) => d,
            None => ".",
        };
        if !is_test_source_path(rel) && is_source_code_dir(dir) {
            *dir_counts.entry(dir.to_owned()).or_insert(0) += 1;
        }
        accumulate_file_sloc(
            repo_root,
            rel,
            &mut file_lines_allowlist,
            &mut measured_subsystems,
        );
    }

    let dir_file_count_allowlist: BTreeMap<String, usize> = dir_counts
        .into_iter()
        .filter(|(_, count)| *count > MAX_FILES_PER_DIR)
        .collect();
    let subsystem_sloc_ratchets: BTreeMap<String, usize> = measured_subsystems
        .into_iter()
        .map(|(sub, measured)| {
            let cap = existing
                .and_then(|e| e.subsystem_sloc_ratchets.get(&sub).copied())
                .unwrap_or(measured);
            (sub, cap)
        })
        .collect();
    let splinter_file_allowlist = prune_splinter_allowlist(
        repo_root,
        files,
        existing.map(|e| &e.splinter_file_allowlist),
    );
    let legacy_hygiene_allowlist = prune_legacy_hygiene_allowlist(
        repo_root,
        files,
        existing.map(|e| &e.legacy_hygiene_allowlist),
    );
    let legacy_file_name_allowlist =
        prune_legacy_file_name_allowlist(files, existing.map(|e| &e.legacy_file_name_allowlist));
    let legacy_ident_naming_allowlist = prune_legacy_ident_naming_allowlist(
        repo_root,
        files,
        existing.map(|e| &e.legacy_ident_naming_allowlist),
    );
    let ratchets: BTreeMap<String, usize> = compiled_numeric_ratchets()
        .into_iter()
        .map(|(k, v)| (k.to_owned(), v))
        .collect();
    let root_md_allowlist = collect_root_md_allowlist();
    let banned_legacy_symbols = collect_banned_legacy_symbols(existing);

    Ok(PolicyLockPayload {
        schema_version: 1,
        ratchets,
        root_md_allowlist,
        dir_file_count_allowlist,
        subsystem_sloc_ratchets,
        splinter_file_allowlist,
        file_lines_allowlist,
        pre_2b_ast_allowlist: existing.map_or_default(|e| e.pre_2b_ast_allowlist.clone()),
        legacy_hygiene_allowlist,
        legacy_file_name_allowlist,
        legacy_ident_naming_allowlist,
        clippy_complexity_baseline: existing
            .map_or_default(|e| e.clippy_complexity_baseline.clone()),
        banned_legacy_symbols,
        files: file_hashes,
    })
}

fn collect_root_md_allowlist() -> Vec<String> {
    let mut list: Vec<String> = ROOT_MD_ALLOWLIST.iter().map(|s| (*s).to_owned()).collect();
    list.sort();
    list
}

fn collect_banned_legacy_symbols(existing: Option<&PolicyLockData>) -> Vec<String> {
    let mut set: BTreeSet<String> = REQUIRED_BANNED_LEGACY_SYMBOLS
        .iter()
        .map(|s| (*s).to_owned())
        .collect();
    if let Some(ex) = existing
        && let Some(ref banned) = ex.banned_legacy_symbols
    {
        set.extend(banned.iter().cloned());
    }
    set.into_iter().collect()
}

fn accumulate_file_sloc(
    repo_root: &Path,
    rel: &str,
    file_lines_allowlist: &mut BTreeMap<String, usize>,
    measured_subsystems: &mut BTreeMap<String, usize>,
) {
    let is_rs = has_ext_ci(rel, "rs");
    let is_dart = has_ext_ci(rel, "dart");
    if (!is_rs && !is_dart) || EXACT_GENERATED_FILES.contains(&rel) {
        return;
    }
    let Some(text) = read_string_opt(&repo_root.join(rel)) else {
        return;
    };
    let (sloc, prod_sloc, _) = compute_file_sloc_fields(rel, &text);
    if !is_test_source_path(rel) {
        let effective_sloc = if is_rs {
            prod_sloc.unwrap_or(sloc)
        } else {
            sloc
        };
        if effective_sloc > MAX_FILE_SLOC {
            file_lines_allowlist.insert(rel.to_owned(), effective_sloc);
        }
    }
    for &sub in RATCHETED_SUBSYSTEMS {
        if rel.starts_with(sub)
            && rel.as_bytes().get(sub.len()) == Some(&b'/')
            && !(is_rs && is_test_source_path(rel))
        {
            let add = if is_rs { prod_sloc.unwrap_or(0) } else { sloc };
            *measured_subsystems.entry(sub.to_owned()).or_insert(0) += add;
        }
    }
}

fn prune_splinter_allowlist(
    repo_root: &Path,
    files: &[String],
    existing: Option<&BTreeSet<String>>,
) -> Vec<String> {
    let Some(existing) = existing else {
        return Vec::new();
    };
    let present: BTreeSet<&str> = files.iter().map(String::as_str).collect();
    let mut kept = Vec::new();
    for rel in existing {
        if !present.contains(rel.as_str()) {
            continue;
        }
        let Some(text) = read_string_opt(&repo_root.join(rel)) else {
            continue;
        };
        let (sloc, _, is_barrel) = compute_file_sloc_fields(rel, &text);
        if !is_barrel && sloc > 0 && sloc < MIN_SPLINTER_SLOC {
            kept.push(rel.clone());
        }
    }
    kept.sort();
    kept
}

fn prune_legacy_hygiene_allowlist(
    repo_root: &Path,
    files: &[String],
    existing: Option<&BTreeMap<String, usize>>,
) -> BTreeMap<String, usize> {
    let Some(existing) = existing else {
        return BTreeMap::new();
    };
    if existing.is_empty() {
        return BTreeMap::new();
    }
    let mut raw_hits: BTreeMap<String, Vec<Finding>> = BTreeMap::new();
    for rel in files {
        let Some(text) = read_string_opt(&repo_root.join(rel)) else {
            continue;
        };
        scan_test_hygiene_file(rel, &text, &mut raw_hits);
        if rel.starts_with("crates/")
            && has_ext_ci(rel, "rs")
            && !EXACT_GENERATED_FILES.contains(&rel.as_str())
        {
            let prod = strip_rust_cfg_test_blocks(&text);
            check_rust_static_perf_slop_file(rel, &text, &prod, &mut raw_hits);
        }
    }
    let mut out = BTreeMap::new();
    for (key, &prev) in existing {
        let actual = raw_hits.get(key).map_or(0, Vec::len);
        let next = actual.min(prev);
        if next > 0 {
            out.insert(key.clone(), next);
        }
    }
    out
}

fn is_contract_legacy_path(rel: &str) -> bool {
    rel.starts_with("docs/adr/")
        || rel.starts_with("docs/specs/")
        || rel.starts_with("apps/bistre_app/test/goldens/")
}

fn prune_legacy_file_name_allowlist(
    files: &[String],
    existing: Option<&BTreeSet<String>>,
) -> Vec<String> {
    let present: BTreeSet<&str> = files.iter().map(String::as_str).collect();
    let mut kept = Vec::new();
    match existing {
        Some(prev) if !prev.is_empty() => {
            for rel in prev {
                if present.contains(rel.as_str()) && has_strict_file_name_violation(rel) {
                    kept.push(rel.clone());
                }
            }
        }
        _ => {
            for rel in files {
                if is_contract_legacy_path(rel) && has_strict_file_name_violation(rel) {
                    kept.push(rel.clone());
                }
            }
        }
    }
    kept.sort();
    kept
}

fn prune_legacy_ident_naming_allowlist(
    repo_root: &Path,
    files: &[String],
    existing: Option<&BTreeMap<String, usize>>,
) -> BTreeMap<String, usize> {
    let mut measured: BTreeMap<String, usize> = BTreeMap::new();
    for rel in files {
        if EXACT_GENERATED_FILES.contains(&rel.as_str()) {
            continue;
        }
        let is_rs = has_ext_ci(rel, "rs")
            && (rel.starts_with("crates/") || rel.starts_with("tools/bistre-lint-ast/"));
        let is_dart = has_ext_ci(rel, "dart")
            && (rel.starts_with("apps/bistre_app/") || rel.starts_with("tools/"));
        if !is_rs && !is_dart {
            continue;
        }
        let Some(text) = read_string_opt(&repo_root.join(rel)) else {
            continue;
        };
        let count = if is_rs {
            syn::parse_file(&text).map_or(0, |ast| scan_rust_ident_naming(rel, &ast).len())
        } else {
            scan_dart_ident_naming(rel, &text).len()
        };
        if count > 0 {
            measured.insert(rel.clone(), count);
        }
    }
    match existing {
        Some(prev) if !prev.is_empty() => {
            let mut out = BTreeMap::new();
            for (rel, &cap) in prev {
                let actual = measured.get(rel).copied().unwrap_or(0);
                let next = actual.min(cap);
                if next > 0 {
                    out.insert(rel.clone(), next);
                }
            }
            out
        }
        _ => measured,
    }
}

fn diff_locked_files(
    existing: Option<&PolicyLockData>,
    new_files: &BTreeMap<String, String>,
) -> Vec<String> {
    let mut changed = Vec::new();
    for (path, hash) in new_files {
        let old = existing.and_then(|e| e.files.get(path));
        if old != Some(hash) {
            changed.push(path.clone());
        }
    }
    if let Some(old) = existing {
        for path in old.files.keys() {
            if !new_files.contains_key(path) {
                changed.push(format!("{path} (deleted)"));
            }
        }
    }
    changed.sort();
    changed
}
