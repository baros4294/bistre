//! Flutter `.vec` icon-asset and `pubspec.yaml` asset hygiene checks for `bistre-tool`.

use std::collections::BTreeSet;
use std::path::Path;

use crate::Finding;
use crate::io_util::{path_is_dir, path_is_file, read_string_opt};

const PUBSPEC_REL: &str = "apps/bistre_app/pubspec.yaml";
const ICONS_DART_REL: &str = "apps/bistre_app/lib/design/primitives/bistre_icons.dart";
const SETTINGS_UI_RUST_REL: &str = "crates/bistre-protocol/src/settings_ui";
const ROOT_APP_ICON_ASSET: &str = "assets/icons/bistre_icon.vec";

pub(crate) struct UiIconDecl {
    pub(crate) variant: String,
    pub(crate) stem: String,
    pub(crate) line: usize,
}

/// Verifies `apps/bistre_app/pubspec.yaml` asset declarations exist on disk and every `.vec`
/// icon under `apps/bistre_app/assets/icons/` is backed by a live code reference.
pub fn check_flutter_assets(repo_root: &Path, findings: &mut Vec<Finding>) {
    check_pubspec_assets(repo_root, findings);
    check_icon_vec_hygiene(repo_root, findings);
}

fn check_pubspec_assets(repo_root: &Path, findings: &mut Vec<Finding>) {
    let Some(text) = read_string_opt(&repo_root.join(PUBSPEC_REL)) else {
        return;
    };
    let app_root = repo_root.join("apps/bistre_app");
    for (line_no, entry) in parse_pubspec_asset_entries(&text) {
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
                format!("Declared Flutter asset `{entry}` does not exist under `apps/bistre_app/`."),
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

pub(crate) fn clean_yaml_scalar(raw: &str) -> String {
    let trimmed = raw.trim();
    if let Some(inner) = trimmed.strip_prefix('\'')
        && let Some((val, _)) = inner.split_once('\'')
    {
        return val.trim().to_owned();
    }
    if let Some(inner) = trimmed.strip_prefix('"')
        && let Some((val, _)) = inner.split_once('"')
    {
        return val.trim().to_owned();
    }
    let without_comment = trimmed.split('#').next().unwrap_or("");
    without_comment.trim().to_owned()
}

fn check_icon_vec_hygiene(repo_root: &Path, findings: &mut Vec<Finding>) {
    let icons_root = repo_root.join("apps/bistre_app/assets/icons");
    if !path_is_dir(&icons_root) {
        return;
    }

    let Some(icons_src) = read_string_opt(&repo_root.join(ICONS_DART_REL)) else {
        findings.push(Finding::error(
            ICONS_DART_REL,
            1,
            "flutter-icon-asset",
            "Missing `bistre_icons.dart` needed to validate bundled `.vec` icon assets.",
            "Restore `apps/bistre_app/lib/design/primitives/bistre_icons.dart`.",
        ));
        return;
    };

    let ui_icons = parse_bistre_ui_icons(&icons_src);
    let ui_stems: BTreeSet<String> = ui_icons.iter().map(|i| i.stem.clone()).collect();
    let lab_stems = parse_lab_icon_catalog_stems(&icons_src);
    if ui_stems.is_empty() {
        findings.push(Finding::error(
            ICONS_DART_REL,
            1,
            "flutter-icon-asset",
            "Failed to parse any `BistreUiIcon` stems from `bistre_icons.dart`.",
            "Check `enum BistreUiIcon` syntax or update `bistre-tool` asset parser.",
        ));
    }
    if lab_stems.is_empty() {
        findings.push(Finding::error(
            ICONS_DART_REL,
            1,
            "flutter-icon-asset",
            "Failed to parse any `LabIconCatalog` slugs from `bistre_icons.dart`.",
            "Check `LabIconCatalog.all` syntax or update `bistre-tool` asset parser.",
        ));
    }

    let lib_root = repo_root.join("apps/bistre_app/lib");
    let mut seen_ui = false;
    let mut seen_labs = false;

    for (name, is_dir, path) in sorted_dir_entries(&icons_root) {
        if is_dir {
            match name.as_str() {
                "ui" => {
                    seen_ui = true;
                    check_icon_subdir(&path, "ui", &ui_stems, findings);
                }
                "labs" => {
                    seen_labs = true;
                    check_icon_subdir(&path, "labs", &lab_stems, findings);
                }
                _ => {
                    let rel = format!("apps/bistre_app/assets/icons/{name}");
                    findings.push(Finding::error(
                        &rel,
                        1,
                        "flutter-icon-asset",
                        format!("Unknown icon asset subdirectory `{rel}/`."),
                        "Delete the unused icon directory or wire it into `bistre_icons.dart` and `bistre-tool`.",
                    ));
                }
            }
            continue;
        }
        if Path::new(&name)
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("vec"))
        {
            let is_known_root = name == "bistre_icon.vec"
                && has_dart_string_reference(&lib_root, ROOT_APP_ICON_ASSET);
            if !is_known_root {
                let rel = format!("apps/bistre_app/assets/icons/{name}");
                findings.push(Finding::error(
                    &rel,
                    1,
                    "flutter-icon-asset",
                    format!("Orphaned `.vec` icon asset `{rel}` has no live code reference."),
                    "Delete the unused `.vec` file to remove complexity, or reference it from `apps/bistre_app/lib/` (see `AGENTS.md` invariant 3).",
                ));
            }
        }
    }

    if !seen_ui && !ui_stems.is_empty() {
        report_missing_stems("ui", &ui_stems, findings);
    }
    if !seen_labs && !lab_stems.is_empty() {
        report_missing_stems("labs", &lab_stems, findings);
    }
    check_unused_ui_icons(repo_root, &ui_icons, findings);
}

fn check_unused_ui_icons(repo_root: &Path, icons: &[UiIconDecl], findings: &mut Vec<Finding>) {
    if icons.is_empty() {
        return;
    }
    let used_dart = collect_dart_ui_icon_refs(
        &repo_root.join("apps/bistre_app/lib"),
        &repo_root.join(ICONS_DART_REL),
    );
    let used_rust = collect_rust_settings_icon_stems(&repo_root.join(SETTINGS_UI_RUST_REL));
    for icon in icons {
        if used_dart.contains(&icon.variant) || used_rust.contains(&icon.stem) {
            continue;
        }
        findings.push(Finding::error(
            ICONS_DART_REL,
            icon.line,
            "flutter-icon-unused",
            format!(
                "BistreUiIcon.{} (`assets/icons/ui/{}.vec`) is not referenced in production Dart or Rust settings_ui code.",
                icon.variant, icon.stem
            ),
            "Delete the unused enum variant and its `.vec` asset to remove complexity, or wire it into `apps/bistre_app/lib/` (see `AGENTS.md` invariant 3).",
        ));
    }
}

fn collect_dart_ui_icon_refs(lib_root: &Path, icons_file: &Path) -> BTreeSet<String> {
    let mut used = BTreeSet::new();
    let mut stack = vec![lib_root.to_path_buf()];
    while let Some(cur) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&cur) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if entry.file_type().is_ok_and(|t| t.is_dir()) {
                stack.push(path);
                continue;
            }
            if !path
                .extension()
                .is_some_and(|e| e.eq_ignore_ascii_case("dart"))
            {
                continue;
            }
            let Some(text) = read_string_opt(&path) else {
                continue;
            };
            if path == icons_file {
                let outside = strip_bistre_ui_icon_enum_block(&text);
                extract_bistre_ui_icon_idents(&outside, &mut used);
            } else {
                extract_bistre_ui_icon_idents(&text, &mut used);
            }
        }
    }
    used
}

