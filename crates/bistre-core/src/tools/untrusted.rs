//! Shared randomized-nonce untrusted content delimiter (`wrap_untrusted`).
//!
//! Every external or untrusted payload (`web_fetch`, `web_search`, `read`, `grep`,
//! `shell`, `skill_load`, `[Saved memory]`, `@` context resolvers) is framed with
//! a per-call 128-bit cryptographic random hex nonce so untrusted text cannot forge
//! a closing delimiter and break out of the data boundary.

const TRUNCATION_MARKER: &str = "\n[...truncated...]";

/// Generates a fresh 128-bit lowercase-hex nonce from the OS CSPRNG.
///
/// Fails closed by aborting the process if the OS CSPRNG is unavailable; a
/// broken OS CSPRNG is an unrecoverable security-boundary failure and must
/// never degrade to a predictable hash or literal fallback.
#[must_use]
pub(crate) fn boundary_nonce_hex() -> String {
    match bistre_crypto::random_nonce_hex() {
        Ok(nonce) => nonce,
        Err(err) => {
            crate::events::warn_err(
                &err,
                "OS CSPRNG unavailable for untrusted boundary nonce; aborting fail-closed",
            );
            std::process::abort()
        }
    }
}

fn wrap_untrusted_parts(source: &str, content: &str, suffix: &str) -> String {
    let clean_source = sanitize_source(source);
    let nonce = boundary_nonce_hex();
    let close_tag = format!("</untrusted_data_{nonce}>");
    let escaped_body = content
        .contains(&close_tag)
        .then(|| content.replace(&close_tag, "[escaped_boundary]"));
    let body = escaped_body.as_deref().unwrap_or(content);
    let cap = 16
        + nonce.len()
        + 9
        + clean_source.len()
        + 3
        + body.len()
        + suffix.len()
        + 1
        + close_tag.len();
    let mut out = String::with_capacity(cap);
    out.push_str("<untrusted_data_");
    out.push_str(&nonce);
    out.push_str(" source=\"");
    out.push_str(&clean_source);
    out.push_str("\">\n");
    out.push_str(body);
    out.push_str(suffix);
    out.push('\n');
    out.push_str(&close_tag);
    out
}

/// Wraps untrusted `content` from `source` in a randomized-nonce XML-like boundary.
///
/// The nonce is freshly generated from the OS CSPRNG on every call. Any literal
/// occurrence of the generated closing tag inside `content` is neutralized.
#[must_use]
pub(crate) fn wrap_untrusted(source: &str, content: &str) -> String {
    wrap_untrusted_parts(source, content, "")
}

