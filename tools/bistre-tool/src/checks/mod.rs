//! Pure AST and `syn` syntax helpers for `bistre-tool`.

mod predicates;

use quote::ToTokens;
use syn::Attribute;

pub(crate) use predicates::{
    find_banned_brand, has_literal_store_true, is_hardcoded_model_literal, is_secret_field,
    is_without_rowid_large_table,
};

/// Returns true if an attribute slice contains `#[cfg(test)]` (or `#[cfg(all(..., test, ...))]`).
pub(crate) fn has_cfg_test(attrs: &[Attribute]) -> bool {
    attrs.iter().any(attr_is_cfg_test)
}

fn attr_is_cfg_test(attr: &Attribute) -> bool {
    if !attr.path().is_ident("cfg") {
        return false;
    }
    let mut found = false;
    let _parsed = attr.parse_nested_meta(|meta| {
        if meta.path.is_ident("test") {
            found = true;
            return Ok(());
        }
        if meta.path.is_ident("all") {
            let _inner = meta.parse_nested_meta(|nested| {
                if nested.path.is_ident("test") {
                    found = true;
                }
                Ok(())
            });
        }
        Ok(())
    });
    found
}

/// Slices `src` before the first inline `#[cfg(test)]` or `#[cfg(all(..., test, ...))]`
/// module block (`mod <name> {`), leaving non-inline declarations like `#[cfg(test)] mod tests;`
/// or `#[cfg(test)] use ...;` intact so downstream production code is still scanned.
pub(crate) fn strip_inline_cfg_test(src: &str) -> &str {
    let mut offset = 0;
    for raw_line in src.split_inclusive('\n') {
        let trimmed = raw_line.trim_start();
        if let Some(attr_len) = cfg_test_attr_end(trimmed) {
            let attr_abs = offset + (raw_line.len() - trimmed.len());
            if is_inline_mod_block(src.get(attr_abs + attr_len..).unwrap_or("")) {
                return src.get(..attr_abs).unwrap_or(src);
            }
        }
        offset += raw_line.len();
    }
    src
}

fn cfg_test_attr_end(trimmed: &str) -> Option<usize> {
    const PREFIX: &str = "#[cfg(";
    let rest = trimmed.strip_prefix(PREFIX)?;
    let mut depth: usize = 1;
    let close_paren = rest.bytes().position(|b| {
        match b {
            b'(' => depth += 1,
            b')' => depth -= 1,
            _ => {}
        }
        depth == 0
    })?;
    if !cfg_expr_is_test(rest.get(..close_paren)?.trim()) {
        return None;
    }
    let after_paren = rest.get(close_paren + 1..)?;
    let after_ws = after_paren.trim_start();
    after_ws
        .starts_with(']')
        .then_some(PREFIX.len() + close_paren + 1 + (after_paren.len() - after_ws.len()) + 1)
}

fn cfg_expr_is_test(inner: &str) -> bool {
    if inner == "test" {
        return true;
    }
    let Some(body) = inner.strip_prefix("all(").and_then(|s| s.strip_suffix(')')) else {
        return false;
    };
    let mut depth: usize = 0;
    body.split(|c| {
        if c == '(' {
            depth += 1;
        } else if c == ')' {
            depth = depth.saturating_sub(1);
        }
        c == ',' && depth == 0
    })
    .any(|part| part.trim() == "test")
}

fn is_inline_mod_block(mut rest: &str) -> bool {
    loop {
        rest = rest.trim_start();
        if let Some(after) = rest.strip_prefix("//") {
            rest = after.split_once('\n').map_or("", |(_, tail)| tail);
        } else if let Some(after) = rest.strip_prefix("#[")
            && let Some(close) = after.find(']')
        {
            rest = after.get(close + 1..).unwrap_or("");
        } else {
            break;
        }
    }
    let Some(after_mod) = rest.strip_prefix("mod") else {
        return false;
    };
    if !after_mod.starts_with(char::is_whitespace) {
        return false;
    }
    let after_ident = after_mod
        .trim_start()
        .trim_start_matches(|c: char| c.is_ascii_alphanumeric() || c == '_');
    after_ident.trim_start().starts_with('{')
}

/// Extracts `#[path = "..."]` string literal value when present.
pub(crate) fn extract_path_attr(attrs: &[Attribute]) -> Option<String> {
    for attr in attrs {
        if !attr.path().is_ident("path") {
            continue;
        }
        if let syn::Meta::NameValue(nv) = &attr.meta
            && let syn::Expr::Lit(expr_lit) = &nv.value
            && let syn::Lit::Str(lit_str) = &expr_lit.lit
        {
            return Some(lit_str.value());
        }
    }
    None
}

