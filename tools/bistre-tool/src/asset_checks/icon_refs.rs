//! Dart and Rust reference scanning for live Flutter icon usage checks.

use std::collections::BTreeSet;
use std::path::Path;

use super::icons::{ICONS_DART_REL, UiIconDecl};
use crate::Finding;
use crate::workspace::WorkspaceIndex;

const SETTINGS_UI_RUST_PREFIX: &str = "crates/bistre-protocol/src/settings_ui/";

pub(super) fn check_unused_ui_icons(
    idx: &WorkspaceIndex,
    icons: &[UiIconDecl],
    findings: &mut Vec<Finding>,
) {
    if icons.is_empty() {
        return;
    }
    let mut used_dart = BTreeSet::new();
    for (rel, text) in idx.all_dart_lib_files() {
        if rel == ICONS_DART_REL {
            let outside = strip_bistre_ui_icon_enum_block(text);
            extract_bistre_ui_icon_idents(&outside, &mut used_dart);
        } else {
            extract_bistre_ui_icon_idents(text, &mut used_dart);
        }
    }

    let mut used_rust = BTreeSet::new();
    for (rel, src) in &idx.files {
        if rel.starts_with(SETTINGS_UI_RUST_PREFIX)
            && Path::new(rel)
                .extension()
                .is_some_and(|e| e.eq_ignore_ascii_case("rs"))
            && !rel.ends_with("_tests.rs")
            && !rel.ends_with("/tests.rs")
        {
            let prod = crate::checks::strip_inline_cfg_test(src);
            extract_double_quoted_literals(prod, &mut used_rust);
        }
    }

    for icon in icons {
        if used_dart.contains(&icon.variant) || used_rust.contains(&icon.stem) {
            continue;
        }
        findings.push(Finding::error(
            ICONS_DART_REL,
            icon.line,
            "flutter-icon-unused",
            format!(
                "Unused UI icon: `BistreUiIcon.{}` (`assets/icons/ui/{}.vec`) has zero references in production Dart or Rust `settings_ui`.",
                icon.variant, icon.stem
            ),
            "Delete the unused enum variant and its `.vec` asset, or wire it into `apps/bistre_app/lib/` (see `AGENTS.md` invariant 3 and `docs/UI_DESIGN.md`).",
        ));
    }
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

pub(super) fn has_dart_string_reference(idx: &WorkspaceIndex, needle: &str) -> bool {
    idx.all_dart_lib_files()
        .any(|(_, text)| text.contains(needle))
}
