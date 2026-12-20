//! 2026 MCP Streamable HTTP OAuth 2.1 authorization flow (`D2-5`, `A-001`):
//! PKCE `S256`, RFC 8707 resource binding, RFC 9207 `iss` mix-up validation, `127.0.0.1:0`
//! loopback callback listener, `LocalSecretVault` token persistence, and per-server mutex-guarded
//! single-flight token refresh.

use std::collections::HashMap;
use std::fmt;
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;

use base64::Engine as _;
use bistre_crypto::LocalSecretVault;
use bistre_protocol::{BistreResult, lock_or_recover};
use reqwest::Url;
use serde::Deserialize;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::sync::Mutex as AsyncMutex;

use super::mcp_vault::default_bearer_type;
pub use super::mcp_vault::{
    OAuthTokenSet, delete_oauth_tokens, load_oauth_tokens, save_oauth_tokens,
};
pub use super::oauth_discovery::{
    AuthorizationServerMetadata, DEFAULT_CIMD_CLIENT_ID, ProtectedResourceMetadata,
    WwwAuthenticateHint, authorization_server_metadata_urls, build_cimd_document,
    canonical_resource_uri, discover_authorization_server, discover_protected_resource,
    parse_www_authenticate, protected_resource_metadata_urls, resolve_client_id,
    validate_cimd_client_id,
};
use super::oauth_discovery::{
    MAX_OAUTH_HTTP_BYTES, oauth_err, oauth_invalid, validate_oauth_endpoint,
};
use crate::mcp::{McpHttpTransport, McpServerConfig, bearer_vault_key};

/// Maximum loopback HTTP callback request size (`16 KiB`).
const MAX_CALLBACK_REQ_BYTES: usize = 16 * 1024;
/// Maximum number of per-server OAuth refresh locks retained at once.
const MAX_OAUTH_REFRESH_LOCKS: usize = 64;
/// Default safety skew before access-token expiry triggers refresh (`60 s`).
pub const OAUTH_EXPIRY_SKEW_MS: i64 = 60_000;
/// Maximum authorization code length accepted on loopback callback.
const MAX_AUTH_CODE_BYTES: usize = 4096;

static OAUTH_REFRESH_LOCKS: LazyLock<Mutex<HashMap<String, Arc<AsyncMutex<()>>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

fn refresh_lock_for(server_id: &str) -> Arc<AsyncMutex<()>> {
    let mut map = lock_or_recover(&OAUTH_REFRESH_LOCKS, "mcp_oauth_refresh_locks");
    if let Some(lock) = map.get(server_id) {
        return Arc::clone(lock);
    }
    if map.len() >= MAX_OAUTH_REFRESH_LOCKS {
        map.retain(|_, lock| Arc::strong_count(lock) > 1);
    }
    let lock = Arc::new(AsyncMutex::new(()));
    map.insert(server_id.to_owned(), Arc::clone(&lock));
    lock
}

/// PKCE `S256` verifier + challenge generated from 32 OS CSPRNG bytes (`getrandom`).
#[derive(Clone, PartialEq, Eq)]
pub struct PkceChallenge {
    pub verifier: String,
    pub challenge: String,
    pub method: &'static str,
}

impl fmt::Debug for PkceChallenge {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("PkceChallenge")
            .field("verifier", &"[REDACTED]")
            .field("challenge", &self.challenge)
            .field("method", &self.method)
            .finish()
    }
}

/// Active OAuth 2.1 authorization request state held until the loopback callback completes.
#[derive(Clone, PartialEq, Eq)]
pub struct PendingOAuthFlow {
    pub server_id: String,
    pub resource: String,
    pub expected_issuer: String,
    pub issuer_required: bool,
    pub token_endpoint: String,
    pub client_id: String,
    pub redirect_uri: String,
    pub state: String,
    pub pkce_verifier: String,
}

