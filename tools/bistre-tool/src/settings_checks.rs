//! Guard verifying every `pub` field on `AppSettings` in `crates/bistre-protocol/src/settings.rs`
//! has at least one reference in production Rust (`crates/` excluding `settings.rs` and
//! `settings/`) or camelCase reference in production Dart (`apps/bistre_app/lib/`).

use std::collections::BTreeSet;

use proc_macro2::{TokenStream, TokenTree};
use quote::ToTokens;

use crate::Finding;
use crate::checks;
use crate::scan_util::{skip_c_comment, skip_dart_string, to_lower_camel};
use crate::workspace::WorkspaceIndex;

const SETTINGS_RS_REL: &str = "crates/bistre-protocol/src/settings.rs";
const SETTINGS_DIR_PREFIX: &str = "crates/bistre-protocol/src/settings/";
const ENGINE_SETTINGS_DART_REL: &str = "apps/bistre_app/lib/bridge/engine_settings_record.dart";

/// Parses `pub struct AppSettings` in `crates/bistre-protocol/src/settings.rs` and reports any
/// `pub` field with zero references across production Rust (`crates/` excluding `settings.rs`,
/// `settings/`, and tests) and zero camelCase references across production Dart
/// (`apps/bistre_app/lib/` excluding `engine_settings_record.dart`).
pub fn check_dead_app_settings_fields(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    let Some(settings_src) = idx.get(SETTINGS_RS_REL) else {
        return;
    };
    let Ok(settings_ast) = syn::parse_file(settings_src) else {
        return;
    };
    let fields = extract_app_settings_fields(&settings_ast);
    if fields.is_empty() {
        return;
    }

    let mut rust_idents = BTreeSet::new();
    for (rel, idents) in &idx.crate_rust_idents {
        if !idx.is_crate_test_file(rel) {
            rust_idents.extend(idents.iter().cloned());
        }
    }

    let mut dart_idents = BTreeSet::new();
    for (rel, src) in idx.dart_lib_files() {
        if rel != ENGINE_SETTINGS_DART_REL {
            extract_dart_code_idents(src, &mut dart_idents);
        }
    }
    report_dead_fields(&fields, &rust_idents, &dart_idents, findings);
}

/// Extracts non-test Rust identifiers for `settings_checks` from a crate AST if eligible.
pub(crate) fn extract_crate_idents(rel: &str, ast: &syn::File) -> Option<BTreeSet<String>> {
    if !rel.starts_with("crates/")
        || rel == SETTINGS_RS_REL
        || rel.starts_with(SETTINGS_DIR_PREFIX)
        || is_rust_test_filename(rel)
    {
        return None;
    }
    let mut idents = BTreeSet::new();
    collect_item_idents(&ast.items, &mut idents);
    Some(idents)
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
pub fn check_settings_ui_parity(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    if let Some(settings_src) = idx.get(SETTINGS_RS_REL)
        && let Ok(settings_ast) = syn::parse_file(settings_src)
    {
        check_settings_ui_parity_ast(&settings_ast, findings);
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
    to_lower_camel(snake, &['_'])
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

fn extract_dart_code_idents(src: &str, out: &mut BTreeSet<String>) {
    let bytes = src.as_bytes();
    let mut i = 0;
    while let Some(&b) = bytes.get(i) {
        let next_comment = skip_c_comment(bytes, i);
        if next_comment > i {
            i = next_comment;
            continue;
        }
        let next_str = skip_dart_string(bytes, i, false);
        if next_str > i {
            i = next_str;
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
