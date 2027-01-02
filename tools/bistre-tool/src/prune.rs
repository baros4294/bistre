//! SSD-safe generational workspace pruner (`bistre-tool prune`).
//!
//! Reclaims stale Cargo incremental sessions, superseded Cargo build-dir hashes,
//! inactive release-ci / cross-target folders, leftover demo frame dumps, and stale
//! temporary scratch folders while preserving the newest active fingerprint per crate
//! so warm local rebuilds avoid rewriting gigabytes to SSD.

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use serde::{Deserialize, Serialize};

use crate::io_util::path_is_dir;

const KEEP_INCREMENTAL_GENERATIONS: usize = 1;
const KEEP_BUILD_HASH_GENERATIONS: usize = 2;
const TEMP_STALE_AGE: Duration = Duration::from_secs(3600);

/// Summary report emitted by `bistre-tool prune`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct PruneReport {
    pub dry_run: bool,
    pub removed_dirs: usize,
    pub reclaimed_bytes: u64,
    pub target_remaining_bytes: u64,
    pub errors: Vec<String>,
}

/// Options controlling `bistre-tool prune`.
#[derive(Debug, Clone, Copy, Default)]
pub struct PruneOptions {
    pub dry_run: bool,
    pub include_temp: bool,
}

/// Runs generational workspace pruning rooted at `repo_root` (plus optional stale temp sweep).
pub fn run_prune(repo_root: &Path, opts: PruneOptions) -> PruneReport {
    let mut report = PruneReport {
        dry_run: opts.dry_run,
        ..PruneReport::default()
    };

    let target_dir = repo_root.join("target");
    if path_is_dir(&target_dir) {
        prune_grouped_prefix_dirs(
            &target_dir.join("debug/incremental"),
            KEEP_INCREMENTAL_GENERATIONS,
            opts.dry_run,
            &mut report,
        );
        prune_cargo_build_dir(
            &target_dir.join("debug/build"),
            KEEP_BUILD_HASH_GENERATIONS,
            opts.dry_run,
            &mut report,
        );
        for stale_sub in [
            "release-ci",
            "x86_64-pc-windows-msvc",
            "x86_64-unknown-linux-gnu",
            "tmp",
        ] {
            remove_dir_if_present(&target_dir.join(stale_sub), opts.dry_run, &mut report);
        }
    }
    let target_reclaimed_bytes = report.reclaimed_bytes;

    for stale_rel in [
        "target-ffi",
        "apps/bistre_app/build/demo_frames_desktop",
        "apps/bistre_app/build/demo_frames_mobile",
        "apps/bistre_app/build/ui_gallery",
    ] {
        remove_dir_if_present(&repo_root.join(stale_rel), opts.dry_run, &mut report);
    }

    if opts.include_temp {
        prune_stale_temp_dirs(opts.dry_run, &mut report);
    }

    if path_is_dir(&target_dir) {
        let current = dir_bytes(&target_dir);
        report.target_remaining_bytes = if opts.dry_run {
            current.saturating_sub(target_reclaimed_bytes)
        } else {
            current
        };
    }

    report
}

/// Formats a concise one-line or multi-line human summary for `bistre-tool prune`.
#[must_use]
pub fn format_prune_report(report: &PruneReport) -> String {
    let mode = if report.dry_run { "dry-run" } else { "pruned" };
    let reclaimed_mib = bytes_to_mib(report.reclaimed_bytes);
    let remaining_mib = bytes_to_mib(report.target_remaining_bytes);
    let mut out = format!(
        "bistre-tool prune ({mode}): removed {} dir(s), reclaimed {reclaimed_mib:.1} MiB (target/ {remaining_mib:.1} MiB)\n",
        report.removed_dirs
    );
    for err in &report.errors {
        out.push_str("  WARN ");
        out.push_str(err);
        out.push('\n');
    }
    out
}

#[expect(
    clippy::cast_precision_loss,
    reason = "Human-readable MiB display formatting only needs 1 decimal place."
)]
fn bytes_to_mib(bytes: u64) -> f64 {
    (bytes as f64) / (1024.0 * 1024.0)
}

fn dir_bytes(path: &Path) -> u64 {
    let mut total = 0_u64;
    let mut stack = vec![path.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(entries) = fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let entry_path = entry.path();
            let Ok(meta) = fs::symlink_metadata(&entry_path) else {
                continue;
            };
            if meta.is_dir() {
                stack.push(entry_path);
            } else if meta.is_file() {
                total = total.saturating_add(meta.len());
            }
        }
    }
    total
}

fn latest_mtime(dir: &Path) -> SystemTime {
    let mut best = fs::metadata(dir)
        .and_then(|m| m.modified())
        .unwrap_or(SystemTime::UNIX_EPOCH);
    if let Ok(entries) = fs::read_dir(dir) {
        for entry in entries.flatten() {
            if let Ok(meta) = entry.metadata()
                && let Ok(t) = meta.modified()
                && t > best
            {
                best = t;
            }
        }
    }
    best
}

fn remove_dir_if_present(path: &Path, dry_run: bool, report: &mut PruneReport) {
    if !path_is_dir(path) {
        return;
    }
    let bytes = dir_bytes(path);
    if !dry_run && let Err(err) = fs::remove_dir_all(path) {
        report.errors.push(format!(
            "skipped {}: {err}",
            path.file_name().map_or_else(
                || path.display().to_string(),
                |n| n.to_string_lossy().into_owned()
            )
        ));
        return;
    }
    report.removed_dirs += 1;
    report.reclaimed_bytes = report.reclaimed_bytes.saturating_add(bytes);
}