/// Returns true if the attribute list derives `Debug` (`#[derive(..., Debug, ...)]`).
pub(crate) fn derives_debug(attrs: &[Attribute]) -> bool {
    for attr in attrs {
        if !attr.path().is_ident("derive") {
            continue;
        }
        let mut has_debug = false;
        let _parsed = attr.parse_nested_meta(|meta| {
            let last = meta.path.segments.last().map(|seg| seg.ident.to_string());
            if matches!(last.as_deref(), Some("Debug")) {
                has_debug = true;
            }
            Ok(())
        });
        if has_debug {
            return true;
        }
    }
    false
}

/// Normalizes a `syn::Path` to `a::b::c` without spaces.
pub(crate) fn path_to_string(path: &syn::Path) -> String {
    path.segments
        .iter()
        .map(|s| s.ident.to_string())
        .collect::<Vec<_>>()
        .join("::")
}

/// Walks a `syn::UseTree` and invokes `on_leaf(prefix, ident, line)` for every leaf name/rename.
pub(crate) fn walk_use_tree(
    tree: &syn::UseTree,
    prefix: &str,
    on_leaf: &mut impl FnMut(&str, &str, usize),
) {
    match tree {
        syn::UseTree::Path(p) => {
            let next = if prefix.is_empty() {
                p.ident.to_string()
            } else {
                format!("{prefix}::{}", p.ident)
            };
            walk_use_tree(&p.tree, &next, on_leaf);
        }
        syn::UseTree::Group(g) => {
            for item in &g.items {
                walk_use_tree(item, prefix, on_leaf);
            }
        }
        syn::UseTree::Name(n) => {
            on_leaf(prefix, &n.ident.to_string(), n.ident.span().start().line);
        }
        syn::UseTree::Rename(r) => {
            on_leaf(prefix, &r.ident.to_string(), r.ident.span().start().line);
        }
        syn::UseTree::Glob(_) => {}
    }
}

/// Returns true when `path` invokes `debug_assert`, `debug_assert_eq`, or `debug_assert_ne`.
pub(crate) fn is_debug_assert_macro(path: &syn::Path) -> bool {
    let last = path.segments.last().map(|seg| seg.ident.to_string());
    matches!(
        last.as_deref(),
        Some("debug_assert" | "debug_assert_eq" | "debug_assert_ne")
    )
}

/// Returns true when a macro token stream references `libc::` or `windows_sys::` (outside literals).
pub(crate) fn tokens_contain_ffi_path(tokens: proc_macro2::TokenStream) -> bool {
    let mut iter = tokens.into_iter().peekable();
    while let Some(tt) = iter.next() {
        match tt {
            proc_macro2::TokenTree::Group(group) => {
                if tokens_contain_ffi_path(group.stream()) {
                    return true;
                }
            }
            proc_macro2::TokenTree::Ident(ident) if ident == "libc" || ident == "windows_sys" => {
                if matches!(
                    iter.peek(),
                    Some(proc_macro2::TokenTree::Punct(p)) if p.as_char() == ':'
                ) {
                    let _first_colon = iter.next();
                    if matches!(
                        iter.peek(),
                        Some(proc_macro2::TokenTree::Punct(p)) if p.as_char() == ':'
                    ) {
                        return true;
                    }
                }
            }
            _ => {}
        }
    }
    false
}

pub(crate) fn is_bare_wildcard_pat(pat: &syn::Pat) -> bool {
    match pat {
        syn::Pat::Wild(_) => true,
        syn::Pat::Type(pt) => matches!(&*pt.pat, syn::Pat::Wild(_)),
        _ => false,
    }
}

pub(crate) fn is_direct_critical_call(expr: &syn::Expr) -> bool {
    match expr {
        syn::Expr::Paren(p) => is_direct_critical_call(&p.expr),
        syn::Expr::Await(a) => is_direct_critical_call(&a.base),
        syn::Expr::MethodCall(mc) => is_storage_or_vault_expr(&mc.receiver),
        syn::Expr::Call(call) => {
            if let syn::Expr::Path(ep) = &*call.func {
                let name = path_to_string(&ep.path);
                let last = name.rsplit("::").next().unwrap_or(name.as_str());
                matches!(last, "load_tool_permissions" | "load_provider_overrides")
                    || name.ends_with("context_exclusion::load")
            } else {
                false
            }
        }
        _ => false,
    }
}

fn is_storage_or_vault_expr(expr: &syn::Expr) -> bool {
    match expr {
        syn::Expr::Path(ep) => matches!(path_to_string(&ep.path).as_str(), "storage" | "vault"),
        syn::Expr::Field(ef) => matches!(
            ef.member.to_token_stream().to_string().as_str(),
            "storage" | "vault"
        ),
        syn::Expr::Reference(er) => is_storage_or_vault_expr(&er.expr),
        syn::Expr::Paren(ep) => is_storage_or_vault_expr(&ep.expr),
        _ => false,
    }
}