impl fmt::Debug for PendingOAuthFlow {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("PendingOAuthFlow")
            .field("server_id", &self.server_id)
            .field("resource", &self.resource)
            .field("expected_issuer", &self.expected_issuer)
            .field("issuer_required", &self.issuer_required)
            .field("token_endpoint", &self.token_endpoint)
            .field("client_id", &self.client_id)
            .field("redirect_uri", &self.redirect_uri)
            .field("state", &"[REDACTED]")
            .field("pkce_verifier", &"[REDACTED]")
            .finish()
    }
}

fn random_base64url_32() -> BistreResult<String> {
    let key = bistre_crypto::VaultKey::generate()?;
    Ok(base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(key.as_bytes()))
}

fn sha256_bytes(input: &[u8]) -> BistreResult<[u8; 32]> {
    let hex_str = bistre_crypto::sha256_hex(input);
    if hex_str.len() != 64 {
        return Err(oauth_err("mcp_oauth_sha256"));
    }
    let mut out = [0_u8; 32];
    for (i, slot) in out.iter_mut().enumerate() {
        let pair = hex_str.get(i * 2..i * 2 + 2).unwrap_or("");
        *slot = u8::from_str_radix(pair, 16).map_err(|_| oauth_err("mcp_oauth_hex"))?;
    }
    Ok(out)
}

/// Generates a fresh PKCE `S256` verifier (32 CSPRNG bytes -> 43 base64url chars) and challenge.
pub fn generate_pkce_s256() -> BistreResult<PkceChallenge> {
    let verifier = random_base64url_32()?;
    let digest = sha256_bytes(verifier.as_bytes())?;
    let challenge = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(digest);
    Ok(PkceChallenge {
        verifier,
        challenge,
        method: "S256",
    })
}

/// Starts an OAuth 2.1 PKCE `S256` + RFC 8707 + RFC 9207 authorization request and returns
/// `(authorization_url, pending_flow)`.
pub fn start_authorization_flow(
    server_id: &str,
    server_url: &str,
    as_meta: &AuthorizationServerMetadata,
    client_id: &str,
    redirect_uri: &str,
    scope: Option<&str>,
) -> BistreResult<(String, PendingOAuthFlow)> {
    let resource = canonical_resource_uri(server_url)?;
    let allow_loopback = crate::net::is_loopback_url(&resource);
    validate_loopback_redirect_uri(redirect_uri)?;
    let pkce = generate_pkce_s256()?;
    let state = random_base64url_32()?;
    let mut auth_url = validate_oauth_endpoint(&as_meta.authorization_endpoint, allow_loopback)?;
    drop(validate_oauth_endpoint(
        &as_meta.token_endpoint,
        allow_loopback,
    )?);
    {
        let mut q = auth_url.query_pairs_mut();
        q.append_pair("response_type", "code");
        q.append_pair("client_id", client_id.trim());
        q.append_pair("redirect_uri", redirect_uri.trim());
        q.append_pair("code_challenge", &pkce.challenge);
        q.append_pair("code_challenge_method", pkce.method);
        q.append_pair("state", &state);
        q.append_pair("resource", &resource);
        if let Some(sc) = scope.map(str::trim).filter(|s| !s.is_empty()) {
            q.append_pair("scope", sc);
        }
    }
    let flow = PendingOAuthFlow {
        server_id: server_id.to_owned(),
        resource,
        expected_issuer: as_meta.issuer.clone(),
        issuer_required: as_meta.authorization_response_iss_parameter_supported,
        token_endpoint: as_meta.token_endpoint.clone(),
        client_id: client_id.trim().to_owned(),
        redirect_uri: redirect_uri.trim().to_owned(),
        state,
        pkce_verifier: pkce.verifier,
    };
    Ok((auth_url.to_string(), flow))
}

