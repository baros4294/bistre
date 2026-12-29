//! Pure domain and content literal predicates for `bistre-tool`.

use quote::ToTokens;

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
