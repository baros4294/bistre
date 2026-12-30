//! Dart and Rust reference scanning for live Flutter icon usage checks.

use std::collections::BTreeSet;
use std::path::Path;

use super::icons::{ICONS_DART_REL, UiIconDecl};
use crate::Finding;
use crate::io_util::{path_is_dir, read_string_opt};
use crate::workspace::WorkspaceIndex;

const SETTINGS_UI_RUST_REL: &str = "crates/bistre-protocol/src/settings_ui";

pub(super) fn check_unused_ui_icons(
    repo_root: &Path,
    idx: Option<&WorkspaceIndex>,
    icons: &[UiIconDecl],
    findings: &mut Vec<Finding>,
) {
    if icons.is_empty() {
        return;
    }
    let used_dart = if let Some(w) = idx {
        let mut used = BTreeSet::new();
        for (rel, text) in w.all_dart_lib_files() {
            if rel == ICONS_DART_REL {
                let outside = strip_bistre_ui_icon_enum_block(text);
                extract_bistre_ui_icon_idents(&outside, &mut used);
            } else {
                extract_bistre_ui_icon_idents(text, &mut used);
            }
        }
        used
    } else {
        collect_dart_ui_icon_refs(
            &repo_root.join("apps/bistre_app/lib"),
            &repo_root.join(ICONS_DART_REL),
        )
    };
    let used_rust = if let Some(w) = idx {
        let mut stems = BTreeSet::new();
        for (rel, src) in &w.files {
            if rel.starts_with(&format!("{SETTINGS_UI_RUST_REL}/"))
                && Path::new(rel)
                    .extension()
                    .is_some_and(|e| e.eq_ignore_ascii_case("rs"))
                && !rel.ends_with("_tests.rs")
                && !rel.ends_with("/tests.rs")
            {
                let prod = crate::checks::strip_inline_cfg_test(src);
                extract_double_quoted_literals(prod, &mut stems);
            }
        }
        stems
    } else {
        collect_rust_settings_icon_stems(&repo_root.join(SETTINGS_UI_RUST_REL))
    };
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
            let prod = crate::checks::strip_inline_cfg_test(&src);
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

pub(super) fn has_dart_string_reference(
    dir: &Path,
    idx: Option<&WorkspaceIndex>,
    needle: &str,
) -> bool {
    if let Some(w) = idx {
        return w
            .all_dart_lib_files()
            .any(|(_, text)| text.contains(needle));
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