fn strip_bistre_ui_icon_enum_block(src: &str) -> String {
    let Some((before, after_header)) = src.split_once("enum BistreUiIcon {") else {
        return src.to_owned();
    };
    let mut depth: usize = 1;
    let mut end_offset = after_header.len();
    for (idx, ch) in after_header.char_indices() {
        match ch {
            '{' => depth += 1,
            '}' => {
                depth = depth.saturating_sub(1);
                if depth == 0 {
                    end_offset = idx + 1;
                    break;
                }
            }
            _ => {}
        }
    }
    let after = after_header.get(end_offset..).unwrap_or("");
    format!("{before}\n{after}")
}

fn extract_bistre_ui_icon_idents(src: &str, out: &mut BTreeSet<String>) {
    const PREFIX: &str = "BistreUiIcon.";
    for raw_line in src.lines() {
        let code = raw_line.split("//").next().unwrap_or("");
        let bytes = code.as_bytes();
        let mut pos = 0;
        while let Some(rel) = code.get(pos..).and_then(|s| s.find(PREFIX)) {
            let start = pos + rel;
            let preceded_by_ident = start > 0
                && bytes
                    .get(start - 1)
                    .is_some_and(|b| b.is_ascii_alphanumeric() || *b == b'_');
            let ident_start = start + PREFIX.len();
            if !preceded_by_ident && let Some(tail) = code.get(ident_start..) {
                let ident_len = tail
                    .bytes()
                    .take_while(|b| b.is_ascii_alphanumeric() || *b == b'_')
                    .count();
                if ident_len > 0
                    && let Some(ident) = tail.get(..ident_len)
                {
                    out.insert(ident.to_owned());
                }
            }
            pos = ident_start;
        }
    }
}

