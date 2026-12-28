//! Attribute suppression and `LazyLock` helper analysis for `bistre-tool`.

use std::collections::BTreeSet;

use quote::ToTokens;
use syn::spanned::Spanned;
use syn::visit::{self, Visit};
use syn::{Attribute, Expr, ExprCall, ExprMethodCall, ItemStatic};

use crate::checks::{derives_debug, has_cfg_test, is_secret_field, path_to_string};
use crate::{AUDITED_UNSAFE_FILES, Finding};

/// Forbidden lint names in both `#[allow(...)]` and `#[expect(...)]`.
const FORBIDDEN_SUPPRESSED_LINTS: &[&str] = &[
    "clippy::all",
    "clippy::pedantic",
    "clippy::complexity",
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

/// Lint names forbidden under `#[allow(...)]` (must use audited `#[expect(..., reason = "...")]`
/// where centralized wrappers exist).
const FORBIDDEN_ALLOW_ONLY_LINTS: &[&str] = &[
    "clippy::disallowed_methods",
    "clippy::too_many_lines",
    "clippy::cognitive_complexity",
    "clippy::too_many_arguments",
];

struct CallTracker<'a> {
    private_fns: &'a BTreeSet<String>,
    in_lazy: bool,
    called_in_lazy: BTreeSet<String>,
    called_outside_lazy: BTreeSet<String>,
}

impl<'ast> Visit<'ast> for CallTracker<'_> {
    fn visit_item_static(&mut self, node: &'ast ItemStatic) {
        let prev = self.in_lazy;
        let ty_str = node.ty.to_token_stream().to_string();
        if ty_str.contains("LazyLock") || ty_str.contains("OnceLock") {
            self.in_lazy = true;
        }
        visit::visit_item_static(self, node);
        self.in_lazy = prev;
    }

    fn visit_expr_call(&mut self, node: &'ast ExprCall) {
        if let Expr::Path(ep) = &*node.func {
            let name = path_to_string(&ep.path);
            if name.ends_with("LazyLock::new") || name.ends_with("OnceLock::get_or_init") {
                let prev = self.in_lazy;
                self.in_lazy = true;
                visit::visit_expr_call(self, node);
                self.in_lazy = prev;
                return;
            }
            if self.private_fns.contains(&name) {
                if self.in_lazy {
                    self.called_in_lazy.insert(name);
                } else {
                    self.called_outside_lazy.insert(name);
                }
            }
        }
        visit::visit_expr_call(self, node);
    }

    fn visit_expr_method_call(&mut self, node: &'ast ExprMethodCall) {
        if node.method == "get_or_init" {
            let prev = self.in_lazy;
            self.in_lazy = true;
            visit::visit_expr_method_call(self, node);
            self.in_lazy = prev;
            return;
        }
        visit::visit_expr_method_call(self, node);
    }
}

/// Finds private helper functions in the file that are ONLY called inside `LazyLock::new(...)`
/// or `OnceLock::get_or_init(...)` initializers (e.g. `static_re` / `compile_static_regex`).
pub(crate) fn collect_lazylock_only_helpers(ast: &syn::File) -> BTreeSet<String> {
    let mut private_fns: BTreeSet<String> = BTreeSet::new();
    for item in &ast.items {
        if let syn::Item::Fn(f) = item
            && matches!(f.vis, syn::Visibility::Inherited)
            && !has_cfg_test(&f.attrs)
        {
            private_fns.insert(f.sig.ident.to_string());
        }
    }
    if private_fns.is_empty() {
        return BTreeSet::new();
    }

    let mut tracker = CallTracker {
        private_fns: &private_fns,
        in_lazy: false,
        called_in_lazy: BTreeSet::new(),
        called_outside_lazy: BTreeSet::new(),
    };
    tracker.visit_file(ast);
    tracker
        .called_in_lazy
        .difference(&tracker.called_outside_lazy)
        .cloned()
        .collect()
}

