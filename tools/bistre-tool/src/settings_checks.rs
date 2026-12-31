//! Guards verifying `AppSettings` in `crates/bistre-protocol/src/settings.rs`:
//! 1. `dead-settings-field`: every `pub` field has at least one reference in production Rust or Dart.
//! 2. `settings-ui-parity`: every `pub` field carries an explicit `#[setting(ui_key = "...")]` or
//!    `#[setting(internal = "<reason>")]` classification, and every `ui_key` resolves to a live
//!    settings UI anchor in `crates/bistre-protocol/src/settings_ui/` or
//!    `apps/bistre_app/lib/features/settings/shared/settings_search_entries.dart`.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use proc_macro2::{Delimiter, TokenStream, TokenTree};
use quote::ToTokens;

use crate::Finding;
use crate::checks;
use crate::scan_util::{skip_c_comment, skip_dart_string, to_lower_camel};
use crate::workspace::WorkspaceIndex;

const SETTINGS_RS_REL: &str = "crates/bistre-protocol/src/settings.rs";
const SETTINGS_DIR_PREFIX: &str = "crates/bistre-protocol/src/settings/";
const SETTINGS_UI_DIR_PREFIX: &str = "crates/bistre-protocol/src/settings_ui/";
const SETTINGS_SEARCH_DART_REL: &str =
    "apps/bistre_app/lib/features/settings/shared/settings_search_entries.dart";
const ENGINE_SETTINGS_DART_REL: &str = "apps/bistre_app/lib/bridge/engine_settings_record.dart";

/// Audited settings UI anchors not directly owned by an `AppSettings` field
/// (`UiPrefsRecord`-backed toggles, derived controls, action buttons, and UI-only search entries).
pub(crate) const NON_APP_SETTINGS_UI_ANCHORS: &[&str] = &[
    // Rust `settings_ui/` anchors backed by `UiPrefsRecord`, derived state, or `ControlSpec::Action`.
    "agent.computer_use",
    "appearance.chat_density",
    "appearance.prefs.collapse_code",
    "appearance.prefs.message_nav",
    "appearance.prefs.render_math",
    "appearance.prefs.render_user_md",
    "appearance.show_user_avatar",
    "trust.unlimited",
    "updates.reset_settings",
    // Dart `settings_search_entries.dart` section-only, action-only, and provider/storage UI anchors.
    "agent.android_battery",
    "agent.app_skills",
    "agent.automations",
    "agent.mcp",
    "agent.mcp.registry",
    "agent.memory",
    "agent.permissions",
    "agent.phone_use",
    "agent.skills",
    "agent.web_search",
    "agent.workspace_dir",
    "appearance.custom_surfaces",
    "appearance.prefs.syntax_theme",
    "providers.base_url",
    "providers.enabled",
    "providers.history_limit",
    "providers.model",
    "providers.name",
    "providers.speech",
    "providers.stt",
    "providers.target_lang",
    "providers.title_prompt",
    "trust.prices",
    "updates.current_version",
    "updates.data_dir",
    "updates.db_size",
    "updates.diagnostic_log",
    "updates.diagnostic_log_clear",
    "updates.erase_all",
    "updates.export_chats",
    "updates.export_settings",
    "updates.file_manager",
];

