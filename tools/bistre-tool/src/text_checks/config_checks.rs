//! Repository config sync checks (workspace versions, Rust toolchain, Dart analyzer excludes,
//! and forbidding slow `plugins.bistre_lints` in root `analysis_options.yaml`).

use crate::Finding;
use crate::io_util::{path_is_dir, path_is_file};
use crate::scan_util::clean_yaml_scalar;
use crate::version_surfaces::verify_all_version_surfaces;
use crate::workspace::WorkspaceIndex;

const ROOT_ANALYSIS_OPTIONS_REL: &str = "analysis_options.yaml";
const ANALYSIS_OPTIONS_FILES: &[&str] = &[
    ROOT_ANALYSIS_OPTIONS_REL,
    "apps/bistre_app/analysis_options.yaml",
];

/// Verifies `Cargo.toml` `[workspace.package] version` matches all versioned surfaces
/// (`pubspec.yaml`, `bistre.iss`, Linux `AppStream` `metainfo.xml`, and `README.md`).
pub fn check_version_sync(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    verify_all_version_surfaces(idx, findings);
}

/// Verifies `crates/bistre-ffi/rust-toolchain.toml` matches root `rust-toolchain.toml`.
pub fn check_rust_toolchain_sync(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    const ROOT_REL: &str = "rust-toolchain.toml";
    const FFI_REL: &str = "crates/bistre-ffi/rust-toolchain.toml";

    let Some(root_toml) = idx.get(ROOT_REL) else {
        findings.push(Finding::error(
            ROOT_REL,
            1,
            "rust-toolchain-sync",
            "Missing Rust toolchain pin: root `rust-toolchain.toml` is absent.",
            "Restore root `rust-toolchain.toml` with the pinned Rust channel (see `docs/CI_RELEASE.md`).",
        ));
        return;
    };
    let Some(ffi_toml) = idx.get(FFI_REL) else {
        findings.push(Finding::error(
            FFI_REL,
            1,
            "rust-toolchain-sync",
            "Missing FFI toolchain pin: `crates/bistre-ffi/rust-toolchain.toml` is absent.",
            "Copy root `rust-toolchain.toml` to `crates/bistre-ffi/rust-toolchain.toml` (see `docs/CI_RELEASE.md`).",
        ));
        return;
    };
    if root_toml.replace("\r\n", "\n") != ffi_toml.replace("\r\n", "\n") {
        findings.push(Finding::error(
            FFI_REL,
            1,
            "rust-toolchain-sync",
            "Rust toolchain drift: `crates/bistre-ffi/rust-toolchain.toml` drifted from root `rust-toolchain.toml`.",
            "Copy root `rust-toolchain.toml` to `crates/bistre-ffi/rust-toolchain.toml` so `native_toolchain_rust` uses the same pinned channel (see `docs/CI_RELEASE.md`).",
        ));
    }
}

/// Forbids re-enabling the slow `analysis_server_plugin` (`plugins.bistre_lints`) in root
/// `analysis_options.yaml` (standalone AOT `bistre_lints` runs in <1s via `just lint-dart`).
pub fn check_bistre_lints_plugin_disabled(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    let Some(analysis_text) = idx.get(ROOT_ANALYSIS_OPTIONS_REL) else {
        return;
    };
    if let Some(line_no) = find_bistre_lints_plugin_line(analysis_text) {
        findings.push(Finding::error(
            ROOT_ANALYSIS_OPTIONS_REL,
            line_no,
            "bistre-lints-plugin",
            "Slow analyzer plugin enabled: root `analysis_options.yaml` enables `plugins.bistre_lints` (`analysis_server_plugin`).",
            "Remove `plugins.bistre_lints` from `analysis_options.yaml` and run the standalone AOT CLI (`tools/bistre_lints/bin/bistre_lints.dart`) via `just lint-dart` (see `docs/CI_RELEASE.md`).",
        ));
    }
}

fn find_bistre_lints_plugin_line(yaml: &str) -> Option<usize> {
    let mut in_plugins = false;
    for (idx, raw) in yaml.lines().enumerate() {
        let trimmed = raw.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let indent = raw.len() - raw.trim_start().len();
        if indent == 0 {
            in_plugins = trimmed == "plugins:" || trimmed.starts_with("plugins: #");
            continue;
        }
        if in_plugins && (trimmed == "bistre_lints:" || trimmed.starts_with("bistre_lints: #")) {
            return Some(idx + 1);
        }
    }
    None
}

fn is_glob_pattern(entry: &str) -> bool {
    entry.contains('*') || entry.contains('?') || entry.contains('[')
}

/// Verifies that every concrete (non-glob) `analyzer.exclude` entry in
/// `analysis_options.yaml` (and `apps/bistre_app/analysis_options.yaml` if present)
/// exists on disk relative to that file's directory.
pub fn check_analysis_options_excludes(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    for &rel in ANALYSIS_OPTIONS_FILES {
        let Some(text) = idx.get(rel) else {
            continue;
        };
        let full_yaml = idx.repo_root.join(rel);
        let base_dir = full_yaml.parent().unwrap_or(&idx.repo_root);
        for (line_no, entry) in parse_analyzer_exclude_entries(text) {
            if is_glob_pattern(&entry) {
                continue;
            }
            let target = base_dir.join(&entry);
            if !path_is_file(&target) && !path_is_dir(&target) {
                findings.push(Finding::error(
                    rel,
                    line_no,
                    "analysis-options-stale-exclude",
                    format!(
                        "Stale analyzer exclude: concrete path `{entry}` in `analyzer.exclude` does not exist on disk."
                    ),
                    format!(
                        "Remove stale `{entry}` from `{rel}` or restore the missing path (see `docs/CI_RELEASE.md`)."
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