/// Inspects any `#[...]` / `#![...]` attribute for banned lint suppressions.
pub(crate) fn check_attribute(rel: &str, attr: &Attribute, findings: &mut Vec<Finding>) {
    let line = attr.span().start().line;
    let path_str = path_to_string(attr.path());

    if path_str == "cfg_attr" {
        check_cfg_attr(rel, attr, line, findings);
        return;
    }

    if path_str == "allow" || path_str == "expect" {
        check_lint_meta_list(rel, attr, &path_str, line, findings);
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
            "`cfg_attr(..., allow/expect(...))` conditional lint suppression is forbidden.",
            "Fix the underlying lint instead of hiding it behind cfg_attr (see `AGENTS.md` invariant 6 and `CONTRIBUTING.md`).",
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
                    "Raw `allow(unsafe_code)` is forbidden; only audited shims may use `expect(unsafe_code, reason = ...)`.",
                    "Remove unsafe code or isolate it to an audited shim with an audited expect reason (see `AGENTS.md` invariant 6 and `docs/ARCHITECTURE.md`).",
                ));
            } else if !AUDITED_UNSAFE_FILES.contains(&rel) {
                findings.push(Finding::error(
                    rel,
                    line,
                    "rust-lint-bypass",
                    "`expect(unsafe_code)` is forbidden outside the audited unsafe shim allowlist.",
                    "Move OS FFI shims into an audited unsafe module or use safe Rust (see `AGENTS.md` invariant 6 and `docs/ARCHITECTURE.md`).",
                ));
            }
            continue;
        }

        if FORBIDDEN_SUPPRESSED_LINTS.contains(&lint.as_str())
            || (kind == "allow" && FORBIDDEN_ALLOW_ONLY_LINTS.contains(&lint.as_str()))
        {
            let rule = if lint == "clippy::not_unsafe_ptr_arg_deref" {
                "ffi-safety"
            } else {
                "rust-lint-bypass"
            };
            findings.push(Finding::error(
                rel,
                line,
                rule,
                format!(
                    "`#[{kind}({lint})]` suppresses a mandatory Rust safety or anti-slop lint."
                ),
                format!("Remove `#[{kind}({lint})]` and fix the underlying issue (see `AGENTS.md` invariants 3 and 6, and `CONTRIBUTING.md`)."),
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
                    .and_then(syn::parse::ParseBuffer::parse::<Expr>);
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
                        "`#[derive(Debug)]` on struct `{}` exposes secret-bearing field `{fname}`.",
                        node.ident
                    ),
                    "Implement `fmt::Debug` manually and redact secret fields with `\"[REDACTED]\"`.",
                ));
            }
        }
    }
}

/// Checks production `enum` items for serde content-buffering derives.
pub(crate) fn check_enum_item(rel: &str, node: &syn::ItemEnum, findings: &mut Vec<Finding>) {
    check_serde_content_buffering(
        rel,
        &node.attrs,
        node.variants.iter().flat_map(|v| v.fields.iter()),
        findings,
    );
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
                    "`#[derive(Deserialize)]` with `#[serde({kind})]` pulls in `serde::__private::de::Content` buffering."
                ),
                "Implement `serde::Deserialize` directly with a `serde::de::Visitor` or `bistre_protocol::impl_tagged_deserialize!`.",
            ));
        }
    }
    for field in fields {
        for (line, _kind) in find_serde_attr_kinds(&field.attrs, &["flatten"]) {
            let (msg, hint) = match (has_serialize, has_deserialize) {
                (true, true) => (
                    "`#[derive(Serialize, Deserialize)]` with `#[serde(flatten)]` pulls in `serde::__private::de::Content` and `FlatMapSerializer`.",
                    "Serialize and deserialize fields explicitly without `#[serde(flatten)]`.",
                ),
                (false, true) => (
                    "`#[derive(Deserialize)]` with `#[serde(flatten)]` pulls in `serde::__private::de::Content` buffering.",
                    "Deserialize fields explicitly without `#[serde(flatten)]`.",
                ),
                (true, false) => (
                    "`#[derive(Serialize)]` with `#[serde(flatten)]` pulls in `serde::__private::ser::FlatMapSerializer`.",
                    "Implement `serde::Serialize` with `SerializeMap` directly without `#[serde(flatten)]`.",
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
