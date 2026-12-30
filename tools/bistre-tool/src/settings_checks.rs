//! Guard verifying every `pub` field on `AppSettings` in `crates/bistre-protocol/src/settings.rs`
//! has at least one reference in production Rust (`crates/` excluding `settings.rs` and
//! `settings/`) or camelCase reference in production Dart (`apps/bistre_app/lib/`).

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use proc_macro2::{TokenStream, TokenTree};
use quote::ToTokens;

use crate::Finding;
use crate::checks;
use crate::io_util::{collect_files, path_is_dir, read_string_opt};
use crate::workspace::WorkspaceIndex;

const SETTINGS_RS_REL: &str = "crates/bistre-protocol/src/settings.rs";
const SETTINGS_DIR_PREFIX: &str = "crates/bistre-protocol/src/settings/";
const ENGINE_SETTINGS_DART_REL: &str = "apps/bistre_app/lib/bridge/engine_settings_record.dart";

/// Parses `pub struct AppSettings` in `crates/bistre-protocol/src/settings.rs` and reports any
/// `pub` field with zero references across production Rust (`crates/` excluding `settings.rs`,
/// `settings/`, and tests) and zero camelCase references across production Dart
/// (`apps/bistre_app/lib/` excluding `engine_settings_record.dart`).
pub fn check_dead_app_settings_fields(repo_root: &Path, findings: &mut Vec<Finding>) {
    let Some(settings_src) = read_string_opt(&repo_root.join(SETTINGS_RS_REL)) else {
        return;
    };
    let Ok(settings_ast) = syn::parse_file(&settings_src) else {
        return;
    };
    let fields = extract_app_settings_fields(&settings_ast);
    if fields.is_empty() {
        return;
    }

    let rust_idents = collect_prod_rust_idents(repo_root);
    let dart_idents = collect_prod_dart_idents(repo_root);
    report_dead_fields(&fields, &rust_idents, &dart_idents, findings);
}

/// Cached variant reusing pre-parsed ASTs and Dart sources from [`WorkspaceIndex`].
pub(crate) fn check_dead_app_settings_fields_with_index(
    idx: &WorkspaceIndex,
    findings: &mut Vec<Finding>,
) {
    let Some(settings_ast) = idx.rust_asts.get(SETTINGS_RS_REL) else {
        return;
    };
    let fields = extract_app_settings_fields(settings_ast);
    if fields.is_empty() {
        return;
    }

    let mut rust_idents = BTreeSet::new();
    for (rel, ast) in &idx.rust_asts {
        if !rel.starts_with("crates/")
            || rel == SETTINGS_RS_REL
            || rel.starts_with(SETTINGS_DIR_PREFIX)
            || idx.is_crate_test_file(rel)
            || is_rust_test_filename(rel)
        {
            continue;
        }
        collect_item_idents(&ast.items, &mut rust_idents);
    }

    let mut dart_idents = BTreeSet::new();
    for (rel, src) in idx.dart_lib_files() {
        if rel != ENGINE_SETTINGS_DART_REL {
            extract_dart_code_idents(src, &mut dart_idents);
        }
    }
    report_dead_fields(&fields, &rust_idents, &dart_idents, findings);
}

fn report_dead_fields(
    fields: &[(String, usize)],
    rust_idents: &BTreeSet<String>,
    dart_idents: &BTreeSet<String>,
    findings: &mut Vec<Finding>,
) {
    for (field, line) in fields {
        let dart_field = snake_to_camel(field);
        if !rust_idents.contains(field) && !dart_idents.contains(&dart_field) {
            findings.push(Finding::error(
                SETTINGS_RS_REL,
                *line,
                "dead-settings-field",
                format!(
                    "AppSettings field `{field}` (Dart `{dart_field}`) has zero references in production Rust (`crates/`) or Dart (`apps/bistre_app/lib/`) code."
                ),
                "Delete the dead field from `AppSettings` and `EngineSettings` to remove unused complexity, or wire a production reader/writer (see `AGENTS.md` invariant 3).",
            ));
        }
    }
}

