//! Attribute suppression, deprecated-shim, serde content-buffering, and secret-`Debug` checks.

use quote::ToTokens;
use syn::Attribute;
use syn::spanned::Spanned;

use crate::checks::{derives_debug, is_secret_field, path_to_string};
use crate::{AUDITED_UNSAFE_FILES, Finding};

/// Forbidden lint names in both `#[allow(...)]` and `#[expect(...)]`.
const FORBIDDEN_SUPPRESSED_LINTS: &[&str] = &[
    "clippy::all",
    "clippy::pedantic",
    "clippy::complexity",
    "clippy::correctness",
    "clippy::suspicious",
    "clippy::perf",
    "clippy::nursery",
    "clippy::not_unsafe_ptr_arg_deref",
    "warnings",
    "clippy::unwrap_used",
    "clippy::expect_used",
    "clippy::panic",
    "clippy::todo",
    "clippy::unimplemented",
    "clippy::exit",
    "clippy::mem_forget",
    "dead_code",
    "unused_imports",
    "unused_variables",
    "unused_mut",
    "unused_must_use",
    "unused_assignments",
    "unreachable_code",
    "unreachable_patterns",
    "unreachable_pub",
];

/// Inspects any `#[...]` / `#![...]` attribute for banned lint suppressions.
pub(crate) fn check_attribute(rel: &str, attr: &Attribute, always_findings: &mut Vec<Finding>) {
    let line = attr.span().start().line;
    let path_str = path_to_string(attr.path());

    if path_str == "cfg_attr" {
        check_cfg_attr(rel, attr, line, always_findings);
        return;
    }

    if path_str == "allow" || path_str == "expect" {
        check_lint_meta_list(rel, attr, &path_str, line, always_findings);
    }
}

fn check_cfg_attr(rel: &str, attr: &Attribute, line: usize, findings: &mut Vec<Finding>) {
    let mut first = true;
    let mut found_suppression = false;
    let _parsed = attr.parse_nested_meta(|meta| {
        if first {
            first = false;
            if meta.input.peek(syn::token::Paren) {
                let _nested = meta.parse_nested_meta(|_| Ok(()));
            } else if meta.input.peek(syn::Token![=]) {
                let _lit = meta
                    .value()
                    .and_then(syn::parse::ParseBuffer::parse::<syn::Lit>);
            }
            return Ok(());
        }
        let name = path_to_string(&meta.path);
        if name == "allow" || name == "expect" || name == "cfg_attr" {
            found_suppression = true;
        }
        if meta.input.peek(syn::token::Paren) {
            let _nested = meta.parse_nested_meta(|_| Ok(()));
        }
        Ok(())
    });

    if !found_suppression {
        let compact = attr.meta.to_token_stream().to_string().replace(' ', "");
        if compact.contains(",allow(") || compact.contains(",expect(") {
            found_suppression = true;
        }
    }

    if found_suppression {
        findings.push(Finding::error(
            rel,
            line,
            "rust-lint-bypass",
            "Conditional lint suppression: `cfg_attr(..., allow/expect(...))` hides mandatory lint checks.",
            "Remove the conditional suppression and fix the underlying lint (see `AGENTS.md` invariant 6).",
        ));
    }
}

