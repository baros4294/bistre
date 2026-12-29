//! Repository config sync checks (workspace versions, Rust toolchain, Dart analyzer excludes).

use std::path::Path;

use crate::Finding;
use crate::asset_checks::clean_yaml_scalar;
use crate::io_util::{path_is_dir, path_is_file, read_string_opt};
use crate::version_surfaces::verify_all_version_surfaces;

/// Verifies `Cargo.toml` `[workspace.package] version` matches all versioned surfaces
/// (`pubspec.yaml`, `bistre.iss`, Linux `AppStream` `metainfo.xml`, and `README.md`).
pub fn check_version_sync(repo_root: &Path, findings: &mut Vec<Finding>) {
    verify_all_version_surfaces(repo_root, findings);
}

/// Verifies `crates/bistre-ffi/rust-toolchain.toml` matches root `rust-toolchain.toml`.
pub fn check_rust_toolchain_sync(repo_root: &Path, findings: &mut Vec<Finding>) {
    const ROOT_REL: &str = "rust-toolchain.toml";
    const FFI_REL: &str = "crates/bistre-ffi/rust-toolchain.toml";

    let Some(root_toml) = read_string_opt(&repo_root.join(ROOT_REL)) else {
        findings.push(Finding::error(
            ROOT_REL,
            1,
            "rust-toolchain-sync",
            "Missing root rust-toolchain.toml.",
            "Restore root `rust-toolchain.toml`.",
        ));
        return;
    };
    let Some(ffi_toml) = read_string_opt(&repo_root.join(FFI_REL)) else {
        findings.push(Finding::error(
            FFI_REL,
            1,
            "rust-toolchain-sync",
            "Missing `crates/bistre-ffi/rust-toolchain.toml`.",
            "Copy root `rust-toolchain.toml` to `crates/bistre-ffi/rust-toolchain.toml` (see `CONTRIBUTING.md`).",
        ));
        return;
    };
    if root_toml.replace("\r\n", "\n") != ffi_toml.replace("\r\n", "\n") {
        findings.push(Finding::error(
            FFI_REL,
            1,
            "rust-toolchain-sync",
            "`crates/bistre-ffi/rust-toolchain.toml` drifted from root `rust-toolchain.toml`.",
            "Copy root `rust-toolchain.toml` to `crates/bistre-ffi/rust-toolchain.toml` so `native_toolchain_rust` uses the same pinned toolchain and components (see `CONTRIBUTING.md`).",
        ));
    }
}

const ANALYSIS_OPTIONS_FILES: &[&str] = &[
    "analysis_options.yaml",
    "apps/bistre_app/analysis_options.yaml",
];

fn is_glob_pattern(entry: &str) -> bool {
    entry.contains('*') || entry.contains('?') || entry.contains('[')
}

/// Verifies that every concrete (non-glob) `analyzer.exclude` entry in
/// `analysis_options.yaml` (and `apps/bistre_app/analysis_options.yaml` if present)
/// exists on disk relative to that file's directory.
pub fn check_analysis_options_excludes(repo_root: &Path, findings: &mut Vec<Finding>) {
    for &rel in ANALYSIS_OPTIONS_FILES {
        let full_yaml = repo_root.join(rel);
        let Some(text) = read_string_opt(&full_yaml) else {
            continue;
        };
        let base_dir = full_yaml.parent().unwrap_or(repo_root);
        for (line_no, entry) in parse_analyzer_exclude_entries(&text) {
            if is_glob_pattern(&entry) {
                continue;
            }
            let target = base_dir.join(&entry);
            if !path_is_file(&target) && !path_is_dir(&target) {
                findings.push(Finding::error(
                    rel,
                    line_no,
                    "analysis-options-stale-exclude",
                    format!("Concrete `analyzer.exclude` path `{entry}` does not exist on disk."),
                    format!(
                        "Remove the stale `{entry}` entry from `{rel}` or restore the missing path."
                    ),
                ));
            }
        }
    }
}

fn parse_inline_yaml_list(raw: &str, line_no: usize, entries: &mut Vec<(usize, String)>) {
    let Some(inner) = raw.strip_prefix('[') else {
        return;
    };
    let body = inner.split(']').next().unwrap_or(inner);
    for item in body.split(',') {
        let cleaned = clean_yaml_scalar(item);
        if !cleaned.is_empty() {
            entries.push((line_no, cleaned));
        }
    }
}

pub(crate) fn parse_analyzer_exclude_entries(text: &str) -> Vec<(usize, String)> {
    let mut entries = Vec::new();
    let mut in_analyzer = false;
    let mut exclude_indent: Option<usize> = None;

    for (idx, raw_line) in text.lines().enumerate() {
        let trimmed = raw_line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let indent = raw_line.len() - raw_line.trim_start().len();
        if indent == 0 {
            let key = trimmed.split('#').next().unwrap_or("").trim();
            in_analyzer = key == "analyzer:";
            exclude_indent = None;
            continue;
        }
        if !in_analyzer {
            continue;
        }
        if let Some(ei) = exclude_indent {
            if indent < ei || (indent == ei && !trimmed.starts_with('-')) {
                exclude_indent = None;
            } else if let Some(rest) = trimmed.strip_prefix('-')
                && (rest.is_empty() || rest.starts_with(char::is_whitespace))
            {
                let cleaned = clean_yaml_scalar(rest);
                if !cleaned.is_empty() {
                    entries.push((idx + 1, cleaned));
                }
                continue;
            }
        }
        if let Some(after) = trimmed.strip_prefix("exclude:") {
            let after_trimmed = after.trim();
            if after_trimmed.starts_with('[') {
                parse_inline_yaml_list(after_trimmed, idx + 1, &mut entries);
            } else if after_trimmed.is_empty() || after_trimmed.starts_with('#') {
                exclude_indent = Some(indent);
            }
        }
    }
    entries
}
