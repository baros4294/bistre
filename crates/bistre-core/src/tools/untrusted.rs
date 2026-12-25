//! Shared randomized-nonce untrusted content delimiter (`wrap_untrusted`).
//!
//! Every external or untrusted payload (`web_fetch`, `web_search`, `read`, `grep`,
//! `shell`, `skill_load`, `[Saved memory]`, `@` context resolvers) is framed with
//! a per-call 128-bit cryptographic random hex nonce so untrusted text cannot forge
//! a closing delimiter and break out of the data boundary.

const TRUNCATION_MARKER: &str = "\n[...truncated...]";

/// Wraps untrusted `content` from `source` in a randomized-nonce XML-like boundary.
///
/// The nonce is freshly generated from the OS CSPRNG on every call. Any literal
/// occurrence of the generated closing tag inside `content` is neutralized.
#[must_use]
pub(crate) fn wrap_untrusted(source: &str, content: &str) -> String {
    let clean_source = sanitize_source(source);
    let nonce = bistre_crypto::random_nonce_hex().unwrap_or_else(|_| {
        // CSPRNG failure fallback: mix wall-clock nanos + content blake3 digest.
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0_u128, |d| d.as_nanos());
        let mut h = blake3::Hasher::new();
        h.update(&now.to_le_bytes());
        h.update(clean_source.as_bytes());
        h.update(content.as_bytes());
        let hex = h.finalize().to_hex();
        hex.as_str().get(..32).unwrap_or("fallback").to_owned()
    });
    let close_tag = format!("</untrusted_data_{nonce}>");
    let safe_body = if content.contains(&close_tag) {
        content.replace(&close_tag, "[escaped_boundary]")
    } else {
        content.to_owned()
    };
    format!("<untrusted_data_{nonce} source=\"{clean_source}\">\n{safe_body}\n{close_tag}")
}

/// Truncates `content` on a UTF-8 char boundary to at most `max_bytes` (appending a
/// truncation marker when clipped) *before* wrapping in a randomized-nonce boundary.
///
/// Centralizing truncate-before-wrap guarantees closing `</untrusted_data_<nonce>>`
/// tags are never severed by downstream byte budgets.
#[must_use]
pub(crate) fn wrap_untrusted_bounded(source: &str, content: &str, max_bytes: usize) -> String {
    if content.len() <= max_bytes {
        return wrap_untrusted(source, content);
    }
    let cut = content.floor_char_boundary(max_bytes);
    let prefix = content.get(..cut).unwrap_or("");
    let mut bounded = String::with_capacity(cut.saturating_add(TRUNCATION_MARKER.len()));
    bounded.push_str(prefix);
    bounded.push_str(TRUNCATION_MARKER);
    wrap_untrusted(source, &bounded)
}

fn sanitize_source(source: &str) -> String {
    let mut out = String::with_capacity(source.len().min(64));
    for ch in source.chars().take(64) {
        if ch.is_ascii_alphanumeric() || matches!(ch, '_' | '-' | '.' | '/' | ':' | ' ') {
            out.push(ch);
        } else {
            out.push('_');
        }
    }
    if out.is_empty() {
        "external".to_owned()
    } else {
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wrap_untrusted_uses_unique_randomized_nonce_per_call() {
        let a = wrap_untrusted("web_fetch", "hello");
        let b = wrap_untrusted("web_fetch", "hello");
        assert_ne!(a, b);
        assert!(a.starts_with("<untrusted_data_"));
        assert!(a.contains("source=\"web_fetch\""));
        assert!(a.contains("\nhello\n</untrusted_data_"));
    }

    #[test]
    fn wrap_untrusted_sanitizes_source_attribute() {
        let wrapped = wrap_untrusted("bad\"source<>", "payload");
        assert!(!wrapped.contains("bad\"source"));
        assert!(wrapped.contains("source=\"bad_source__\""));
    }

    #[test]
    fn wrap_untrusted_bounded_preserves_closing_tag_when_truncated() {
        let payload = format!("{}éééé{}", "a".repeat(60), "b".repeat(60));
        let wrapped = wrap_untrusted_bounded("workspace_file:AGENTS.md", &payload, 65);
        let nonce = wrapped
            .strip_prefix("<untrusted_data_")
            .and_then(|rest| rest.split_once(' '))
            .map_or("", |(n, _)| n);
        assert_eq!(nonce.len(), 32);
        assert!(wrapped.ends_with(&format!("\n</untrusted_data_{nonce}>")));
        assert!(wrapped.contains("\n[...truncated...]\n</untrusted_data_"));
        assert!(!wrapped.contains(&"b".repeat(10)));
    }

    #[test]
    fn wrap_untrusted_bounded_leaves_short_content_unmarked_and_handles_zero_cap() {
        let short = wrap_untrusted_bounded("blob:a.txt", "ok", 1024);
        assert!(short.contains("\nok\n</untrusted_data_"));
        assert!(!short.contains("[...truncated...]"));

        let zero = wrap_untrusted_bounded("blob:a.txt", "oversized", 0);
        let nonce = zero
            .strip_prefix("<untrusted_data_")
            .and_then(|rest| rest.split_once(' '))
            .map_or("", |(n, _)| n);
        assert_eq!(nonce.len(), 32);
        assert!(zero.ends_with(&format!("\n</untrusted_data_{nonce}>")));
        assert!(zero.contains("[...truncated...]"));
    }
}
