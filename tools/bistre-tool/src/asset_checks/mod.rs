//! Flutter `.vec` icon-asset and `pubspec.yaml` asset hygiene checks for `bistre-tool`.

mod icon_refs;
mod icons;

use std::path::Path;

use crate::Finding;
use crate::io_util::{path_is_dir, path_is_file, read_string_opt};
use crate::scan_util::clean_yaml_scalar;
use crate::workspace::WorkspaceIndex;

const PUBSPEC_REL: &str = "apps/bistre_app/pubspec.yaml";

/// Verifies `apps/bistre_app/pubspec.yaml` asset declarations exist on disk and every `.vec`
/// icon under `apps/bistre_app/assets/icons/` is backed by a live code reference.
pub fn check_flutter_assets(repo_root: &Path, findings: &mut Vec<Finding>) {
    check_pubspec_assets(repo_root, None, findings);
    icons::check_icon_vec_hygiene(repo_root, None, findings);
}

/// Cached variant reusing Dart and Rust sources from [`WorkspaceIndex`].
pub(crate) fn check_flutter_assets_with_index(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    check_pubspec_assets(&idx.repo_root, Some(idx), findings);
    icons::check_icon_vec_hygiene(&idx.repo_root, Some(idx), findings);
}

fn check_pubspec_assets(
    repo_root: &Path,
    idx: Option<&WorkspaceIndex>,
    findings: &mut Vec<Finding>,
) {
    let owned;
    let text = if let Some(cached) = idx.and_then(|w| w.get(PUBSPEC_REL)) {
        cached
    } else {
        let Some(t) = read_string_opt(&repo_root.join(PUBSPEC_REL)) else {
            return;
        };
        owned = t;
        &owned
    };
    let app_root = repo_root.join("apps/bistre_app");
    for (line_no, entry) in parse_pubspec_asset_entries(text) {
        let full = app_root.join(&entry);
        let exists = if entry.ends_with('/') {
            path_is_dir(&full)
        } else {
            path_is_file(&full)
        };
        if !exists {
            findings.push(Finding::error(
                PUBSPEC_REL,
                line_no,
                "flutter-asset-missing",
                format!(
                    "Declared Flutter asset `{entry}` does not exist under `apps/bistre_app/`."
                ),
                "Remove the stale entry from `apps/bistre_app/pubspec.yaml` or add the missing asset.",
            ));
        }
    }
}

pub(crate) fn parse_pubspec_asset_entries(text: &str) -> Vec<(usize, String)> {
    let mut entries = Vec::new();
    let mut in_flutter = false;
    let mut assets_indent: Option<usize> = None;

    for (idx, raw_line) in text.lines().enumerate() {
        let trimmed = raw_line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let indent = raw_line.len() - raw_line.trim_start().len();
        if indent == 0 {
            in_flutter = trimmed == "flutter:";
            assets_indent = None;
            continue;
        }
        if !in_flutter {
            continue;
        }
        if let Some(ai) = assets_indent {
            if indent < ai || (indent == ai && !trimmed.starts_with('-')) {
                assets_indent = None;
            } else if let Some(rest) = trimmed.strip_prefix('-') {
                let cleaned = clean_yaml_scalar(rest);
                if !cleaned.is_empty() {
                    entries.push((idx + 1, cleaned));
                }
                continue;
            }
        }
        if trimmed == "assets:" {
            assets_indent = Some(indent);
        }
    }
    entries
}
