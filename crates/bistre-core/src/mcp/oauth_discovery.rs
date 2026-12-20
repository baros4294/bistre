//! 2026 MCP OAuth 2.1 metadata discovery (`D2-5`, `A-001`):
//! - RFC 9728 Protected Resource Metadata (`WWW-Authenticate` + `.well-known`)
//! - RFC 8414 / OIDC Authorization Server Metadata (exact issuer check + mandatory PKCE `S256`)
//! - RFC 8707 canonical Resource Indicator normalization
//! - Client ID Metadata Documents (`CIMD`) URL validation, JSON builder, and priority selection

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use reqwest::Url;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::mcp::McpHttpTransport;

/// Default Bistre `CIMD` (`Client ID Metadata Document`) URL for public MCP servers.
pub const DEFAULT_CIMD_CLIENT_ID: &str = "https://bistre.app/oauth/client-metadata.json";
/// Maximum metadata or token JSON payload read during OAuth 2.1 exchanges (`256 KiB`).
pub(crate) const MAX_OAUTH_HTTP_BYTES: usize = 256 * 1024;

pub(super) fn oauth_err(detail: &str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, detail)
}

pub(super) fn oauth_invalid(detail: &str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, detail)
}

pub(super) fn oauth_blocked(detail: &str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::NetworkDestinationBlocked, detail)
}

async fn fetch_discovery_json<T: serde::de::DeserializeOwned>(
    transport: &McpHttpTransport,
    candidates: &[String],
    allow_loopback: bool,
    err_prefix: &str,
) -> BistreResult<T> {
    let mut last_err = oauth_err(&format!("{err_prefix}_not_found"));
    for candidate in candidates {
        match transport
            .get_json_strict(candidate, MAX_OAUTH_HTTP_BYTES, allow_loopback)
            .await
        {
            Ok((status, body)) if status.is_success() => {
                return serde_json::from_slice(&body)
                    .map_err(|_| oauth_err(&format!("{err_prefix}_invalid_json")));
            }
            Ok((status, _)) => {
                last_err = oauth_err(&format!("{err_prefix}_http_{}", status.as_u16()));
            }
            Err(err) if err.key == DiagnosticKey::NetworkDestinationBlocked => return Err(err),
            Err(err) => last_err = err,
        }
    }
    Err(last_err)
}

/// Parsed RFC 9728 `WWW-Authenticate: Bearer` challenge hints.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct WwwAuthenticateHint {
    pub resource_metadata: Option<String>,
    pub scope: Option<String>,
}

/// RFC 9728 Protected Resource Metadata document.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProtectedResourceMetadata {
    pub resource: String,
    #[serde(default)]
    pub authorization_servers: Vec<String>,
    #[serde(default)]
    pub scopes_supported: Vec<String>,
    #[serde(default)]
    pub bearer_methods_supported: Vec<String>,
}

/// RFC 8414 / OIDC Authorization Server Metadata document (including RFC 9207 & `CIMD` flags).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AuthorizationServerMetadata {
    pub issuer: String,
    pub authorization_endpoint: String,
    pub token_endpoint: String,
    #[serde(default)]
    pub registration_endpoint: Option<String>,
    #[serde(default)]
    pub code_challenge_methods_supported: Vec<String>,
    #[serde(default)]
    pub authorization_response_iss_parameter_supported: bool,
    #[serde(default)]
    pub client_id_metadata_document_supported: bool,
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

/// Candidate RFC 9728 Protected Resource Metadata URLs in priority order: explicit
/// `WWW-Authenticate` `resource_metadata`, path-scoped `.well-known`, then root `.well-known`.
pub fn protected_resource_metadata_urls(
    server_url: &str,
    www_authenticate: Option<&str>,
) -> BistreResult<Vec<String>> {
    let canonical = canonical_resource_uri(server_url)?;
    let allow_loopback = crate::net::is_loopback_url(&canonical);
    let parsed = Url::parse(&canonical).map_err(|_| oauth_invalid("mcp_oauth_resource_url"))?;
    let mut urls = Vec::new();
    if let Some(header) = www_authenticate
        && let Some(meta_url) = parse_www_authenticate(header).resource_metadata
    {
        drop(validate_oauth_endpoint(&meta_url, allow_loopback)?);
        urls.push(meta_url);
    }
    let origin = parsed.origin().ascii_serialization();
    let path = parsed.path().trim_matches('/');
    if !path.is_empty() {
        urls.push(format!(
            "{origin}/.well-known/oauth-protected-resource/{path}"
        ));
    }
    urls.push(format!("{origin}/.well-known/oauth-protected-resource"));
    Ok(urls)
}

/// Discovers RFC 9728 Protected Resource Metadata through `McpHttpTransport` (`PublicWebTransport`
/// for remote servers) and verifies resource URI binding.
pub async fn discover_protected_resource(
    transport: &McpHttpTransport,
    server_url: &str,
    www_authenticate: Option<&str>,
) -> BistreResult<ProtectedResourceMetadata> {
    let expected_resource = canonical_resource_uri(server_url)?;
    let allow_loopback = crate::net::is_loopback_url(&expected_resource);
    let candidates = protected_resource_metadata_urls(server_url, www_authenticate)?;
    let meta: ProtectedResourceMetadata =
        fetch_discovery_json(transport, &candidates, allow_loopback, "mcp_oauth_prm").await?;
    if canonical_resource_uri(&meta.resource)? != expected_resource {
        return Err(oauth_err("mcp_oauth_prm_resource_mismatch"));
    }
    if meta.authorization_servers.is_empty() {
        return Err(oauth_err("mcp_oauth_prm_no_as"));
    }
    for auth_server in &meta.authorization_servers {
        drop(validate_oauth_endpoint(auth_server, allow_loopback)?);
    }
    Ok(meta)
}