fn is_hex_hash_name(name: &str) -> bool {
    name.len() >= 12 && name.bytes().all(|b| b.is_ascii_hexdigit())
}

/// Prunes directories named `<prefix>-<hash>` directly under `parent`, keeping the newest `keep`.
fn prune_grouped_prefix_dirs(parent: &Path, keep: usize, dry_run: bool, report: &mut PruneReport) {
    let Ok(entries) = fs::read_dir(parent) else {
        return;
    };
    let mut groups: BTreeMap<String, Vec<(SystemTime, PathBuf)>> = BTreeMap::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if !entry.file_type().is_ok_and(|t| t.is_dir()) {
            continue;
        }
        let Ok(name) = entry.file_name().into_string() else {
            continue;
        };
        let prefix = match name.rsplit_once('-') {
            Some((p, _)) if !p.is_empty() => p.to_owned(),
            _ => continue,
        };
        groups
            .entry(prefix)
            .or_default()
            .push((latest_mtime(&path), path));
    }
    prune_sorted_groups(groups, keep, dry_run, report);
}

/// Prunes both Cargo 1.100 nested `build/<crate>/<hex_hash>` layouts and legacy `build/<crate>-<hash>` dirs.
fn prune_cargo_build_dir(build_root: &Path, keep: usize, dry_run: bool, report: &mut PruneReport) {
    let Ok(entries) = fs::read_dir(build_root) else {
        return;
    };
    let mut flat_groups: BTreeMap<String, Vec<(SystemTime, PathBuf)>> = BTreeMap::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if !entry.file_type().is_ok_and(|t| t.is_dir()) {
            continue;
        }
        let Ok(name) = entry.file_name().into_string() else {
            continue;
        };
        let nested_hashes = collect_hex_subdirs(&path);
        if !nested_hashes.is_empty() {
            let mut single = BTreeMap::new();
            single.insert(name, nested_hashes);
            prune_sorted_groups(single, keep, dry_run, report);
        } else if let Some((prefix, hash)) = name.rsplit_once('-')
            && !prefix.is_empty()
            && is_hex_hash_name(hash)
        {
            flat_groups
                .entry(prefix.to_owned())
                .or_default()
                .push((latest_mtime(&path), path));
        }
    }
    prune_sorted_groups(flat_groups, keep, dry_run, report);
}

fn collect_hex_subdirs(crate_dir: &Path) -> Vec<(SystemTime, PathBuf)> {
    let Ok(entries) = fs::read_dir(crate_dir) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for entry in entries.flatten() {
        if !entry.file_type().is_ok_and(|t| t.is_dir()) {
            continue;
        }
        let Ok(name) = entry.file_name().into_string() else {
            continue;
        };
        if is_hex_hash_name(&name) {
            let path = entry.path();
            out.push((latest_mtime(&path), path));
        }
    }
    out
}

fn prune_sorted_groups(
    groups: BTreeMap<String, Vec<(SystemTime, PathBuf)>>,
    keep: usize,
    dry_run: bool,
    report: &mut PruneReport,
) {
    for (_, mut items) in groups {
        if items.len() <= keep {
            continue;
        }
        items.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| b.1.cmp(&a.1)));
        for (_, stale_path) in items.into_iter().skip(keep) {
            remove_dir_if_present(&stale_path, dry_run, report);
        }
    }
}

fn prune_stale_temp_dirs(dry_run: bool, report: &mut PruneReport) {
    let Some(temp_root) = resolve_os_temp_dir() else {
        return;
    };
    let cutoff = SystemTime::now()
        .checked_sub(TEMP_STALE_AGE)
        .unwrap_or(SystemTime::UNIX_EPOCH);
    let Ok(entries) = fs::read_dir(&temp_root) else {
        return;
    };
    for entry in entries.flatten() {
        if !entry.file_type().is_ok_and(|t| t.is_dir()) {
            continue;
        }
        let Ok(name) = entry.file_name().into_string() else {
            continue;
        };
        let is_bistre_scratch = name.starts_with("bistre-paste-stage-")
            || name.starts_with("bistre_ffi_e2e_")
            || name.starts_with("bistre_gallery_blobs_")
            || name.starts_with("bistre_viewer_test_")
            || name.starts_with("bistre_perf_")
            || name.starts_with("bistre_audio_test_")
            || name.starts_with("bistre_avatar_test_")
            || name.starts_with("bistre_saf_test_")
            || name.starts_with("bistre-catalogs-");
        if !is_bistre_scratch {
            continue;
        }
        let path = entry.path();
        if latest_mtime(&path) <= cutoff {
            remove_dir_if_present(&path, dry_run, report);
        }
    }
}

fn resolve_os_temp_dir() -> Option<PathBuf> {
    for key in ["TMPDIR", "TEMP", "TMP"] {
        if let Some(val) = std::env::var_os(key)
            && !val.is_empty()
        {
            let p = PathBuf::from(val);
            if path_is_dir(&p) {
                return Some(p);
            }
        }
    }
    #[cfg(unix)]
    {
        let fallback = PathBuf::from("/tmp");
        if path_is_dir(&fallback) {
            return Some(fallback);
        }
    }
    None
}
