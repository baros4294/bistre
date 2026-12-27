//! Pure predicate helpers for `bistre-tool`.

use quote::ToTokens;
use syn::Attribute;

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

/// Returns true when a struct field name and type indicate a secret/credential that must not be
/// exposed via `#[derive(Debug)]`.
pub(crate) fn is_secret_field(field_name: &str, ty: &syn::Type) -> bool {
    let lower = field_name.to_ascii_lowercase();
    let ty_str = ty.to_token_stream().to_string().replace(' ', "");

    // Non-secret scalar / diagnostic / count types never hold raw secrets.
    if is_non_secret_type(&ty_str) {
        return false;
    }

    // Explicit non-secret metadata/diagnostic/LLM-token-count identifiers.
    if is_non_secret_field_name(&lower) {
        return false;
    }

    if lower.contains("secret")
        || lower.contains("password")
        || lower.contains("passphrase")
        || lower.contains("credential")
        || lower.contains("api_key")
        || lower.contains("private_key")
        || lower.contains("access_key")
        || lower.contains("master_key")
        || lower.contains("vault_key")
        || lower.contains("signing_key")
        || lower.contains("encryption_key")
        || lower.contains("auth_token")
        || lower.contains("access_token")
        || lower.contains("refresh_token")
        || lower.contains("bearer_token")
        || lower.contains("session_token")
        || lower.contains("oauth_token")
        || lower.contains("api_token")
    {
        return true;
    }

    // Generic `token` / `key` / `keys` field names holding secret-bearing types.
    if matches!(lower.as_str(), "token" | "tokens" | "key" | "keys") {
        // `Zeroizing<...>` or fixed byte arrays (`[u8; N]`) or `Vec<u8>` are always secret-like;
        // `token` with `String` is also secret-like unless exempted above.
        if ty_str.contains("Zeroizing")
            || ty_str.contains("Secret")
            || ty_str.contains("[u8")
            || ty_str.contains("Vec<u8>")
        {
            return true;
        }
        if lower == "token" && ty_str.contains("String") {
            return true;
        }
    }

    false
}

fn is_non_secret_type(ty_str: &str) -> bool {
    matches!(
        ty_str,
        "bool"
            | "u8"
            | "u16"
            | "u32"
            | "u64"
            | "u128"
            | "usize"
            | "i8"
            | "i16"
            | "i32"
            | "i64"
            | "i128"
            | "isize"
            | "f32"
            | "f64"
            | "DiagnosticKey"
            | "Option<DiagnosticKey>"
            | "Instant"
            | "Option<Instant>"
            | "Duration"
            | "Option<Duration>"
    )
}

fn is_non_secret_field_name(lower: &str) -> bool {
    matches!(
        lower,
        "status_key"
            | "error_key"
            | "diagnostic_key"
            | "idempotency_key"
            | "cache_key_seed"
            | "key_hint"
            | "has_api_key"
            | "requires_api_key"
            | "show_token_metrics"
            | "continuation_token"
    ) || lower.ends_with("_tokens")
        || lower.starts_with("first_token")
        || lower.starts_with("last_token")
}

/// Returns true when a SQL string literal defines a `WITHOUT ROWID` table containing TEXT or BLOB
/// columns (severe B-tree write amplification / overflow splits in SQLite).
pub(crate) fn is_without_rowid_large_table(sql: &str) -> bool {
    let upper = sql.to_ascii_uppercase();
    if !upper.contains("WITHOUT ROWID") || !upper.contains("CREATE TABLE") {
        return false;
    }
    // Check every `CREATE TABLE ... WITHOUT ROWID` statement in the string.
    for stmt in upper.split(';') {
        if stmt.contains("CREATE TABLE")
            && stmt.contains("WITHOUT ROWID")
            && (contains_sql_word(stmt, "TEXT") || contains_sql_word(stmt, "BLOB"))
        {
            return true;
        }
    }
    false
}

fn contains_sql_word(haystack: &str, word: &str) -> bool {
    haystack
        .split(|c: char| !c.is_ascii_alphanumeric() && c != '_')
        .any(|tok| tok == word)
}