/// Candidate RFC 8414 / OIDC Authorization Server Metadata URLs for `issuer`.
pub fn authorization_server_metadata_urls(issuer: &str) -> BistreResult<Vec<String>> {
    let parsed = Url::parse(issuer.trim()).map_err(|_| oauth_invalid("mcp_oauth_issuer_url"))?;
    let origin = parsed.origin().ascii_serialization();
    let path = parsed.path().trim_matches('/');
    if path.is_empty() {
        Ok(vec![
            format!("{origin}/.well-known/oauth-authorization-server"),
            format!("{origin}/.well-known/openid-configuration"),
        ])
    } else {
        Ok(vec![
            format!("{origin}/.well-known/oauth-authorization-server/{path}"),
            format!("{origin}/.well-known/openid-configuration/{path}"),
            format!("{origin}/{path}/.well-known/openid-configuration"),
        ])
    }
}

/// Discovers Authorization Server Metadata via `McpHttpTransport` (`PublicWebTransport` for remote
/// issuers), enforcing exact `issuer` equality and mandatory PKCE `S256` support.
pub async fn discover_authorization_server(
    transport: &McpHttpTransport,
    issuer: &str,
    allow_loopback: bool,
) -> BistreResult<AuthorizationServerMetadata> {
    drop(validate_oauth_endpoint(issuer, allow_loopback)?);
    let expected_issuer = issuer.trim().trim_end_matches('/');
    let candidates = authorization_server_metadata_urls(issuer)?;
    let meta: AuthorizationServerMetadata =
        fetch_discovery_json(transport, &candidates, allow_loopback, "mcp_oauth_as").await?;
    if meta.issuer.trim_end_matches('/') != expected_issuer {
        return Err(oauth_err("mcp_oauth_as_issuer_mismatch"));
    }
    if !meta
        .code_challenge_methods_supported
        .iter()
        .any(|m| m == "S256")
    {
        return Err(oauth_err("mcp_oauth_pkce_s256_required"));
    }
    for endpoint in [&meta.authorization_endpoint, &meta.token_endpoint] {
        drop(validate_oauth_endpoint(endpoint, allow_loopback)?);
    }
    Ok(meta)
}

pub(super) fn validate_oauth_endpoint(raw: &str, allow_loopback: bool) -> BistreResult<Url> {
    let parsed = Url::parse(raw.trim()).map_err(|_| oauth_invalid("mcp_oauth_endpoint_url"))?;
    if crate::net::is_loopback_url(parsed.as_str()) {
        return allow_loopback
            .then_some(parsed)
            .ok_or_else(|| oauth_blocked("mcp_oauth_loopback_blocked"));
    }
    if parsed.scheme() != "https" {
        return Err(oauth_blocked("mcp_oauth_requires_https"));
    }
    crate::ssrf::validate_public_url(parsed.as_str())
}

/// Validates a Client ID Metadata Document (`CIMD`) URL per the 2026 MCP OAuth spec:
/// `https://` scheme, public host, non-empty clean path (no `.`/`..`), no query/fragment/userinfo.
pub fn validate_cimd_client_id(raw: &str) -> BistreResult<Url> {
    let trimmed = raw.trim();
    let raw_after_scheme = trimmed.split_once("://").map_or("", |(_, rest)| rest);
    let raw_path = raw_after_scheme
        .split_once('/')
        .map_or("", |(_, tail)| tail)
        .split(['?', '#'])
        .next()
        .unwrap_or("");
    let raw_has_dot_seg = raw_path.split('/').any(|seg| seg == "." || seg == "..");
    let parsed = crate::ssrf::validate_public_url(trimmed)?;
    if parsed.scheme() != "https" {
        return Err(oauth_invalid("mcp_oauth_cimd_requires_https"));
    }
    let path = parsed.path();
    let has_dot_seg = raw_has_dot_seg || path.split('/').any(|seg| seg == "." || seg == "..");
    if path.is_empty()
        || path == "/"
        || has_dot_seg
        || parsed.query().is_some()
        || parsed.fragment().is_some()
    {
        return Err(oauth_invalid("mcp_oauth_cimd_invalid_path"));
    }
    Ok(parsed)
}

/// Builds a compliant `CIMD` JSON client metadata document for `client_id`.
pub fn build_cimd_document(
    client_id: &str,
    client_name: &str,
    redirect_uris: &[String],
) -> BistreResult<Value> {
    drop(validate_cimd_client_id(client_id)?);
    Ok(json!({
        "client_id": client_id.trim(),
        "client_name": client_name.trim(),
        "redirect_uris": redirect_uris,
        "grant_types": ["authorization_code", "refresh_token"],
        "response_types": ["code"],
        "token_endpoint_auth_method": "none"
    }))
}

/// Selects the OAuth `client_id` in MCP priority order: pre-registered -> validated `CIMD` (when
/// supported by the authorization server) -> fail closed.
pub fn resolve_client_id(
    as_meta: &AuthorizationServerMetadata,
    pre_registered: Option<&str>,
    cimd_url: Option<&str>,
) -> BistreResult<String> {
    if let Some(id) = pre_registered.map(str::trim).filter(|s| !s.is_empty()) {
        return Ok(id.to_owned());
    }
    if as_meta.client_id_metadata_document_supported {
        let candidate = cimd_url.unwrap_or(DEFAULT_CIMD_CLIENT_ID);
        return Ok(validate_cimd_client_id(candidate)?.to_string());
    }
    Err(oauth_err("mcp_oauth_client_registration_required"))
}