/// Verifies every `pub` field on `AppSettings` in `crates/bistre-protocol/src/settings.rs`
/// carries an explicit `#[setting(ui_key = "...")]` or `#[setting(internal = "<reason>")]`
/// classification so no persisted setting can silently ship without UI parity or rationale.
pub fn check_settings_ui_parity(repo_root: &Path, findings: &mut Vec<Finding>) {
    let Some(settings_src) = read_string_opt(&repo_root.join(SETTINGS_RS_REL)) else {
        return;
    };
    let Ok(settings_ast) = syn::parse_file(&settings_src) else {
        return;
    };
    check_settings_ui_parity_ast(&settings_ast, findings);
}

/// Cached variant reusing pre-parsed `settings.rs` AST from [`WorkspaceIndex`].
pub(crate) fn check_settings_ui_parity_with_index(
    idx: &WorkspaceIndex,
    findings: &mut Vec<Finding>,
) {
    if let Some(settings_ast) = idx.rust_asts.get(SETTINGS_RS_REL) {
        check_settings_ui_parity_ast(settings_ast, findings);
    }
}

fn check_settings_ui_parity_ast(settings_ast: &syn::File, findings: &mut Vec<Finding>) {
    for item in &settings_ast.items {
        let syn::Item::Struct(item_struct) = item else {
            continue;
        };
        if item_struct.ident != "AppSettings" {
            continue;
        }
        let syn::Fields::Named(named) = &item_struct.fields else {
            continue;
        };
        for field in &named.named {
            if !matches!(field.vis, syn::Visibility::Public(_)) {
                continue;
            }
            let Some(ident) = &field.ident else {
                continue;
            };
            let raw = ident.to_string();
            let name = raw.strip_prefix("r#").unwrap_or(&raw);
            let line = ident.span().start().line;
            if let Err(msg) = validate_setting_classification(&field.attrs, name) {
                findings.push(Finding::error(
                    SETTINGS_RS_REL,
                    line,
                    "settings-ui-parity",
                    msg,
                    "Annotate every `AppSettings` field with `#[setting(ui_key = \"<anchor_key>\")]` (and mount it in Flutter Settings UI) or `#[setting(internal = \"<reason>\")]` (see `AGENTS.md` invariant 4).",
                ));
            }
        }
    }
}

fn validate_setting_classification(
    attrs: &[syn::Attribute],
    field_name: &str,
) -> Result<(), String> {
    let mut ui_keys = 0usize;
    let mut internals = 0usize;

    for attr in attrs {
        if !attr.path().is_ident("setting") {
            continue;
        }
        let mut parsed_any = false;
        let parse_res = attr.parse_nested_meta(|meta| {
            parsed_any = true;
            if meta.path.is_ident("ui_key") {
                let value: syn::LitStr = meta.value()?.parse()?;
                if value.value().trim().is_empty() {
                    return Err(meta.error("ui_key must be a non-empty string"));
                }
                ui_keys += 1;
                Ok(())
            } else if meta.path.is_ident("internal") {
                let value: syn::LitStr = meta.value()?.parse()?;
                if value.value().trim().is_empty() {
                    return Err(meta.error("internal reason must be a non-empty string"));
                }
                internals += 1;
                Ok(())
            } else {
                Err(meta.error("expected `ui_key = \"...\"` or `internal = \"<reason>\"`"))
            }
        });
        if let Err(err) = parse_res {
            return Err(format!(
                "AppSettings field `{field_name}` has invalid `#[setting(...)]` attribute: {err}."
            ));
        }
        if !parsed_any {
            return Err(format!(
                "AppSettings field `{field_name}` has empty `#[setting()]` attribute."
            ));
        }
    }

    match (ui_keys, internals) {
        (1, 0) | (0, 1) => Ok(()),
        (0, 0) => Err(format!(
            "AppSettings field `{field_name}` is missing `#[setting(ui_key = \"...\")]` or `#[setting(internal = \"<reason>\")]`."
        )),
        _ => Err(format!(
            "AppSettings field `{field_name}` must declare exactly one `#[setting(ui_key = \"...\")]` or `#[setting(internal = \"<reason>\")]` classification."
        )),
    }
}

