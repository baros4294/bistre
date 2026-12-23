//! Monotonic directory-count, per-file SLOC, subsystem SLOC, and splinter-file ratchets.

use std::collections::{BTreeMap, BTreeSet};

use crate::Finding;
use crate::guard::fs_util::has_ext_ci;
use crate::guard::policy_lock::{
    MAX_FILE_SLOC, MAX_FILES_PER_DIR, MIN_SPLINTER_SLOC, POLICY_LOCK_REL_PATH, PolicyLockData,
    RATCHETED_SUBSYSTEMS, ROOT_MD_ALLOWLIST,
};
use crate::guard::sloc::{
    count_executable_sloc, is_barrel_or_entrypoint_file, is_rust_crate_root_barrel_path,
    is_test_source_path,
};
use crate::guard::source_scanner::strip_rust_cfg_test_blocks;
use crate::workspace_scan::EXACT_GENERATED_FILES;

/// Per-file SLOC and hash summary produced by the parallel workspace scan.
#[derive(Debug, Clone)]
pub(crate) struct FileRatchetMetrics {
    pub(crate) sha256: Option<String>,
    pub(crate) sloc: Option<usize>,
    pub(crate) prod_sloc: Option<usize>,
    pub(crate) is_barrel: bool,
}

pub(crate) fn is_source_code_dir(dir: &str) -> bool {
    if dir.starts_with("crates/") && (dir.ends_with("/src") || dir.contains("/src/")) {
        return true;
    }
    if dir == "apps/bistre_app/lib" || dir.starts_with("apps/bistre_app/lib/") {
        return true;
    }
    dir.starts_with("tools/")
        && (dir.ends_with("/lib")
            || dir.contains("/lib/")
            || dir.ends_with("/src")
            || dir.contains("/src/"))
}

/// Computes per-file SLOC metrics for a single `.rs` or `.dart` file.
pub(crate) fn compute_file_sloc_fields(rel: &str, text: &str) -> (usize, Option<usize>, bool) {
    let is_rs = has_ext_ci(rel, "rs");
    let is_barrel = is_barrel_or_entrypoint_file(rel, text);
    let crate_root = is_rust_crate_root_barrel_path(rel);
    let sloc = count_executable_sloc(text, is_rs, crate_root);
    let prod_sloc = if is_rs && !is_test_source_path(rel) {
        let prod = strip_rust_cfg_test_blocks(text);
        Some(count_executable_sloc(&prod, true, crate_root))
    } else {
        None
    };
    (sloc, prod_sloc, is_barrel)
}

/// Enforces root `.md`, directory file count, per-file SLOC, subsystem SLOC, and splinter ratchets.
pub(crate) fn check_monotonic_ratchets(
    files: &[String],
    lock: Option<&PolicyLockData>,
    metrics: &BTreeMap<String, FileRatchetMetrics>,
    findings: &mut Vec<Finding>,
    infos: &mut Vec<String>,
) {
    check_monotonic_ratchets_filtered(files, lock, metrics, None, findings, infos);
}

/// Enforces monotonic ratchets, optionally restricting per-file SLOC/splinter checks to `only_files`.
pub(crate) fn check_monotonic_ratchets_filtered(
    files: &[String],
    lock: Option<&PolicyLockData>,
    metrics: &BTreeMap<String, FileRatchetMetrics>,
    only_files: Option<&BTreeSet<&str>>,
    findings: &mut Vec<Finding>,
    infos: &mut Vec<String>,
) {
    for rel in files {
        if !rel.contains('/') && has_ext_ci(rel, "md") && !ROOT_MD_ALLOWLIST.contains(&rel.as_str())
        {
            findings.push(Finding::error(
                rel,
                1,
                "ratchet-root-md",
                "root-level Markdown file is not in rootMdAllowlist (move under docs/).",
                "Move new documentation under `docs/` instead of adding root-level Markdown files.",
            ));
        }
    }
    check_dir_file_counts(files, lock, findings);
    check_file_sloc_ratchets(files, lock, metrics, only_files, findings, infos);
    if only_files.is_none() {
        check_subsystem_and_splinter_ratchets(files, lock, metrics, findings);
    } else if let Some(filter) = only_files {
        check_staged_splinters(files, lock, metrics, filter, findings);
    }
}