fn validate_loopback_redirect_uri(uri: &str) -> BistreResult<()> {
    let parsed = Url::parse(uri.trim()).map_err(|_| oauth_invalid("mcp_oauth_redirect_uri"))?;
    if parsed.scheme() == "http"
        && parsed.host_str() == Some("127.0.0.1")
        && parsed.port().is_some()
    {
        return Ok(());
    }
    Err(oauth_invalid("mcp_oauth_redirect_must_be_loopback"))
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0_u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

/// Validates an OAuth 2.1 authorization callback query against `flow`: enforces cryptographic
/// `state` equality and RFC 9207 `iss` issuer identification to prevent AS mix-up attacks.
pub fn validate_authorization_callback(
    flow: &PendingOAuthFlow,
    query_pairs: &[(String, String)],
) -> BistreResult<String> {
    let find = |k: &str| {
        query_pairs
            .iter()
            .find(|(key, _)| key == k)
            .map(|(_, v)| v.as_str())
    };
    if let Some(err) = find("error") {
        let clean = crate::finish::sanitize_reason(err);
        return Err(oauth_err(&format!("mcp_oauth_denied;reason={clean}")));
    }
    let Some(got_state) = find("state") else {
        return Err(oauth_err("mcp_oauth_missing_state"));
    };
    if !constant_time_eq(got_state.as_bytes(), flow.state.as_bytes()) {
        return Err(oauth_err("mcp_oauth_state_mismatch"));
    }
    match find("iss") {
        Some(got_iss) if got_iss != flow.expected_issuer => {
            return Err(oauth_err("mcp_oauth_issuer_mismatch"));
        }
        None if flow.issuer_required => {
            return Err(oauth_err("mcp_oauth_missing_issuer"));
        }
        _ => {}
    }
    let Some(code) = find("code").filter(|c| !c.is_empty() && c.len() <= MAX_AUTH_CODE_BYTES)
    else {
        return Err(oauth_err("mcp_oauth_missing_code"));
    };
    Ok(code.to_owned())
}

/// Binds an ephemeral OAuth loopback callback listener strictly to `127.0.0.1:0` (`A-001`).
pub async fn bind_loopback_oauth_callback() -> BistreResult<(TcpListener, String)> {
    let listener = TcpListener::bind("127.0.0.1:0")
        .await
        .map_err(|_| oauth_err("mcp_oauth_callback_bind"))?;
    let addr = listener
        .local_addr()
        .map_err(|_| oauth_err("mcp_oauth_callback_bind"))?;
    Ok((
        listener,
        format!("http://127.0.0.1:{}/oauth/callback", addr.port()),
    ))
}

/// Waits for one OAuth callback hit on `listener` within `timeout`, validates `state` + RFC 9207
/// `iss`, replies with a plain text receipt, and returns the verified authorization `code`.
pub async fn await_loopback_oauth_callback(
    listener: TcpListener,
    flow: &PendingOAuthFlow,
    timeout: Duration,
) -> BistreResult<String> {
    let (mut sock, _) = tokio::time::timeout(timeout, listener.accept())
        .await
        .map_err(|_| oauth_err("mcp_oauth_callback_timeout"))?
        .map_err(|_| oauth_err("mcp_oauth_callback_accept"))?;
    let mut buf = vec![0_u8; MAX_CALLBACK_REQ_BYTES];
    let n = tokio::time::timeout(Duration::from_secs(5), sock.read(&mut buf))
        .await
        .map_err(|_| oauth_err("mcp_oauth_callback_read"))?
        .map_err(|_| oauth_err("mcp_oauth_callback_read"))?;
    let head = String::from_utf8_lossy(buf.get(..n).unwrap_or(&[]));
    let target = head
        .lines()
        .next()
        .and_then(|l| l.split_whitespace().nth(1))
        .unwrap_or("/");
    let url = Url::parse(&format!("http://127.0.0.1{target}"))
        .map_err(|_| oauth_err("mcp_oauth_callback_url"))?;
    let pairs: Vec<(String, String)> = url
        .query_pairs()
        .map(|(k, v)| (k.into_owned(), v.into_owned()))
        .collect();
    let result = validate_authorization_callback(flow, &pairs);
    let (status, body) = if result.is_ok() {
        (
            "200 OK",
            "Authorization complete. You may close this window.",
        )
    } else {
        ("400 Bad Request", "Authorization verification failed.")
    };
    let reply = format!(
        "HTTP/1.1 {status}\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    if let Err(err) = sock.write_all(reply.as_bytes()).await {
        tracing::debug!(%err, "oauth callback reply write failed");
    }
    result
}

async fn post_oauth_form(
    transport: &McpHttpTransport,
    binding: &TokenBinding<'_>,
    form: &[(String, String)],
    err_prefix: &str,
) -> BistreResult<Vec<u8>> {
    let endpoint = binding.token_endpoint;
    let allow_loopback = crate::net::is_loopback_url(binding.resource);
    drop(validate_oauth_endpoint(endpoint, allow_loopback)?);
    let (status, body) = transport
        .post_form_strict(endpoint, form, MAX_OAUTH_HTTP_BYTES, allow_loopback)
        .await?;
    if !status.is_success() {
        return Err(oauth_err(&format!("{err_prefix}_{}", status.as_u16())));
    }
    Ok(body)
}

/// Exchanges a verified authorization `code` for an RFC 8707 resource-bound [`OAuthTokenSet`].
pub async fn exchange_authorization_code(
    transport: &McpHttpTransport,
    flow: &PendingOAuthFlow,
    code: &str,
    now_unix_ms: i64,
) -> BistreResult<OAuthTokenSet> {
    let binding = TokenBinding {
        resource: &flow.resource,
        issuer: &flow.expected_issuer,
        token_endpoint: &flow.token_endpoint,
        client_id: &flow.client_id,
    };
    let form = vec![
        ("grant_type".to_owned(), "authorization_code".to_owned()),
        ("code".to_owned(), code.to_owned()),
        ("redirect_uri".to_owned(), flow.redirect_uri.clone()),
        ("client_id".to_owned(), flow.client_id.clone()),
        ("code_verifier".to_owned(), flow.pkce_verifier.clone()),
        ("resource".to_owned(), flow.resource.clone()),
    ];
    let body = post_oauth_form(transport, &binding, &form, "mcp_oauth_token_http").await?;
    parse_token_response(&body, &binding, None, now_unix_ms)
}

struct TokenBinding<'a> {
    resource: &'a str,
    issuer: &'a str,
    token_endpoint: &'a str,
    client_id: &'a str,
}

