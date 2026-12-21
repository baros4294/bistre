//! In-process `syn` AST linting and `pre_2b_ast_allowlist` baseline enforcement.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use crate::guard::fs_util::{has_ext_ci, read_bytes_opt};
use crate::guard::policy_lock::{POLICY_LOCK_REL_PATH, PolicyLockData};
use crate::guard::scanner::AggregatedScan;
use crate::workspace_scan::EXACT_GENERATED_FILES;
use crate::{Finding, is_integration_test_path, lint_parsed_file};

pub(crate) fn resolve_cfg_test_targets(
    mod_decls: &BTreeMap<String, Vec<(String, bool)>>,
) -> BTreeSet<String> {
    let mut cfg_targets = BTreeSet::new();
    for decls in mod_decls.values() {
        for (target, is_cfg_test) in decls {
            if *is_cfg_test {
                cfg_targets.insert(target.clone());
            }
        }
    }
    let mut changed = true;
    while changed {
        changed = false;
        let snapshot: Vec<String> = cfg_targets.iter().cloned().collect();
        for parent in snapshot {
            if let Some(children) = mod_decls.get(&parent) {
                for (child, _) in children {
                    if cfg_targets.insert(child.clone()) {
                        changed = true;
                    }
                }
            }
        }
    }
    cfg_targets
}

pub(crate) fn run_in_process_rust_ast(
    repo_root: &Path,
    files: &[String],
    cfg_test_targets: &BTreeSet<String>,
    agg: &mut AggregatedScan,
    lock: Option<&PolicyLockData>,
    findings: &mut Vec<Finding>,
) {
    let rs_files: Vec<&str> = files
        .iter()
        .map(String::as_str)
        .filter(|rel| {
            has_ext_ci(rel, "rs")
                && (rel.starts_with("crates/") || rel.starts_with("tools/bistre-lint-ast/"))
                && !EXACT_GENERATED_FILES.contains(rel)
        })
        .collect();
    let raw_ast = collect_ast_findings(repo_root, &rs_files, cfg_test_targets, agg);
    apply_pre_2b_ast_allowlist(&rs_files, raw_ast, lock, findings);
}

fn collect_ast_findings(
    repo_root: &Path,
    rs_files: &[&str],
    cfg_test_targets: &BTreeSet<String>,
    agg: &mut AggregatedScan,
) -> Vec<Finding> {
    let mut raw = Vec::new();
    for &rel in rs_files {
        let is_test = is_integration_test_path(rel) || cfg_test_targets.contains(rel);
        if let Some((Some(cached_is_test), cached_hits)) = agg.cached_ast.get(rel)
            && *cached_is_test == is_test
        {
            raw.extend(cached_hits.iter().cloned());
            continue;
        }
        let file_hits = if let Some((prod_hits, test_hits)) = agg.fresh_ast_hits.get(rel) {
            if is_test {
                test_hits.clone()
            } else {
                prod_hits.clone()
            }
        } else if let Some(bytes) = read_bytes_opt(&repo_root.join(rel))
            && let Ok(src) = std::str::from_utf8(&bytes)
            && let Ok(ast) = syn::parse_file(src)
        {
            lint_parsed_file(rel, src, &ast, is_test)
        } else {
            Vec::new()
        };
        if let Some(entry) = agg.next_cache.entries.get_mut(rel) {
            entry.ast_is_test = Some(is_test);
            entry.ast_findings.clone_from(&file_hits);
        }
        raw.extend(file_hits);
    }
    raw
}

pub(crate) fn apply_pre_2b_ast_allowlist(
    rs_files: &[&str],
    raw_ast: Vec<Finding>,
    lock: Option<&PolicyLockData>,
    findings: &mut Vec<Finding>,
) {
    let allowlist = lock.map(|l| &l.pre_2b_ast_allowlist);
    let mut by_key: BTreeMap<String, Vec<Finding>> = BTreeMap::new();
    for v in raw_ast {
        by_key
            .entry(format!("{}::{}", v.file, v.rule))
            .or_default()
            .push(v);
    }
    for (key, list) in &by_key {
        let cap = allowlist.and_then(|m| m.get(key).copied()).unwrap_or(0);
        if list.len() > cap {
            findings.extend(list.iter().skip(cap).cloned());
        }
    }
    let Some(allow) = allowlist else { return };
    let scanned_set: BTreeSet<&str> = rs_files.iter().copied().collect();
    for (key, &baseline) in allow {
        let Some((rel, _)) = key.split_once("::") else {
            continue;
        };
        if !scanned_set.contains(rel) {
            continue;
        }
        let actual = by_key.get(key).map_or(0, Vec::len);
        if actual < baseline {
            findings.push(Finding::error(
                POLICY_LOCK_REL_PATH,
                1,
                "policy-lock",
                format!(
                    "Stale pre_2b_ast_allowlist entry `{key}` (baseline {baseline}, now {actual}). Tighten the baseline."
                ),
                "Update `pre_2b_ast_allowlist` via interactive `just policy-rehash` to lock in the improvement.",
            ));
        }
    }
}