/// Checks `pub struct AppSettings` metadata cached in `WorkspaceIndex` and reports any
/// `pub` field with zero references across production Rust (`crates/` excluding `settings.rs`,
/// `settings/`, and tests) and zero camelCase references across production Dart
/// (`apps/bistre_app/lib/` excluding `engine_settings_record.dart`).
pub fn check_dead_app_settings_fields(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    if idx.app_settings_fields.is_empty() {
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
    report_dead_fields(
        &idx.app_settings_fields,
        &rust_idents,
        &dart_idents,
        findings,
    );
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
    fields: &[AppSettingFieldMeta],
    rust_idents: &BTreeSet<String>,
    dart_idents: &BTreeSet<String>,
    findings: &mut Vec<Finding>,
) {
    for field in fields {
        let dart_field = snake_to_camel(&field.name);
        if !rust_idents.contains(&field.name) && !dart_idents.contains(&dart_field) {
            findings.push(Finding::error(
                SETTINGS_RS_REL,
                field.line,
                "dead-settings-field",
                format!(
                    "Unused AppSettings field: `{}` (Dart `{dart_field}`) has zero production references in Rust or Dart.",
                    field.name
                ),
                "Delete the dead field from `AppSettings` and `EngineSettings`, or wire a production reader/writer (see `AGENTS.md` invariant 3).",
            ));
        }
    }
}

/// Verifies every `pub` field on `AppSettings` in `crates/bistre-protocol/src/settings.rs`
/// carries an explicit `#[setting(ui_key = "...")]` or `#[setting(internal = "<reason>")]`
/// classification, every `ui_key` matches a live settings UI anchor, and every settings UI
/// anchor is owned by an `AppSettings` field or listed in `NON_APP_SETTINGS_UI_ANCHORS`.
pub fn check_settings_ui_parity(idx: &WorkspaceIndex, findings: &mut Vec<Finding>) {
    check_settings_ui_parity_with_allowlist(idx, NON_APP_SETTINGS_UI_ANCHORS, findings);
}

pub(crate) fn check_settings_ui_parity_with_allowlist(
    idx: &WorkspaceIndex,
    allowed_non_field_anchors: &[&str],
    findings: &mut Vec<Finding>,
) {
    if idx.app_settings_fields.is_empty() {
        return;
    }
    let live_anchors = collect_live_settings_anchors(idx);
    check_settings_ui_parity_meta(
        &idx.app_settings_fields,
        &live_anchors,
        allowed_non_field_anchors,
        findings,
    );
}

/// Extracts `AppSettings` field definitions and `#[setting(...)]` classifications when `rel`
/// is `crates/bistre-protocol/src/settings.rs`.
pub(crate) fn extract_app_settings_meta(
    rel: &str,
    ast: &syn::File,
) -> Option<Vec<AppSettingFieldMeta>> {
    if rel != SETTINGS_RS_REL {
        return None;
    }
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
            let Some(ident) = &field.ident else {
                continue;
            };
            let raw = ident.to_string();
            let name = raw.strip_prefix("r#").unwrap_or(&raw).to_owned();
            let line = ident.span().start().line;
            let classification = validate_setting_classification(&field.attrs, &name);
            fields.push(AppSettingFieldMeta {
                name,
                line,
                classification,
            });
        }
    }
    Some(fields)
}

/// Extracts settings UI anchor strings mapped to their source file from non-test Rust files under `settings_ui/`.
pub(crate) fn extract_settings_ui_anchors(
    rel: &str,
    ast: &syn::File,
) -> Option<BTreeMap<String, String>> {
    if !rel.starts_with(SETTINGS_UI_DIR_PREFIX)
        || !Path::new(rel)
            .extension()
            .is_some_and(|e| e.eq_ignore_ascii_case("rs"))
        || is_rust_test_filename(rel)
    {
        return None;
    }
    let mut anchors = BTreeSet::new();
    collect_rust_item_anchors(&ast.items, &mut anchors);
    Some(
        anchors
            .into_iter()
            .map(|anchor| (anchor, rel.to_owned()))
            .collect(),
    )
}

fn collect_live_settings_anchors(idx: &WorkspaceIndex) -> BTreeMap<String, String> {
    let mut anchors = idx.settings_ui_anchors.clone();

    if let Some(dart_src) = idx.get(SETTINGS_SEARCH_DART_REL) {
        let mut dart_anchors = BTreeSet::new();
        extract_dart_anchor_strings(dart_src, &mut dart_anchors);
        for anchor in dart_anchors {
            anchors
                .entry(anchor)
                .or_insert_with(|| SETTINGS_SEARCH_DART_REL.to_owned());
        }
    }

    anchors
}

