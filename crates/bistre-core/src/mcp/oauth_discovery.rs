//! MCP OAuth 2.1 resource normalization and challenge header helpers (`D2-5`, `A-001`):
//! - RFC 8707 canonical Resource Indicator normalization
//! - RFC 9728 `WWW-Authenticate: Bearer` challenge hint parsing

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use reqwest::Url;

/// Maximum token JSON payload read during OAuth 2.1 token refreshes (`256 KiB`).
pub(crate) const MAX_OAUTH_HTTP_BYTES: usize = 256 * 1024;

pub(super) fn oauth_err(detail: &str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, detail)
}

pub(super) fn oauth_invalid(detail: &str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, detail)
}

/// Parsed RFC 9728 `WWW-Authenticate: Bearer` challenge hints.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct WwwAuthenticateHint {
    pub resource_metadata: Option<String>,
    pub scope: Option<String>,
}

/// Normalizes an MCP server URI into its canonical RFC 8707 Resource Indicator (lowercase scheme
/// and host, default port omitted, fragment stripped, no embedded credentials).
pub fn canonical_resource_uri(raw: &str) -> BistreResult<String> {
    let mut parsed = Url::parse(raw.trim()).map_err(|_| oauth_invalid("mcp_oauth_resource_url"))?;
    let is_loopback = crate::net::is_loopback_url(parsed.as_str());
    if parsed.scheme() != "https" && !(parsed.scheme() == "http" && is_loopback) {
        return Err(oauth_invalid("mcp_oauth_resource_requires_https"));
    }
    if !parsed.username().is_empty() || parsed.password().is_some() {
        return Err(oauth_invalid("mcp_oauth_embedded_credentials"));
    }
    if !is_loopback {
        drop(crate::ssrf::validate_public_url(parsed.as_str())?);
    }
    parsed.set_fragment(None);
    let mut out = parsed.to_string();
    if parsed.path() == "/" && parsed.query().is_none() && out.ends_with('/') {
        out.pop();
    }
    Ok(out)
}

/// Validates an OAuth 2.1 token endpoint URL, allowing loopback HTTP/HTTPS only when the
/// protected MCP server itself is loopback (`allow_loopback`).
pub(super) fn validate_oauth_endpoint(raw: &str, allow_loopback: bool) -> BistreResult<Url> {
    let parsed = Url::parse(raw.trim()).map_err(|_| oauth_invalid("mcp_oauth_endpoint_url"))?;
    let is_loopback = crate::net::is_loopback_url(parsed.as_str());
    if is_loopback && !allow_loopback {
        return Err(oauth_invalid("mcp_oauth_loopback_disallowed"));
    }
    if parsed.scheme() != "https" && !(allow_loopback && parsed.scheme() == "http" && is_loopback) {
        return Err(oauth_invalid("mcp_oauth_endpoint_requires_https"));
    }
    if !parsed.username().is_empty() || parsed.password().is_some() {
        return Err(oauth_invalid("mcp_oauth_embedded_credentials"));
    }
    if !(allow_loopback && is_loopback) {
        drop(crate::ssrf::validate_public_url(parsed.as_str())?);
    }
    Ok(parsed)
}

/// Extracts `resource_metadata` and `scope` from a `WWW-Authenticate: Bearer ...` header
/// (RFC 9728 §5.1), matching scheme and parameter names case-insensitively.
#[must_use]
pub fn parse_www_authenticate(header: &str) -> WwwAuthenticateHint {
    let mut hint = WwwAuthenticateHint::default();
    let lower = header.to_ascii_lowercase();
    let Some(pos) = lower.find("bearer") else {
        return hint;
    };
    let rest = header.get(pos + 6..).unwrap_or("").trim();
    for (k, v) in parse_auth_params(rest) {
        if k.eq_ignore_ascii_case("resource_metadata") && hint.resource_metadata.is_none() {
            hint.resource_metadata = Some(v);
        } else if k.eq_ignore_ascii_case("scope") && hint.scope.is_none() {
            hint.scope = Some(v);
        }
    }
    hint
}

fn skip_delims(bytes: &[u8], i: &mut usize, include_comma: bool) {
    while bytes
        .get(*i)
        .is_some_and(|b| b.is_ascii_whitespace() || (include_comma && *b == b','))
    {
        *i += 1;
    }
}

fn read_quoted_auth_value(input: &str, i: &mut usize) -> String {
    let bytes = input.as_bytes();
    *i += 1;
    let mut s = String::new();
    while let Some(&b) = bytes.get(*i) {
        if b == b'\\'
            && let Some(ch) = input.get(*i + 1..).and_then(|t| t.chars().next())
        {
            s.push(ch);
            *i += 1 + ch.len_utf8();
            continue;
        }
        if b == b'"' {
            *i += 1;
            break;
        }
        let Some(ch) = input.get(*i..).and_then(|t| t.chars().next()) else {
            break;
        };
        s.push(ch);
        *i += ch.len_utf8();
    }
    s
}

fn parse_auth_params(input: &str) -> Vec<(String, String)> {
    let mut out = Vec::new();
    let bytes = input.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        skip_delims(bytes, &mut i, true);
        let key_start = i;
        while bytes
            .get(i)
            .is_some_and(|b| *b != b'=' && *b != b',' && !b.is_ascii_whitespace())
        {
            i += 1;
        }
        let key = input.get(key_start..i).unwrap_or("").trim();
        skip_delims(bytes, &mut i, false);
        if bytes.get(i) != Some(&b'=') {
            while bytes.get(i).is_some_and(|&b| b != b',') {
                i += 1;
            }
            continue;
        }
        i += 1;
        skip_delims(bytes, &mut i, false);
        let val = if bytes.get(i) == Some(&b'"') {
            read_quoted_auth_value(input, &mut i)
        } else {
            let val_start = i;
            while bytes
                .get(i)
                .is_some_and(|b| *b != b',' && !b.is_ascii_whitespace())
            {
                i += 1;
            }
            input.get(val_start..i).unwrap_or("").to_owned()
        };
        if !key.is_empty() && !val.is_empty() {
            out.push((key.to_owned(), val));
        }
    }
    out
}