fn check_dir_file_counts(
    files: &[String],
    lock: Option<&PolicyLockData>,
    findings: &mut Vec<Finding>,
) {
    let mut dir_counts: BTreeMap<&str, usize> = BTreeMap::new();
    for rel in files {
        if is_test_source_path(rel) {
            continue;
        }
        let dir = match rel.rsplit_once('/') {
            Some((d, _)) => d,
            None => ".",
        };
        if is_source_code_dir(dir) {
            *dir_counts.entry(dir).or_insert(0) += 1;
        }
    }
    for (dir, count) in &dir_counts {
        if *count <= MAX_FILES_PER_DIR {
            continue;
        }
        let cap = lock.and_then(|l| l.dir_file_count_allowlist.get(*dir).copied());
        match cap {
            None => findings.push(Finding::error(
                dir,
                1,
                "ratchet-dir-files",
                format!("has {count} files (> {MAX_FILES_PER_DIR} ratchet)."),
                "Group new files into a cohesive domain subdirectory so directory file counts stay <= 25.",
            )),
            Some(c) if *count > c => findings.push(Finding::error(
                dir,
                1,
                "ratchet-dir-files",
                format!("grew to {count} files (> legacy cap {c})."),
                "Split into cohesive subdirectories without growing directory file count.",
            )),
            Some(_) => {}
        }
    }
    if let Some(lock) = lock {
        for dir in lock.dir_file_count_allowlist.keys() {
            let count = dir_counts.get(dir.as_str()).copied().unwrap_or(0);
            if count <= MAX_FILES_PER_DIR {
                findings.push(Finding::error(
                    POLICY_LOCK_REL_PATH,
                    1,
                    "ratchet-dir-files",
                    format!(
                        "stale dir_file_count_allowlist entry `{dir}` (now {count} <= {MAX_FILES_PER_DIR}; remove it)."
                    ),
                    "Prune stale allowlist entries via interactive `just policy-rehash`.",
                ));
            }
        }
    }
}

fn check_file_sloc_ratchets(
    files: &[String],
    lock: Option<&PolicyLockData>,
    metrics: &BTreeMap<String, FileRatchetMetrics>,
    only_files: Option<&BTreeSet<&str>>,
    findings: &mut Vec<Finding>,
    infos: &mut Vec<String>,
) {
    let present: BTreeSet<&str> = files.iter().map(String::as_str).collect();
    for rel in files {
        if let Some(filter) = only_files
            && !filter.contains(rel.as_str())
        {
            continue;
        }
        if (!has_ext_ci(rel, "rs") && !has_ext_ci(rel, "dart"))
            || EXACT_GENERATED_FILES.contains(&rel.as_str())
            || is_test_source_path(rel)
        {
            continue;
        }
        let is_rs = has_ext_ci(rel, "rs");
        let Some(sloc) = metrics.get(rel).and_then(|m| {
            if is_rs {
                m.prod_sloc.or(m.sloc)
            } else {
                m.sloc
            }
        }) else {
            continue;
        };
        if sloc <= MAX_FILE_SLOC {
            continue;
        }
        let cap = lock.and_then(|l| l.file_lines_allowlist.get(rel).copied());
        match cap {
            None => findings.push(Finding::error(
                rel,
                sloc,
                "ratchet-file-lines",
                format!("has {sloc} executable production SLOC (> {MAX_FILE_SLOC} ratchet)."),
                "Split by domain behavior into a cohesive sibling module (<= 450 production executable SLOC).",
            )),
            Some(c) if sloc > c => findings.push(Finding::error(
                rel,
                sloc,
                "ratchet-file-lines",
                format!("grew to {sloc} executable production SLOC (> legacy cap {c})."),
                "Extract cohesive sibling helpers without growing allowlisted files.",
            )),
            Some(_) => {}
        }
    }
    if let Some(lock) = lock
        && only_files.is_none()
    {
        for rel in lock.file_lines_allowlist.keys() {
            if !present.contains(rel.as_str()) {
                findings.push(Finding::error(
                    POLICY_LOCK_REL_PATH,
                    1,
                    "ratchet-file-lines",
                    format!("stale file_lines_allowlist entry `{rel}` (file removed; prune it)."),
                    "Prune removed file entries via interactive `just policy-rehash`.",
                ));
                continue;
            }
            if is_test_source_path(rel) {
                infos.push(format!(
                    "INFO: [ratchet-file-lines] {POLICY_LOCK_REL_PATH}:1 test file `{rel}` no longer needs file_lines_allowlist; prune during next policy update."
                ));
                continue;
            }
            let is_rs = has_ext_ci(rel, "rs");
            if let Some(sloc) = metrics.get(rel).and_then(|m| {
                if is_rs {
                    m.prod_sloc.or(m.sloc)
                } else {
                    m.sloc
                }
            }) && sloc <= MAX_FILE_SLOC
            {
                infos.push(format!(
                    "INFO: [ratchet-file-lines] {POLICY_LOCK_REL_PATH}:1 allowlisted `{rel}` shrank to {sloc} <= {MAX_FILE_SLOC} SLOC; prune during next policy update."
                ));
            }
        }
    }
}