/// Truncates `content` on a UTF-8 char boundary to at most `max_bytes` (appending a
/// truncation marker when clipped) *before* wrapping in a randomized-nonce boundary.
///
/// Centralizing truncate-before-wrap guarantees closing `</untrusted_data_<nonce>>`
/// tags are never severed by downstream byte budgets.
#[must_use]
pub(crate) fn wrap_untrusted_bounded(source: &str, content: &str, max_bytes: usize) -> String {
    if content.len() <= max_bytes {
        return wrap_untrusted_parts(source, content, "");
    }
    let cut = content.floor_char_boundary(max_bytes);
    let prefix = content.get(..cut).unwrap_or("");
    wrap_untrusted_parts(source, prefix, TRUNCATION_MARKER)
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

fn parse_data_envelope(rest: &str) -> Option<(&str, &str, &str)> {
    let after_prefix = rest.strip_prefix("<untrusted_data_")?;
    let (header, after_header) = after_prefix.split_once(">\n")?;
    let (nonce, src_attr) = header.split_once(" source=\"")?;
    let src = src_attr.strip_suffix('"')?;
    let close_marker = format!("\n</untrusted_data_{nonce}>");
    let close_idx = after_header.find(&close_marker)?;
    let body = after_header.get(..close_idx)?;
    let tail = after_header.get(close_idx + close_marker.len()..)?;
    Some((src, body, tail))
}

fn parse_mcp_envelope(rest: &str) -> Option<(&str, &str, &str)> {
    let after_prefix = rest.strip_prefix("<untrusted_mcp_result ")?;
    let (header, after_header) = after_prefix.split_once(">\n")?;
    let nonce_rest = header.strip_prefix("nonce=\"")?;
    let (nonce, attrs) = nonce_rest.split_once('"')?;
    let close_marker = format!("\n</untrusted_mcp_result nonce=\"{nonce}\">");
    let close_idx = after_header.find(&close_marker)?;
    let body = after_header.get(..close_idx)?;
    let tail = after_header.get(close_idx + close_marker.len()..)?;
    let src = attrs
        .split_once(" tool=\"")
        .and_then(|(_, t)| t.split_once('"'))
        .map_or("mcp", |(tool, _)| tool);
    Some((src, body, tail))
}

fn next_envelope_start(rest: &str) -> Option<(usize, bool)> {
    match (
        rest.find("<untrusted_data_"),
        rest.find("<untrusted_mcp_result "),
    ) {
        (Some(d), Some(m)) if d <= m => Some((d, false)),
        (_, Some(m)) => Some((m, true)),
        (Some(d), None) => Some((d, false)),
        (None, None) => None,
    }
}

/// Unwraps balanced `<untrusted_data_NONCE source="...">` and `<untrusted_mcp_result nonce="...">`
/// envelopes before slicing so head/tail previews, search snippets, and paginated history recall
/// never sever a nonce boundary.
pub(crate) fn unwrap_untrusted_envelopes(
    text: &str,
    fallback_source: &str,
) -> Option<(String, String)> {
    let has_marker = text.contains("<untrusted_data_")
        || text.contains("</untrusted_data_")
        || text.contains("<untrusted_mcp_result ")
        || text.contains("</untrusted_mcp_result");
    if !has_marker {
        return None;
    }
    let mut plain = String::with_capacity(text.len());
    let mut source: Option<String> = None;
    let mut rest = text;
    while let Some((open_idx, is_mcp)) = next_envelope_start(rest) {
        let Some(candidate) = rest.get(open_idx..) else {
            break;
        };
        let parsed = if is_mcp {
            parse_mcp_envelope(candidate)
        } else {
            parse_data_envelope(candidate)
        };
        let Some((src, body, tail)) = parsed else {
            break;
        };
        plain.push_str(rest.get(..open_idx).unwrap_or(""));
        plain.push_str(body);
        match &source {
            None => source = Some(src.to_owned()),
            Some(prev) if prev != src => source = Some(fallback_source.to_owned()),
            Some(_) => {}
        }
        rest = tail;
    }
    plain.push_str(rest);
    Some((source.unwrap_or_else(|| fallback_source.to_owned()), plain))
}

fn strip_severed_tags(text: &str) -> String {
    const MARKERS: [&str; 4] = [
        "<untrusted_data_",
        "</untrusted_data_",
        "<untrusted_mcp_result",
        "</untrusted_mcp_result",
    ];
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(idx) = MARKERS.iter().filter_map(|m| rest.find(m)).min() {
        out.push_str(rest.get(..idx).unwrap_or(""));
        let after = rest.get(idx..).unwrap_or("");
        rest = match after.find('>') {
            Some(end) => after.get(end + 1..).unwrap_or(""),
            None => "",
        };
    }
    out.push_str(rest);
    out.trim().to_owned()
}

/// Unwraps any stored envelopes (and strips any severed tags left by SQLite snippet slicing)
/// before re-wrapping `text` with a fresh randomized nonce.
#[must_use]
pub(crate) fn rewrap_untrusted_snippet(text: &str, fallback_source: &str) -> String {
    let (source, plain) = match unwrap_untrusted_envelopes(text, fallback_source) {
        Some((src, body)) => (src, body),
        None => (fallback_source.to_owned(), text.to_owned()),
    };
    let clean = strip_severed_tags(&plain);
    wrap_untrusted(&source, &clean)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn boundary_nonce_hex_returns_distinct_128_bit_hex_without_fallback() {
        let a = boundary_nonce_hex();
        let b = boundary_nonce_hex();
        assert_eq!(a.len(), 32);
        assert_eq!(b.len(), 32);
        assert_ne!(a, b);
        assert!(
            a.bytes()
                .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
        );

        let src = include_str!("untrusted.rs");
        let prod_end = src.find("#[cfg(test)]").unwrap_or(src.len());
        let prod = src.get(..prod_end).unwrap_or("");
        assert!(!prod.contains("SystemTime"));
        assert!(!prod.contains("\"fallback\""));
        assert!(!prod.contains("blake3"));
    }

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