fn collect_rust_item_anchors(items: &[syn::Item], out: &mut BTreeSet<String>) {
    for item in items {
        if item_has_cfg_test(item) {
            continue;
        }
        if let syn::Item::Mod(item_mod) = item
            && let Some((_, inner)) = &item_mod.content
        {
            collect_rust_item_anchors(inner, out);
            continue;
        }
        collect_stream_anchors(item.to_token_stream(), out);
    }
}

fn collect_stream_anchors(stream: TokenStream, out: &mut BTreeSet<String>) {
    let tokens: Vec<TokenTree> = stream.into_iter().collect();
    for (idx, tt) in tokens.iter().enumerate() {
        if let TokenTree::Ident(id) = tt {
            if id == "anchor"
                && matches!(tokens.get(idx + 1), Some(TokenTree::Punct(p)) if p.as_char() == ':')
                && let Some(TokenTree::Literal(lit)) = tokens.get(idx + 2)
                && let Ok(str_lit) = syn::parse_str::<syn::LitStr>(&lit.to_string())
            {
                out.insert(str_lit.value());
            } else if id == "toggle"
                && let Some(TokenTree::Group(group)) = tokens.get(idx + 1)
                && group.delimiter() == Delimiter::Parenthesis
                && let Some(anchor) = extract_second_str_arg(group.stream())
            {
                out.insert(anchor);
            }
        }
        if let TokenTree::Group(group) = tt {
            collect_stream_anchors(group.stream(), out);
        }
    }
}

fn extract_second_str_arg(stream: TokenStream) -> Option<String> {
    let mut arg_idx = 0usize;
    let mut second_tokens = Vec::new();
    for tt in stream {
        if matches!(&tt, TokenTree::Punct(p) if p.as_char() == ',') {
            arg_idx += 1;
            if arg_idx > 1 {
                break;
            }
            continue;
        }
        if arg_idx == 1 {
            second_tokens.push(tt);
        }
    }
    if let [TokenTree::Literal(lit)] = second_tokens.as_slice()
        && let Ok(str_lit) = syn::parse_str::<syn::LitStr>(&lit.to_string())
    {
        return Some(str_lit.value());
    }
    None
}

fn extract_dart_anchor_strings(src: &str, out: &mut BTreeSet<String>) {
    let bytes = src.as_bytes();
    let mut i = 0;
    while let Some(&b) = bytes.get(i) {
        let next_comment = skip_c_comment(bytes, i);
        if next_comment > i {
            i = next_comment;
            continue;
        }
        if b == b'\'' || b == b'"' {
            let quote = b;
            let start = i + 1;
            i = start;
            while let Some(&ch) = bytes.get(i) {
                if ch == b'\\' && i + 1 < bytes.len() {
                    i += 2;
                    continue;
                }
                if ch == quote {
                    if let Some(lit) = src.get(start..i)
                        && is_anchor_key(lit)
                    {
                        out.insert(lit.to_owned());
                    }
                    i += 1;
                    break;
                }
                i += 1;
            }
            continue;
        }
        i += 1;
    }
}

fn is_anchor_key(s: &str) -> bool {
    s.contains('.')
        && !s.starts_with('.')
        && !s.ends_with('.')
        && !Path::new(s)
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("dart"))
        && s.bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'.' | b'_'))
}

#[derive(Debug, Clone)]
pub(crate) enum SettingClass {
    UiKey(String),
    Internal,
}

#[derive(Debug, Clone)]
pub(crate) struct AppSettingFieldMeta {
    pub(crate) name: String,
    pub(crate) line: usize,
    pub(crate) classification: Result<SettingClass, String>,
}