fn collect_rust_settings_icon_stems(dir: &Path) -> BTreeSet<String> {
    let mut stems = BTreeSet::new();
    if !path_is_dir(dir) {
        return stems;
    }
    let mut stack = vec![dir.to_path_buf()];
    while let Some(cur) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&cur) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if entry.file_type().is_ok_and(|t| t.is_dir()) {
                stack.push(path);
                continue;
            }
            let is_prod_rs = path
                .extension()
                .is_some_and(|e| e.eq_ignore_ascii_case("rs"))
                && path
                    .file_name()
                    .and_then(|n| n.to_str())
                    .is_some_and(|n| !n.ends_with("_tests.rs") && n != "tests.rs");
            if !is_prod_rs {
                continue;
            }
            let Some(src) = read_string_opt(&path) else {
                continue;
            };
            let prod = src.split("#[cfg(test)]").next().unwrap_or("");
            extract_double_quoted_literals(prod, &mut stems);
        }
    }
    stems
}

fn extract_double_quoted_literals(src: &str, out: &mut BTreeSet<String>) {
    for raw_line in src.lines() {
        let code = raw_line.split("//").next().unwrap_or("");
        let mut rest = code;
        while let Some((_, after_open)) = rest.split_once('"') {
            let Some((lit, tail)) = after_open.split_once('"') else {
                break;
            };
            if !lit.is_empty() {
                out.insert(lit.to_owned());
            }
            rest = tail;
        }
    }
}

fn check_icon_subdir(
    dir: &Path,
    subdir: &str,
    allowed_stems: &BTreeSet<String>,
    findings: &mut Vec<Finding>,
) {
    let mut present_stems = BTreeSet::new();
    for (name, is_dir, _) in sorted_dir_entries(dir) {
        let rel = format!("apps/bistre_app/assets/icons/{subdir}/{name}");
        if is_dir {
            findings.push(Finding::error(
                &rel,
                1,
                "flutter-icon-asset",
                format!("Unexpected nested icon subdirectory `{rel}/`."),
                "Keep `.vec` files flat inside `assets/icons/ui/` and `assets/icons/labs/`.",
            ));
            continue;
        }
        if let Some(stem) = name.strip_suffix(".vec") {
            present_stems.insert(stem.to_owned());
            if !allowed_stems.contains(stem) {
                findings.push(Finding::error(
                    &rel,
                    1,
                    "flutter-icon-asset",
                    format!("Orphaned `.vec` icon asset `{rel}` is not referenced in `bistre_icons.dart`."),
                    "Delete the unused `.vec` file to remove complexity, or register its stem in `bistre_icons.dart` (see `AGENTS.md` invariant 3).",
                ));
            }
        }
    }
    for stem in allowed_stems {
        if !present_stems.contains(stem) {
            let rel = format!("apps/bistre_app/assets/icons/{subdir}/{stem}.vec");
            findings.push(Finding::error(
                ICONS_DART_REL,
                1,
                "flutter-icon-asset",
                format!("Icon stem `{stem}` in `bistre_icons.dart` is missing asset `{rel}`."),
                "Compile and add the missing `.vec` asset or remove the dead icon entry.",
            ));
        }
    }
}