fn check_lint_meta_list(
    rel: &str,
    attr: &Attribute,
    kind: &str,
    line: usize,
    findings: &mut Vec<Finding>,
) {
    let mut lint_names: Vec<String> = Vec::new();
    let _parsed = attr.parse_nested_meta(|meta| {
        let name = path_to_string(&meta.path);
        if name == "reason" {
            let _lit = meta
                .value()
                .and_then(syn::parse::ParseBuffer::parse::<syn::Lit>);
            return Ok(());
        }
        lint_names.push(name);
        Ok(())
    });

    for lint in lint_names {
        if lint == "unsafe_code" {
            if kind == "allow" {
                findings.push(Finding::error(
                    rel,
                    line,
                    "rust-lint-bypass",
                    "Unaudited unsafe suppression: raw `#[allow(unsafe_code)]` bypasses audited unsafe shim requirements.",
                    "Remove unsafe code or isolate it to an audited shim with `#[expect(unsafe_code, reason = ...)]` (see `AGENTS.md` invariant 6 and `docs/ARCHITECTURE.md`).",
                ));
            } else if !AUDITED_UNSAFE_FILES.contains(&rel) {
                findings.push(Finding::error(
                    rel,
                    line,
                    "rust-lint-bypass",
                    "Unaudited unsafe module: `#[expect(unsafe_code)]` is outside `AUDITED_UNSAFE_FILES`.",
                    "Use safe Rust or isolate OS FFI shims into an audited module listed in `AUDITED_UNSAFE_FILES` (see `AGENTS.md` invariant 6 and `docs/ARCHITECTURE.md`).",
                ));
            }
            continue;
        }

        if FORBIDDEN_SUPPRESSED_LINTS.contains(&lint.as_str())
            || (kind == "allow" && lint == "clippy::disallowed_methods")
        {
            let (rule, doc) = if lint == "clippy::not_unsafe_ptr_arg_deref" {
                ("ffi-safety", "`docs/ARCHITECTURE.md`")
            } else {
                ("rust-lint-bypass", "`AGENTS.md` invariants 3 and 6")
            };
            findings.push(Finding::error(
                rel,
                line,
                rule,
                format!(
                    "Forbidden lint suppression: `#[{kind}({lint})]` suppresses a mandatory Rust safety or hygiene lint."
                ),
                format!("Remove `#[{kind}({lint})]` and fix the underlying violation (see {doc})."),
            ));
        }
    }
}

fn derives_trait(attrs: &[Attribute], target: &str) -> bool {
    for attr in attrs {
        if !attr.path().is_ident("derive") {
            continue;
        }
        let mut found = false;
        let _parsed = attr.parse_nested_meta(|meta| {
            let last = meta.path.segments.last().map(|seg| seg.ident.to_string());
            if last.as_deref() == Some(target) {
                found = true;
            }
            Ok(())
        });
        if found {
            return true;
        }
    }
    false
}

fn find_serde_attr_kinds(attrs: &[Attribute], targets: &[&str]) -> Vec<(usize, &'static str)> {
    let mut hits = Vec::new();
    for attr in attrs {
        if !attr.path().is_ident("serde") {
            continue;
        }
        let line = attr.span().start().line;
        let _parsed = attr.parse_nested_meta(|meta| {
            for &target in targets {
                if meta.path.is_ident(target) {
                    let kind = match target {
                        "untagged" => "untagged",
                        "tag" => "tag",
                        "flatten" => "flatten",
                        "other" => "other",
                        _ => "",
                    };
                    if !kind.is_empty() {
                        hits.push((line, kind));
                    }
                }
            }
            if meta.input.peek(syn::Token![=]) {
                let _val = meta
                    .value()
                    .and_then(syn::parse::ParseBuffer::parse::<syn::Expr>);
            } else if meta.input.peek(syn::token::Paren) {
                let content;
                let _group = syn::parenthesized!(content in meta.input);
                let _tokens = content.parse::<proc_macro2::TokenStream>();
            }
            Ok(())
        });
    }
    hits
}

/// Checks production `struct` items for serde content-buffering derives and secret `Debug` leaks.
pub(crate) fn check_struct_item(rel: &str, node: &syn::ItemStruct, findings: &mut Vec<Finding>) {
    check_serde_content_buffering(rel, &node.attrs, node.fields.iter(), findings);
    if !derives_debug(&node.attrs) {
        return;
    }
    for field in &node.fields {
        if let Some(ident) = &field.ident {
            let fname = ident.to_string();
            if is_secret_field(&fname, &field.ty) {
                findings.push(Finding::error(
                    rel,
                    ident.span().start().line,
                    "rust-secret-derive-debug",
                    format!(
                        "Secret Debug leak: `#[derive(Debug)]` on `{}` exposes secret-bearing field `{fname}`.",
                        node.ident
                    ),
                    "Implement `fmt::Debug` manually and redact secret fields with `\"[REDACTED]\"` (see `docs/ARCHITECTURE.md`).",
                ));
            }
        }
    }
}

