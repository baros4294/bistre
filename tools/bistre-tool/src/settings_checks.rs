//! Guard verifying every `pub` field on `AppSettings` in `crates/bistre-protocol/src/settings.rs`
//! has at least one reference in production Rust (`crates/`) or camelCase reference in production
//! Dart (`apps/bistre_app/lib/`).

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

use proc_macro2::{TokenStream, TokenTree};
use quote::ToTokens;

use crate::Finding;
use crate::checks;
use crate::io_util::{path_is_dir, read_string_opt};

const SETTINGS_RS_REL: &str = "crates/bistre-protocol/src/settings.rs";
const SETTINGS_SCHEMA_RS_REL: &str = "crates/bistre-protocol/src/settings_ui/schema.rs";
const ENGINE_SETTINGS_DART_REL: &str = "apps/bistre_app/lib/bridge/engine_settings_record.dart";

const CANONICAL_SETTINGS_STRUCTS: &[(&str, &str)] = &[
    (SETTINGS_RS_REL, "AppSettings"),
    (SETTINGS_SCHEMA_RS_REL, "UiPrefsRecord"),
];

/// Verifies every `pub` field on canonical Rust settings structs (`AppSettings`, `UiPrefsRecord`)
/// carries exactly one `#[setting(ui_key = "...")]` or `#[setting(internal = "<reason>")]`
/// classification attribute with a non-empty string value.
pub fn check_settings_ui_parity(repo_root: &Path, findings: &mut Vec<Finding>) {
    for &(rel, struct_name) in CANONICAL_SETTINGS_STRUCTS {
        let Some(src) = read_string_opt(&repo_root.join(rel)) else {
            continue;
        };
        let Ok(ast) = syn::parse_file(&src) else {
            continue;
        };
        check_struct_setting_attrs(rel, struct_name, &ast, findings);
    }
}

fn check_struct_setting_attrs(
    rel: &str,
    struct_name: &str,
    ast: &syn::File,
    findings: &mut Vec<Finding>,
) {
    for item in &ast.items {
        let syn::Item::Struct(item_struct) = item else {
            continue;
        };
        if item_struct.ident != struct_name {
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
            if let Err(reason) = validate_setting_attrs(&field.attrs) {
                findings.push(Finding::error(
                    rel,
                    line,
                    "settings-ui-parity",
                    format!("{struct_name} field `{name}` {reason}"),
                    "Annotate the field with `#[setting(ui_key = \"<widget_key>\")]` (and mount a matching tappable widget in Settings UI) or `#[setting(internal = \"<reason>\")]` (see `AGENTS.md` invariant 4).",
                ));
            }
        }
    }
}

fn validate_setting_attrs(attrs: &[syn::Attribute]) -> Result<(), &'static str> {
    let setting_attrs: Vec<&syn::Attribute> = attrs
        .iter()
        .filter(|a| a.path().is_ident("setting"))
        .collect();
    if setting_attrs.is_empty() {
        return Err(
            "is missing a `#[setting(ui_key = \"...\")]` or `#[setting(internal = \"...\")]` attribute.",
        );
    }
    if setting_attrs.len() > 1 {
        return Err("has multiple `#[setting(...)]` attributes; specify exactly one.");
    }
    let Some(attr) = setting_attrs.first() else {
        return Err("is missing a `#[setting(...)]` attribute.");
    };
    let mut entries: Vec<(String, String)> = Vec::new();
    let mut invalid = false;
    let parse_res = attr.parse_nested_meta(|meta| {
        let key = meta.path.get_ident().map_or_default(ToString::to_string);
        if !matches!(key.as_str(), "ui_key" | "internal") {
            invalid = true;
            return Err(meta.error("expected `ui_key` or `internal`"));
        }
        let value = meta.value()?;
        let lit: syn::LitStr = value.parse()?;
        entries.push((key, lit.value()));
        Ok(())
    });
    if parse_res.is_err() || invalid || entries.len() != 1 {
        return Err(
            "must specify exactly one of `#[setting(ui_key = \"...\")]` or `#[setting(internal = \"...\")]`.",
        );
    }
    if entries.first().is_none_or(|(_, v)| v.trim().is_empty()) {
        return Err(
            "has an empty `#[setting(...)]` value; provide a non-empty UI key or internal reason.",
        );
    }
    Ok(())
}

/// Parses `pub struct AppSettings` in `crates/bistre-protocol/src/settings.rs` and reports any
/// `pub` field with zero references across production Rust (`crates/` excluding `settings.rs` and
/// tests) and zero camelCase references across production Dart (`apps/bistre_app/lib/` excluding
/// `engine_settings_record.dart`).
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

    for (field, line) in fields {
        let dart_field = snake_to_camel(&field);
        if !rust_idents.contains(&field) && !dart_idents.contains(&dart_field) {
            findings.push(Finding::error(
                SETTINGS_RS_REL,
                line,
                "dead-settings-field",
                format!(
                    "AppSettings field `{field}` (Dart `{dart_field}`) has zero references in production Rust (`crates/`) or Dart (`apps/bistre_app/lib/`) code."
                ),
                "Delete the dead field from `AppSettings` and `EngineSettings` to remove unused complexity, or wire a production reader/writer (see `AGENTS.md` invariant 3).",
            ));
        }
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

fn collect_files(root: &Path) -> Vec<PathBuf> {
    let mut out = Vec::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if entry.file_type().is_ok_and(|t| t.is_dir()) {
                stack.push(path);
            } else {
                out.push(path);
            }
        }
    }
    out
}