fn report_missing_stems(subdir: &str, stems: &BTreeSet<String>, findings: &mut Vec<Finding>) {
    for stem in stems {
        let rel = format!("apps/bistre_app/assets/icons/{subdir}/{stem}.vec");
        findings.push(Finding::error(
            ICONS_DART_REL,
            1,
            "flutter-icon-asset",
            format!("Icon stem `{stem}` in `bistre_icons.dart` is missing asset `{rel}`."),
            "Compile and add the missing `.vec` asset or remove the dead icon entry.",
        ));
    }
}

fn sorted_dir_entries(dir: &Path) -> Vec<(String, bool, std::path::PathBuf)> {
    let Ok(read_dir) = std::fs::read_dir(dir) else {
        return Vec::new();
    };
    let mut items = Vec::new();
    for entry in read_dir.flatten() {
        let path = entry.path();
        let Ok(name) = entry.file_name().into_string() else {
            continue;
        };
        let is_dir = entry.file_type().is_ok_and(|t| t.is_dir());
        items.push((name, is_dir, path));
    }
    items.sort_by(|a, b| a.0.cmp(&b.0));
    items
}

fn has_dart_string_reference(dir: &Path, needle: &str) -> bool {
    let Ok(read_dir) = std::fs::read_dir(dir) else {
        return false;
    };
    let mut stack = vec![dir.to_path_buf()];
    drop(read_dir);
    while let Some(cur) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&cur) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if entry.file_type().is_ok_and(|t| t.is_dir()) {
                stack.push(path);
                continue;
            }
            if path
                .extension()
                .is_some_and(|e| e.eq_ignore_ascii_case("dart"))
                && let Some(text) = read_string_opt(&path)
                && text.contains(needle)
            {
                return true;
            }
        }
    }
    false
}

fn strip_line_comments(src: &str) -> String {
    let mut out = String::with_capacity(src.len());
    for line in src.lines() {
        let code = line.split("//").next().unwrap_or("");
        out.push_str(code);
        out.push('\n');
    }
    out
}

pub(crate) fn parse_bistre_ui_icons(src: &str) -> Vec<UiIconDecl> {
    let mut icons = Vec::new();
    let Some((before_enum, after_enum)) = src.split_once("enum BistreUiIcon {") else {
        return icons;
    };
    let Some((body, _)) = after_enum.split_once(';') else {
        return icons;
    };
    let start_line = before_enum.lines().count().max(1);
    for (offset, raw_line) in body.lines().enumerate() {
        let code = raw_line.split("//").next().unwrap_or("");
        let mut rest = code;
        while let Some((before_open, after_open)) = rest.split_once("('") {
            let Some((stem, tail)) = after_open.split_once("')") else {
                break;
            };
            let variant = before_open
                .rsplit(|c: char| !c.is_ascii_alphanumeric() && c != '_')
                .next()
                .unwrap_or("")
                .trim();
            if !variant.is_empty() && !stem.is_empty() {
                icons.push(UiIconDecl {
                    variant: variant.to_owned(),
                    stem: stem.to_owned(),
                    line: start_line + offset,
                });
            }
            rest = tail;
        }
    }
    icons
}

pub(crate) fn parse_lab_icon_catalog_stems(src: &str) -> BTreeSet<String> {
    let mut stems = BTreeSet::new();
    let Some((_, after_class)) = src.split_once("class LabIconCatalog") else {
        return stems;
    };
    let Some((_, after_all)) = after_class.split_once("List<LabIconEntry> all =") else {
        return stems;
    };
    let Some((raw_block, _)) = after_all.split_once(".split(',')") else {
        return stems;
    };
    let cleaned = strip_line_comments(raw_block);
    let mut joined = String::new();
    let mut rest = cleaned.as_str();
    while let Some((_, after_quote)) = rest.split_once('\'') {
        let Some((chunk, tail)) = after_quote.split_once('\'') else {
            break;
        };
        joined.push_str(chunk);
        rest = tail;
    }
    for entry in joined.split(',') {
        let trimmed = entry.trim().trim_start_matches('*');
        if let Some((slug, _)) = trimmed.split_once(':') {
            let slug = slug.trim();
            if !slug.is_empty() {
                stems.insert(slug.to_owned());
            }
        }
    }
    stems
}