#[derive(Deserialize)]
struct WireTokenResponse {
    access_token: String,
    #[serde(default)]
    refresh_token: Option<String>,
    #[serde(default)]
    token_type: Option<String>,
    #[serde(default)]
    expires_in: Option<u64>,
    #[serde(default)]
    scope: Option<String>,
}

fn parse_token_response(
    body: &[u8],
    binding: &TokenBinding<'_>,
    fallback_refresh: Option<&str>,
    now_unix_ms: i64,
) -> BistreResult<OAuthTokenSet> {
    let wire: WireTokenResponse =
        serde_json::from_slice(body).map_err(|_| oauth_err("mcp_oauth_token_json"))?;
    let access = wire.access_token.trim().to_owned();
    if access.is_empty() || access.len() > crate::mcp::MAX_MCP_TOKEN_BYTES {
        return Err(oauth_err("mcp_oauth_token_empty"));
    }
    let expires_at_unix_ms = wire.expires_in.map(|secs| {
        let ms = i64::try_from(secs.saturating_mul(1000)).unwrap_or(i64::MAX);
        now_unix_ms.saturating_add(ms)
    });
    let refresh = wire
        .refresh_token
        .map(|r| r.trim().to_owned())
        .filter(|r| !r.is_empty())
        .or_else(|| fallback_refresh.map(str::to_owned));
    Ok(OAuthTokenSet {
        access_token: access,
        refresh_token: refresh,
        token_type: wire
            .token_type
            .filter(|t| !t.trim().is_empty())
            .unwrap_or_else(default_bearer_type),
        expires_at_unix_ms,
        scope: wire.scope,
        resource: binding.resource.to_owned(),
        issuer: binding.issuer.to_owned(),
        token_endpoint: binding.token_endpoint.to_owned(),
        client_id: binding.client_id.to_owned(),
    })
}