/// Returns true if a string literal or macro token stream contains a `store: true` JSON pair.
pub(crate) fn has_literal_store_true(raw: &str) -> bool {
    let bytes = raw.as_bytes();
    let needle = b"\"store\"";
    let mut i = 0;
    while i + needle.len() <= bytes.len() {
        if bytes.get(i..i + needle.len()) == Some(needle) {
            let mut j = i + needle.len();
            while bytes.get(j).is_some_and(u8::is_ascii_whitespace) {
                j += 1;
            }
            if bytes.get(j) == Some(&b':') {
                j += 1;
                while bytes.get(j).is_some_and(u8::is_ascii_whitespace) {
                    j += 1;
                }
                if bytes.get(j..j + 4) == Some(b"true") {
                    let after = bytes.get(j + 4);
                    if !after.is_some_and(|b| b.is_ascii_alphanumeric() || *b == b'_') {
                        return true;
                    }
                }
            }
        }
        i += 1;
    }
    false
}

/// Returns true when a string literal looks like a hardcoded model identifier.
pub(crate) fn is_hardcoded_model_literal(s: &str) -> bool {
    let lower = s.to_ascii_lowercase();
    for seg in lower.split(|c: char| c.is_whitespace() || matches!(c, ',' | ';' | '/' | '"' | '\''))
    {
        if looks_like_model_id(seg) {
            return true;
        }
    }
    false
}

fn looks_like_model_id(tok: &str) -> bool {
    let prefixes_digit: &[&str] = &["gpt-", "gemini-", "grok-", "qwen"];
    for p in prefixes_digit {
        if let Some(rest) = tok.strip_prefix(p)
            && rest.as_bytes().first().is_some_and(u8::is_ascii_digit)
        {
            return true;
        }
    }
    if let Some(rest) = tok.strip_prefix("o")
        && let Some(after) = rest.strip_prefix(|c: char| matches!(c, '1' | '3' | '4'))
        && (after.starts_with("-mini") || after.starts_with("-pro"))
    {
        return true;
    }
    if let Some(rest) = tok.strip_prefix("claude-")
        && (rest.as_bytes().first().is_some_and(u8::is_ascii_digit)
            || rest.starts_with("opus")
            || rest.starts_with("sonnet")
            || rest.starts_with("haiku"))
    {
        return true;
    }
    if let Some(rest) = tok.strip_prefix("llama") {
        let r = rest.strip_prefix('-').unwrap_or(rest);
        if r.as_bytes().first().is_some_and(u8::is_ascii_digit) {
            return true;
        }
    }
    if let Some(rest) = tok.strip_prefix("mistral-")
        && (rest.starts_with("large") || rest.starts_with("small") || rest.starts_with("medium"))
    {
        return true;
    }
    if let Some(rest) = tok.strip_prefix("deepseek-")
        && (rest.starts_with("chat")
            || rest.starts_with("r1")
            || (rest.starts_with('v') && rest.as_bytes().get(1).is_some_and(u8::is_ascii_digit)))
    {
        return true;
    }
    false
}

/// Returns the first banned OEM brand name found as a whole word in `s`, if any.
pub(crate) fn find_banned_brand(s: &str) -> Option<&'static str> {
    // Kept split in static pairs so this file never triggers its own brand guard.
    const BRANDS: &[(&str, &str)] = &[
        ("One", "Plus"),
        ("Xiao", "mi"),
        ("MI", "UI"),
        ("Hyper", "OS"),
        ("Sam", "sung"),
        ("Hua", "wei"),
        ("OP", "PO"),
        ("Vi", "vo"),
        ("Real", "me"),
    ];
    for &(a, b) in BRANDS {
        let full = format!("{a}{b}");
        if s.split(|c: char| !c.is_ascii_alphanumeric() && c != '_')
            .any(|tok| tok == full)
        {
            return Some(match a {
                "One" => "OEM-brand",
                _ => a,
            });
        }
    }
    None
}

/// Normalizes a `syn::Path` to `a::b::c` without spaces.
pub(crate) fn path_to_string(path: &syn::Path) -> String {
    path.segments
        .iter()
        .map(|s| s.ident.to_string())
        .collect::<Vec<_>>()
        .join("::")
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