fn check_staged_splinters(
    files: &[String],
    lock: Option<&PolicyLockData>,
    metrics: &BTreeMap<String, FileRatchetMetrics>,
    filter: &BTreeSet<&str>,
    findings: &mut Vec<Finding>,
) {
    for rel in files {
        if !filter.contains(rel.as_str()) {
            continue;
        }
        let is_rs = has_ext_ci(rel, "rs");
        let is_dart = has_ext_ci(rel, "dart");
        if (!is_rs && !is_dart) || EXACT_GENERATED_FILES.contains(&rel.as_str()) {
            continue;
        }
        let Some(m) = metrics.get(rel) else { continue };
        let is_prod_src = !is_test_source_path(rel)
            && (rel.starts_with("crates/")
                || rel.starts_with("apps/bistre_app/lib/")
                || (rel.starts_with("tools/") && (rel.contains("/lib/") || rel.contains("/src/"))));
        if is_prod_src
            && !m.is_barrel
            && let Some(sloc) = m.sloc
            && sloc > 0
            && sloc < MIN_SPLINTER_SLOC
            && !lock.is_some_and(|l| l.splinter_file_allowlist.contains(rel))
        {
            findings.push(Finding::error(
                rel,
                1,
                "splinter-file",
                format!(
                    "has only {sloc} executable SLOC (< {MIN_SPLINTER_SLOC} minimum for non-barrel source files)."
                ),
                "Merge this <30-SLOC pass-through splinter into its owning cohesive domain module.",
            ));
        }
    }
}

fn check_subsystem_and_splinter_ratchets(
    files: &[String],
    lock: Option<&PolicyLockData>,
    metrics: &BTreeMap<String, FileRatchetMetrics>,
    findings: &mut Vec<Finding>,
) {
    let mut totals: BTreeMap<&str, usize> = RATCHETED_SUBSYSTEMS.iter().map(|&s| (s, 0)).collect();
    let present: BTreeSet<&str> = files.iter().map(String::as_str).collect();
    for rel in files {
        let is_rs = has_ext_ci(rel, "rs");
        let is_dart = has_ext_ci(rel, "dart");
        if (!is_rs && !is_dart) || EXACT_GENERATED_FILES.contains(&rel.as_str()) {
            continue;
        }
        let Some(m) = metrics.get(rel) else { continue };
        for &sub in RATCHETED_SUBSYSTEMS {
            if rel.starts_with(sub)
                && rel.as_bytes().get(sub.len()) == Some(&b'/')
                && !(is_rs && is_test_source_path(rel))
            {
                let add = if is_rs { m.prod_sloc } else { m.sloc }.unwrap_or(0);
                *totals.entry(sub).or_insert(0) += add;
            }
        }
        let is_prod_src = !is_test_source_path(rel)
            && (rel.starts_with("crates/")
                || rel.starts_with("apps/bistre_app/lib/")
                || (rel.starts_with("tools/") && (rel.contains("/lib/") || rel.contains("/src/"))));
        if is_prod_src
            && !m.is_barrel
            && let Some(sloc) = m.sloc
            && sloc > 0
            && sloc < MIN_SPLINTER_SLOC
            && !lock.is_some_and(|l| l.splinter_file_allowlist.contains(rel))
        {
            findings.push(Finding::error(
                rel,
                1,
                "splinter-file",
                format!("has only {sloc} executable SLOC (< {MIN_SPLINTER_SLOC} minimum for non-barrel source files)."),
                "Merge this <30-SLOC pass-through splinter into its owning cohesive domain module.",
            ));
        }
    }
    check_subsystem_caps_and_stale_splinters(lock, &totals, &present, findings);
}

fn check_subsystem_caps_and_stale_splinters(
    lock: Option<&PolicyLockData>,
    totals: &BTreeMap<&str, usize>,
    present: &BTreeSet<&str>,
    findings: &mut Vec<Finding>,
) {
    let Some(lock) = lock else { return };
    for (sub, &cap) in &lock.subsystem_sloc_ratchets {
        if let Some(&measured) = totals.get(sub.as_str())
            && measured > cap
        {
            findings.push(Finding::error(
                sub,
                1,
                "ratchet-subsystem-sloc",
                format!("totals {measured} SLOC (> {cap} ratchet)."),
                "Remove duplicate or dead code and reuse shared helpers instead of growing subsystem SLOC.",
            ));
        }
    }
    for allowed in &lock.splinter_file_allowlist {
        if !present.contains(allowed.as_str()) {
            findings.push(Finding::error(
                POLICY_LOCK_REL_PATH,
                1,
                "splinter-file",
                format!(
                    "stale splinter_file_allowlist entry `{allowed}` (file removed; prune it)."
                ),
                "Prune stale splinter allowlist entries via interactive `just policy-rehash`.",
            ));
        }
    }
}