/// Checks production `enum` items for serde content-buffering derives and
/// forward-compatible `#[serde(other)]` fallbacks on unit-only `bistre-protocol` enums.
pub(crate) fn check_enum_item(rel: &str, node: &syn::ItemEnum, findings: &mut Vec<Finding>) {
    check_serde_content_buffering(
        rel,
        &node.attrs,
        node.variants.iter().flat_map(|v| v.fields.iter()),
        findings,
    );
    if rel.starts_with("crates/bistre-protocol/src/")
        && matches!(node.vis, syn::Visibility::Public(_))
        && derives_trait(&node.attrs, "Deserialize")
        && !node.variants.is_empty()
        && node
            .variants
            .iter()
            .all(|v| matches!(v.fields, syn::Fields::Unit))
    {
        let has_other = node
            .variants
            .iter()
            .any(|v| !find_serde_attr_kinds(&v.attrs, &["other"]).is_empty());
        if !has_other {
            findings.push(Finding::error(
                rel,
                node.ident.span().start().line,
                "protocol-enum-serde-other",
                format!(
                    "Forward-compat violation: unit-only `pub enum {}` deriving `Deserialize` lacks a `#[serde(other)]` fallback variant.",
                    node.ident
                ),
                "Mark a fail-closed fallback variant with `#[serde(other)]` so newer wire values decode safely (see `docs/ARCHITECTURE.md`).",
            ));
        }
    }
}

fn check_serde_content_buffering<'a>(
    rel: &str,
    item_attrs: &[Attribute],
    fields: impl Iterator<Item = &'a syn::Field>,
    findings: &mut Vec<Finding>,
) {
    let has_deserialize = derives_trait(item_attrs, "Deserialize");
    let has_serialize = derives_trait(item_attrs, "Serialize");
    if !has_deserialize && !has_serialize {
        return;
    }
    if has_deserialize {
        for (line, kind) in find_serde_attr_kinds(item_attrs, &["untagged", "tag"]) {
            findings.push(Finding::error(
                rel,
                line,
                "rust-serde-content-buffering",
                format!(
                    "Serde content buffering: `#[derive(Deserialize)]` with `#[serde({kind})]` pulls `serde::__private::de::Content` into binaries."
                ),
                "Implement `serde::Deserialize` directly with a `serde::de::Visitor` or `bistre_protocol::impl_tagged_deserialize!` (see `docs/ARCHITECTURE.md`).",
            ));
        }
    }
    for field in fields {
        for (line, _kind) in find_serde_attr_kinds(&field.attrs, &["flatten"]) {
            let (msg, hint) = match (has_serialize, has_deserialize) {
                (true, true) => (
                    "Serde content buffering: `#[derive(Serialize, Deserialize)]` with `#[serde(flatten)]` pulls `Content` and `FlatMapSerializer` into binaries.",
                    "Serialize and deserialize fields explicitly without `#[serde(flatten)]` (see `docs/ARCHITECTURE.md`).",
                ),
                (false, true) => (
                    "Serde content buffering: `#[derive(Deserialize)]` with `#[serde(flatten)]` pulls `serde::__private::de::Content` into binaries.",
                    "Deserialize fields explicitly without `#[serde(flatten)]` (see `docs/ARCHITECTURE.md`).",
                ),
                (true, false) => (
                    "Serde content buffering: `#[derive(Serialize)]` with `#[serde(flatten)]` pulls `serde::__private::ser::FlatMapSerializer` into binaries.",
                    "Implement `serde::Serialize` with `SerializeMap` directly without `#[serde(flatten)]` (see `docs/ARCHITECTURE.md`).",
                ),
                (false, false) => continue,
            };
            findings.push(Finding::error(
                rel,
                line,
                "rust-serde-content-buffering",
                msg,
                hint,
            ));
        }
    }
}