fn check_settings_ui_parity_meta(
    fields: &[AppSettingFieldMeta],
    live_anchors: &BTreeMap<String, String>,
    allowed_non_field_anchors: &[&str],
    findings: &mut Vec<Finding>,
) {
    let mut referenced_ui_keys = BTreeSet::new();
    for field in fields {
        match &field.classification {
            Err(msg) => {
                findings.push(Finding::error(
                    SETTINGS_RS_REL,
                    field.line,
                    "settings-ui-parity",
                    msg.clone(),
                    "Annotate every `AppSettings` field with `#[setting(ui_key = \"<anchor>\")]` (matching a live settings UI anchor) or `#[setting(internal = \"<reason>\")]` (see `AGENTS.md` invariant 4 and `docs/UI_DESIGN.md`).",
                ));
            }
            Ok(SettingClass::UiKey(ui_key)) => {
                referenced_ui_keys.insert(ui_key.as_str());
                if !live_anchors.contains_key(ui_key) {
                    findings.push(Finding::error(
                        SETTINGS_RS_REL,
                        field.line,
                        "settings-ui-parity",
                        format!(
                            "Unresolved setting UI anchor: `AppSettings.{}` references `ui_key = \"{ui_key}\"` which does not exist in `settings_ui/` or `settings_search_entries.dart`.",
                            field.name
                        ),
                        "Mount the setting with a matching `anchor` in `crates/bistre-protocol/src/settings_ui/` (or `settings_search_entries.dart`) or fix the `ui_key` typo (see `AGENTS.md` invariant 4 and `docs/UI_DESIGN.md`).",
                    ));
                }
            }
            Ok(SettingClass::Internal) => {}
        }
    }

    for (anchor, source_file) in live_anchors {
        if !referenced_ui_keys.contains(anchor.as_str())
            && !allowed_non_field_anchors.contains(&anchor.as_str())
        {
            findings.push(Finding::error(
                source_file,
                1,
                "settings-ui-parity",
                format!(
                    "Orphaned setting UI anchor: `{anchor}` in `{source_file}` is not referenced by any `AppSettings` `ui_key`."
                ),
                "Wire `#[setting(ui_key = \"...\")]` on an `AppSettings` field, remove the dead anchor, or register a section-only/action-only anchor in `NON_APP_SETTINGS_UI_ANCHORS` in `tools/bistre-tool/src/settings_checks.rs` (see `AGENTS.md` invariant 4 and `docs/UI_DESIGN.md`).",
            ));
        }
    }
}

fn validate_setting_classification(
    attrs: &[syn::Attribute],
    field_name: &str,
) -> Result<SettingClass, String> {
    let mut ui_key: Option<String> = None;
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
                let trimmed = value.value().trim().to_owned();
                if trimmed.is_empty() {
                    return Err(meta.error("ui_key must be a non-empty string"));
                }
                ui_key = Some(trimmed);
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
                "Invalid setting classification: `AppSettings.{field_name}` has malformed `#[setting(...)]` attribute ({err})."
            ));
        }
        if !parsed_any {
            return Err(format!(
                "Invalid setting classification: `AppSettings.{field_name}` has an empty `#[setting()]` attribute."
            ));
        }
    }

    match (ui_keys, internals, ui_key) {
        (1, 0, Some(key)) => Ok(SettingClass::UiKey(key)),
        (0, 1, None) => Ok(SettingClass::Internal),
        (0, 0, _) => Err(format!(
            "Missing setting classification: `AppSettings.{field_name}` lacks `#[setting(ui_key = \"...\")]` or `#[setting(internal = \"<reason>\")]`."
        )),
        _ => Err(format!(
            "Conflicting setting classification: `AppSettings.{field_name}` must declare exactly one `ui_key` or `internal` entry."
        )),
    }
}

/// Converts a `snake_case` Rust field name to a `lowerCamelCase` Dart identifier.
#[must_use]
pub fn snake_to_camel(snake: &str) -> String {
    to_lower_camel(snake, &['_'])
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
