//! MCP Streamable HTTP OAuth 2.1 token persistence, RFC 8707 resource-bound token resolution,
//! and per-server mutex-guarded single-flight token refresh (`D2-5`, `A-001`).

use std::collections::HashMap;
use std::sync::{Arc, LazyLock, Mutex};

use bistre_crypto::LocalSecretVault;
use bistre_protocol::{BistreResult, lock_or_recover};
use serde::Deserialize;
use tokio::sync::Mutex as AsyncMutex;

use super::mcp_vault::default_bearer_type;
pub use super::mcp_vault::{
    OAuthTokenSet, delete_oauth_tokens, load_oauth_tokens, save_oauth_tokens,
};
use super::oauth_discovery::{MAX_OAUTH_HTTP_BYTES, oauth_err, validate_oauth_endpoint};
pub use super::oauth_discovery::{
    WwwAuthenticateHint, canonical_resource_uri, parse_www_authenticate,
};
use crate::mcp::{McpHttpTransport, McpServerConfig, bearer_vault_key};

/// Maximum number of per-server OAuth refresh locks retained at once.
const MAX_OAUTH_REFRESH_LOCKS: usize = 64;
/// Default safety skew before access-token expiry triggers refresh (`60 s`).
pub const OAUTH_EXPIRY_SKEW_MS: i64 = 60_000;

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

enum RefreshMode<'a> {
    Normal,
    Force(Option<&'a str>),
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
    get_oauth_access_token_inner(
        transport,
        vault,
        server_id,
        server_url,
        now_unix_ms,
        RefreshMode::Normal,
    )
    .await
}

/// Forces a single-flight OAuth 2.1 access token refresh after an HTTP `401 Unauthorized` response
/// (`R2-E8`). If another task already rotated the stored token past `rejected_bearer` (or past the
/// token observed before acquiring the refresh lock when `rejected_bearer` is `None`), returns the
/// newer token without consuming the refresh token twice.
pub(crate) async fn force_refresh_oauth_access_token(
    transport: &McpHttpTransport,
    vault: &LocalSecretVault,
    server_id: &str,
    server_url: &str,
    rejected_bearer: Option<&str>,
    now_unix_ms: i64,
) -> BistreResult<Option<String>> {
    get_oauth_access_token_inner(
        transport,
        vault,
        server_id,
        server_url,
        now_unix_ms,
        RefreshMode::Force(rejected_bearer.filter(|s| !s.is_empty())),
    )
    .await
}

async fn get_oauth_access_token_inner(
    transport: &McpHttpTransport,
    vault: &LocalSecretVault,
    server_id: &str,
    server_url: &str,
    now_unix_ms: i64,
    mode: RefreshMode<'_>,
) -> BistreResult<Option<String>> {
    let canonical = canonical_resource_uri(server_url)?;
    let Some(tokens) = load_oauth_tokens(vault, server_id)? else {
        return Ok(None);
    };
    if tokens.resource != canonical {
        return Err(oauth_err("mcp_oauth_resource_mismatch"));
    }
    let expected_rejected: Option<String> = match mode {
        RefreshMode::Normal => None,
        RefreshMode::Force(rejected) => {
            Some(rejected.map_or_else(|| tokens.access_token.clone(), str::to_owned))
        }
    };
    let needs_refresh = |t: &OAuthTokenSet| {
        t.is_expired(now_unix_ms, OAUTH_EXPIRY_SKEW_MS)
            || expected_rejected
                .as_deref()
                .is_some_and(|rejected| t.access_token == rejected)
    };
    if !needs_refresh(&tokens) {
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
    if !needs_refresh(&current) {
        return Ok(Some(current.access_token));
    }
    let Some(ref refresh_tok) = current.refresh_token else {
        return Err(oauth_err("mcp_oauth_token_expired"));
    };
    let form = vec![
        ("grant_type".to_owned(), "refresh_token".to_owned()),
        ("refresh_token".to_owned(), refresh_tok.clone()),
        ("client_id".to_owned(), current.client_id.clone()),
        ("resource".to_owned(), current.resource.clone()),
    ];
    let allow_loopback = crate::net::is_loopback_url(&current.resource);
    drop(validate_oauth_endpoint(
        &current.token_endpoint,
        allow_loopback,
    )?);
    let (status, body) = transport
        .post_form_strict(
            &current.token_endpoint,
            &form,
            MAX_OAUTH_HTTP_BYTES,
            allow_loopback,
        )
        .await?;
    if !status.is_success() {
        return Err(oauth_err(&format!(
            "mcp_oauth_refresh_http_{}",
            status.as_u16()
        )));
    }
    let binding = TokenBinding {
        resource: &current.resource,
        issuer: &current.issuer,
        token_endpoint: &current.token_endpoint,
        client_id: &current.client_id,
    };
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