/// Converts a `snake_case` Rust field name to a `lowerCamelCase` Dart identifier.
#[must_use]
pub fn snake_to_camel(snake: &str) -> String {
    let mut out = String::with_capacity(snake.len());
    let mut first = true;
    for part in snake.split('_').filter(|p| !p.is_empty()) {
        if first {
            out.push_str(&part.to_ascii_lowercase());
            first = false;
        } else {
            let mut chars = part.chars();
            if let Some(c) = chars.next() {
                out.push(c.to_ascii_uppercase());
                out.push_str(&chars.as_str().to_ascii_lowercase());
            }
        }
    }
    out
}

fn extract_app_settings_fields(ast: &syn::File) -> Vec<(String, usize)> {
    let mut fields = Vec::new();
    for item in &ast.items {
        let syn::Item::Struct(item_struct) = item else {
            continue;
        };
        if item_struct.ident != "AppSettings" {
            continue;
        }
        let syn::Fields::Named(named) = &item_struct.fields else {
            continue;
        };
        for field in &named.named {
            if !matches!(field.vis, syn::Visibility::Public(_)) {
                continue;
            }
            if let Some(ident) = &field.ident {
                let raw = ident.to_string();
                let name = raw.strip_prefix("r#").unwrap_or(&raw).to_owned();
                fields.push((name, ident.span().start().line));
            }
        }
    }
    fields
}

fn collect_prod_rust_idents(repo_root: &Path) -> BTreeSet<String> {
    let crates_dir = repo_root.join("crates");
    if !path_is_dir(&crates_dir) {
        return BTreeSet::new();
    }

    let mut parsed: BTreeMap<String, syn::File> = BTreeMap::new();
    for path in collect_files(&crates_dir) {
        if path
            .extension()
            .is_none_or(|ext| !ext.eq_ignore_ascii_case("rs"))
        {
            continue;
        }
        let Ok(rel_path) = path.strip_prefix(repo_root) else {
            continue;
        };
        let rel = crate::normalize_posix_rel(&rel_path.to_string_lossy());
        if let Some(src) = read_string_opt(&path)
            && let Ok(ast) = syn::parse_file(&src)
        {
            parsed.insert(rel, ast);
        }
    }

    let test_modules = crate::compute_test_modules(&parsed);
    let mut idents = BTreeSet::new();
    for (rel, ast) in &parsed {
        if rel == SETTINGS_RS_REL
            || rel.starts_with(SETTINGS_DIR_PREFIX)
            || crate::is_integration_test_path(rel)
            || test_modules.contains(rel)
            || is_rust_test_filename(rel)
        {
            continue;
        }
        collect_item_idents(&ast.items, &mut idents);
    }
    idents
}

fn is_rust_test_filename(rel: &str) -> bool {
    let name = rel.rsplit_once('/').map_or(rel, |(_, n)| n);
    name == "tests.rs" || name.ends_with("_tests.rs")
}

fn collect_item_idents(items: &[syn::Item], out: &mut BTreeSet<String>) {
    for item in items {
        if item_has_cfg_test(item) {
            continue;
        }
        if let syn::Item::Mod(item_mod) = item
            && let Some((_, inner)) = &item_mod.content
        {
            collect_item_idents(inner, out);
            continue;
        }
        collect_token_idents(item.to_token_stream(), out);
    }
}

fn item_has_cfg_test(item: &syn::Item) -> bool {
    match item {
        syn::Item::Const(x) => checks::has_cfg_test(&x.attrs),
        syn::Item::Enum(x) => checks::has_cfg_test(&x.attrs),
        syn::Item::ExternCrate(x) => checks::has_cfg_test(&x.attrs),
        syn::Item::Fn(x) => checks::has_cfg_test(&x.attrs),
        syn::Item::ForeignMod(x) => checks::has_cfg_test(&x.attrs),
        syn::Item::Impl(x) => checks::has_cfg_test(&x.attrs),
        syn::Item::Macro(x) => checks::has_cfg_test(&x.attrs),
        syn::Item::Mod(x) => checks::has_cfg_test(&x.attrs),
        syn::Item::Static(x) => checks::has_cfg_test(&x.attrs),
        syn::Item::Struct(x) => checks::has_cfg_test(&x.attrs),
        syn::Item::Trait(x) => checks::has_cfg_test(&x.attrs),
        syn::Item::TraitAlias(x) => checks::has_cfg_test(&x.attrs),
        syn::Item::Type(x) => checks::has_cfg_test(&x.attrs),
        syn::Item::Union(x) => checks::has_cfg_test(&x.attrs),
        syn::Item::Use(x) => checks::has_cfg_test(&x.attrs),
        _ => false,
    }
}

