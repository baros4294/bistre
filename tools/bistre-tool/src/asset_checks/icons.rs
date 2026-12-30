//! Flutter `.vec` icon directory hygiene and `bistre_icons.dart` catalog parsers.

use std::collections::BTreeSet;
use std::path::Path;

use super::icon_refs::{check_unused_ui_icons, has_dart_string_reference};
use crate::Finding;
use crate::io_util::{path_is_dir, read_string_opt};
use crate::workspace::WorkspaceIndex;

pub(super) const ICONS_DART_REL: &str = "apps/bistre_app/lib/design/primitives/bistre_icons.dart";
const ROOT_APP_ICON_ASSET: &str = "assets/icons/bistre_icon.vec";

pub(super) struct UiIconDecl {
    pub(super) variant: String,
    pub(super) stem: String,
    pub(super) line: usize,
}

pub(super) fn check_icon_vec_hygiene(
    repo_root: &Path,
    idx: Option<&WorkspaceIndex>,
    findings: &mut Vec<Finding>,
) {
    let icons_root = repo_root.join("apps/bistre_app/assets/icons");
    if !path_is_dir(&icons_root) {
        return;
    }

    let owned_icons;
    let icons_src = if let Some(cached) = idx.and_then(|w| w.get(ICONS_DART_REL)) {
        cached
    } else {
        let Some(src) = read_string_opt(&repo_root.join(ICONS_DART_REL)) else {
            findings.push(Finding::error(
                ICONS_DART_REL,
                1,
                "flutter-icon-asset",
                "Missing `bistre_icons.dart` needed to validate bundled `.vec` icon assets.",
                "Restore `apps/bistre_app/lib/design/primitives/bistre_icons.dart`.",
            ));
            return;
        };
        owned_icons = src;
        &owned_icons
    };

    let ui_icons = parse_bistre_ui_icons(icons_src);
    let ui_stems: BTreeSet<String> = ui_icons.iter().map(|i| i.stem.clone()).collect();
    let lab_stems = parse_lab_icon_catalog_stems(icons_src);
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

    let (seen_ui, seen_labs) = check_icon_root_entries(
        &icons_root,
        &repo_root.join("apps/bistre_app/lib"),
        idx,
        &ui_stems,
        &lab_stems,
        findings,
    );
    if !seen_ui && !ui_stems.is_empty() {
        report_missing_stems("ui", &ui_stems, findings);
    }
    if !seen_labs && !lab_stems.is_empty() {
        report_missing_stems("labs", &lab_stems, findings);
    }
    check_unused_ui_icons(repo_root, idx, &ui_icons, findings);
}

fn check_icon_root_entries(
    icons_root: &Path,
    lib_root: &Path,
    idx: Option<&WorkspaceIndex>,
    ui_stems: &BTreeSet<String>,
    lab_stems: &BTreeSet<String>,
    findings: &mut Vec<Finding>,
) -> (bool, bool) {
    let mut seen_ui = false;
    let mut seen_labs = false;
    for (name, is_dir, path) in sorted_dir_entries(icons_root) {
        if is_dir {
            match name.as_str() {
                "ui" => {
                    seen_ui = true;
                    check_icon_subdir(&path, "ui", ui_stems, findings);
                }
                "labs" => {
                    seen_labs = true;
                    check_icon_subdir(&path, "labs", lab_stems, findings);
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
                && has_dart_string_reference(lib_root, idx, ROOT_APP_ICON_ASSET);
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
    (seen_ui, seen_labs)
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

fn strip_line_comments(src: &str) -> String {
    let mut out = String::with_capacity(src.len());
    for line in src.lines() {
        let code = line.split("//").next().unwrap_or("");
        out.push_str(code);
        out.push('\n');
    }
    out
}

fn parse_bistre_ui_icons(src: &str) -> Vec<UiIconDecl> {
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

fn parse_lab_icon_catalog_stems(src: &str) -> BTreeSet<String> {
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