/// Returns a valid resource-bound OAuth 2.1 access token for `server_id`, refreshing through a
/// per-server `tokio::sync::Mutex` so concurrent callers never race a rotating refresh token (`A-001`).
pub async fn get_valid_oauth_access_token(
    transport: &McpHttpTransport,
    vault: &LocalSecretVault,
    server_id: &str,
    server_url: &str,
    now_unix_ms: i64,
) -> BistreResult<Option<String>> {
    let canonical = canonical_resource_uri(server_url)?;
    let Some(tokens) = load_oauth_tokens(vault, server_id)? else {
        return Ok(None);
    };
    if tokens.resource != canonical {
        return Err(oauth_err("mcp_oauth_resource_mismatch"));
    }
    if !tokens.is_expired(now_unix_ms, OAUTH_EXPIRY_SKEW_MS) {
        return Ok(Some(tokens.access_token));
    }
    let lock = refresh_lock_for(server_id);
    let _guard = lock.lock().await;
    let Some(current) = load_oauth_tokens(vault, server_id)? else {
        return Ok(None);
    };
    if current.resource != canonical {
        return Err(oauth_err("mcp_oauth_resource_mismatch"));
    }
    if !current.is_expired(now_unix_ms, OAUTH_EXPIRY_SKEW_MS) {
        return Ok(Some(current.access_token));
    }
    let Some(ref refresh_tok) = current.refresh_token else {
        return Err(oauth_err("mcp_oauth_token_expired"));
    };
    let binding = TokenBinding {
        resource: &current.resource,
        issuer: &current.issuer,
        token_endpoint: &current.token_endpoint,
        client_id: &current.client_id,
    };
    let form = vec![
        ("grant_type".to_owned(), "refresh_token".to_owned()),
        ("refresh_token".to_owned(), refresh_tok.clone()),
        ("client_id".to_owned(), current.client_id.clone()),
        ("resource".to_owned(), current.resource.clone()),
    ];
    let body = post_oauth_form(transport, &binding, &form, "mcp_oauth_refresh_http").await?;
    let refreshed = parse_token_response(&body, &binding, Some(refresh_tok), now_unix_ms)?;
    save_oauth_tokens(vault, server_id, &refreshed)?;
    crate::mcp_era::bump_auth_epoch(server_id);
    Ok(Some(refreshed.access_token))
}

/// Resolves an MCP HTTP server's effective Bearer credential from `LocalSecretVault`: explicit
/// static bearer token first, else valid (auto-refreshed) OAuth 2.1 access token.
pub(crate) async fn resolve_mcp_http_auth(
    transport: &McpHttpTransport,
    vault: &LocalSecretVault,
    server: &McpServerConfig,
) -> BistreResult<Option<String>> {
    match vault.get(&bearer_vault_key(&server.id)) {
        Ok(Some(bytes)) => match String::from_utf8(bytes.to_vec()) {
            Ok(s) if !s.trim().is_empty() => return Ok(Some(s)),
            Ok(_) => {}
            Err(err) => tracing::warn!(%err, server = %server.id, "mcp bearer utf8 decode failed"),
        },
        Ok(None) => {}
        Err(err) => tracing::warn!(
            key = err.key.as_key(),
            server = %server.id,
            "mcp bearer lookup failed"
        ),
    }
    if server.transport.eq_ignore_ascii_case("stdio") || server.url.trim().is_empty() {
        return Ok(None);
    }
    get_valid_oauth_access_token(
        transport,
        vault,
        &server.id,
        &server.url,
        crate::engine_runs::utc_now_unix_ms(),
    )
    .await
}

#[cfg(test)]
#[path = "oauth_tests.rs"]
mod tests;