fn collect_token_idents(stream: TokenStream, out: &mut BTreeSet<String>) {
    for tt in stream {
        match tt {
            TokenTree::Ident(id) => {
                let raw = id.to_string();
                let name = raw.strip_prefix("r#").unwrap_or(&raw);
                out.insert(name.to_owned());
            }
            TokenTree::Group(group) => collect_token_idents(group.stream(), out),
            TokenTree::Punct(_) | TokenTree::Literal(_) => {}
        }
    }
}

fn collect_prod_dart_idents(repo_root: &Path) -> BTreeSet<String> {
    let dart_dir = repo_root.join("apps/bistre_app/lib");
    if !path_is_dir(&dart_dir) {
        return BTreeSet::new();
    }

    let mut idents = BTreeSet::new();
    for path in collect_files(&dart_dir) {
        if path
            .extension()
            .is_none_or(|ext| !ext.eq_ignore_ascii_case("dart"))
        {
            continue;
        }
        let Ok(rel_path) = path.strip_prefix(repo_root) else {
            continue;
        };
        let rel = crate::normalize_posix_rel(&rel_path.to_string_lossy());
        if rel == ENGINE_SETTINGS_DART_REL || rel.ends_with(".g.dart") {
            continue;
        }
        if let Some(src) = read_string_opt(&path) {
            extract_dart_code_idents(&src, &mut idents);
        }
    }
    idents
}

fn extract_dart_code_idents(src: &str, out: &mut BTreeSet<String>) {
    let bytes = src.as_bytes();
    let mut i = 0;
    while let Some(&b) = bytes.get(i) {
        if b == b'/' && bytes.get(i + 1) == Some(&b'/') {
            i = skip_until_newline(bytes, i + 2);
            continue;
        }
        if b == b'/' && bytes.get(i + 1) == Some(&b'*') {
            i = skip_block_comment(bytes, i + 2);
            continue;
        }
        if b == b'\'' || b == b'"' {
            i = skip_quoted_string(bytes, i, b);
            continue;
        }
        if b.is_ascii_alphabetic() || b == b'_' {
            let start = i;
            i += 1;
            while bytes
                .get(i)
                .is_some_and(|c| c.is_ascii_alphanumeric() || *c == b'_')
            {
                i += 1;
            }
            if let Some(ident) = src.get(start..i) {
                out.insert(ident.to_owned());
            }
            continue;
        }
        i += 1;
    }
}

fn skip_until_newline(bytes: &[u8], mut i: usize) -> usize {
    while let Some(&b) = bytes.get(i) {
        i += 1;
        if b == b'\n' {
            break;
        }
    }
    i
}

fn skip_block_comment(bytes: &[u8], mut i: usize) -> usize {
    while let Some(&b) = bytes.get(i) {
        if b == b'*' && bytes.get(i + 1) == Some(&b'/') {
            return i + 2;
        }
        i += 1;
    }
    i
}

fn skip_quoted_string(bytes: &[u8], start: usize, quote: u8) -> usize {
    let is_triple = bytes.get(start + 1) == Some(&quote) && bytes.get(start + 2) == Some(&quote);
    let mut i = start + if is_triple { 3 } else { 1 };
    while let Some(&b) = bytes.get(i) {
        if b == b'\\' {
            i += 2;
            continue;
        }
        if is_triple {
            if b == quote && bytes.get(i + 1) == Some(&quote) && bytes.get(i + 2) == Some(&quote) {
                return i + 3;
            }
        } else if b == quote {
            return i + 1;
        }
        i += 1;
    }
    i
}
