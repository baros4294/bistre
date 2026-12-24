//! Tests for MCP OAuth 2.1 `WWW-Authenticate` header parsing, RFC 8707 canonical resource
//! normalization, vault storage, and per-server mutex-guarded single-flight token refresh.

use std::sync::Arc;

use bistre_crypto::{LocalSecretVault, VaultKey};
use serde_json::json;
use tempfile::tempdir;

use super::*;
use crate::test_support::{MockServer, Scripted};

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn www_authenticate_parser_and_rfc9728_urls_match_spec() -> TestResult {
    let hint = parse_www_authenticate(
        r#"Bearer realm="mcp", resource_metadata="https://api.example.com/.well-known/custom", scope="mcp:read mcp:write""#,
    );
    assert_eq!(
        hint.resource_metadata.as_deref(),
        Some("https://api.example.com/.well-known/custom")
    );
    assert_eq!(hint.scope.as_deref(), Some("mcp:read mcp:write"));

    assert_eq!(
        canonical_resource_uri("https://API.EXAMPLE.COM:443/v1/mcp#frag")?,
        "https://api.example.com/v1/mcp"
    );
    Ok(())
}

#[tokio::test]
async fn concurrent_expired_oauth_refresh_is_serialized_by_per_server_mutex() -> TestResult {
    let dir = tempdir()?;
    let vault = Arc::new(LocalSecretVault::open(
        dir.path(),
        Some(VaultKey::generate()?),
    )?);
    let mock = MockServer::start(vec![Scripted::json(
        200,
        &json!({
            "access_token": "tok-refreshed",
            "refresh_token": "ref-2",
            "token_type": "Bearer",
            "expires_in": 3600
        }),
    )])
    .await?;

    let server_url = format!("{}/mcp", mock.base());
    let initial = OAuthTokenSet {
        access_token: "tok-expired".to_owned(),
        refresh_token: Some("ref-1".to_owned()),
        token_type: "Bearer".to_owned(),
        expires_at_unix_ms: Some(10_000),
        scope: Some("tools".to_owned()),
        resource: server_url.clone(),
        issuer: mock.base().to_owned(),
        token_endpoint: format!("{}/token", mock.base()),
        client_id: "https://client.example.test/oauth/client-metadata.json".to_owned(),
    };
    save_oauth_tokens(&vault, "oauth-mutex-srv", &initial)?;

    let transport = McpHttpTransport::new();
    let (t1, t2) = tokio::join!(
        get_valid_oauth_access_token(&transport, &vault, "oauth-mutex-srv", &server_url, 100_000),
        get_valid_oauth_access_token(&transport, &vault, "oauth-mutex-srv", &server_url, 100_000),
    );
    assert_eq!(t1?.as_deref(), Some("tok-refreshed"));
    assert_eq!(t2?.as_deref(), Some("tok-refreshed"));

    // Cross-resource token replay is rejected fail-closed (RFC 8707).
    let wrong = get_valid_oauth_access_token(
        &transport,
        &vault,
        "oauth-mutex-srv",
        "https://other.example.com/mcp",
        100_000,
    )
    .await;
    assert_eq!(
        wrong.err().and_then(|e| e.detail_code).as_deref(),
        Some("mcp_oauth_resource_mismatch")
    );

    let seen = mock.finish().await;
    assert_eq!(
        seen.len(),
        1,
        "exactly one refresh POST across concurrent callers"
    );
    let refresh_body = String::from_utf8_lossy(&seen.first().ok_or("missing refresh")?.body);
    assert!(refresh_body.contains("grant_type=refresh_token"));
    assert!(refresh_body.contains("resource=http%3A%2F%2F127.0.0.1"));
    delete_oauth_tokens(&vault, "oauth-mutex-srv")?;
    assert!(load_oauth_tokens(&vault, "oauth-mutex-srv")?.is_none());
    Ok(())
}

#[test]
fn canonical_resource_uri_enforces_rfc8707_normalization_and_security() -> TestResult {
    assert_eq!(
        canonical_resource_uri("  https://API.EXAMPLE.COM:443/  ")?,
        "https://api.example.com"
    );
    assert_eq!(
        canonical_resource_uri("https://api.example.com/?a=1#ignored")?,
        "https://api.example.com/?a=1"
    );
    assert_eq!(
        canonical_resource_uri("http://127.0.0.1:8080/mcp#frag")?,
        "http://127.0.0.1:8080/mcp"
    );
    assert_eq!(
        canonical_resource_uri("http://api.example.com/mcp")
            .err()
            .and_then(|e| e.detail_code)
            .as_deref(),
        Some("mcp_oauth_resource_requires_https")
    );
    assert_eq!(
        canonical_resource_uri("https://user:pass@api.example.com/mcp")
            .err()
            .and_then(|e| e.detail_code)
            .as_deref(),
        Some("mcp_oauth_embedded_credentials")
    );
    assert_eq!(
        canonical_resource_uri("not a url")
            .err()
            .and_then(|e| e.detail_code)
            .as_deref(),
        Some("mcp_oauth_resource_url")
    );
    assert!(canonical_resource_uri("https://169.254.169.254/latest").is_err());
    Ok(())
}

#[test]
fn parse_www_authenticate_handles_case_unquoted_and_malformed_headers() {
    assert_eq!(
        parse_www_authenticate(r#"Basic realm="mcp""#),
        WwwAuthenticateHint::default()
    );

    let unquoted =
        parse_www_authenticate("bEaReR RESOURCE_METADATA=https://api.example.com/meta, SCOPE=read");
    assert_eq!(
        unquoted.resource_metadata.as_deref(),
        Some("https://api.example.com/meta")
    );
    assert_eq!(unquoted.scope.as_deref(), Some("read"));

    let escaped_and_dup = parse_www_authenticate(
        r#"Bearer malformed_token, scope="mcp:\"read\"", scope="ignored", resource_metadata="https://first.example.com/m", resource_metadata="https://second.example.com/m""#,
    );
    assert_eq!(escaped_and_dup.scope.as_deref(), Some(r#"mcp:"read""#));
    assert_eq!(
        escaped_and_dup.resource_metadata.as_deref(),
        Some("https://first.example.com/m")
    );
    assert_eq!(
        parse_www_authenticate("Bearer "),
        WwwAuthenticateHint::default()
    );
}

#[test]
fn parse_token_response_validates_bounds_and_applies_defaults() -> TestResult {
    let binding = OAuthTokenSet {
        access_token: String::new(),
        refresh_token: None,
        token_type: default_bearer_type(),
        expires_at_unix_ms: None,
        scope: None,
        resource: "https://api.example.com/mcp".to_owned(),
        issuer: "https://auth.example.com".to_owned(),
        token_endpoint: "https://auth.example.com/token".to_owned(),
        client_id: "https://client.example.test/oauth/client-metadata.json".to_owned(),
    };

    assert_eq!(
        parse_token_response(b"{not-json", &binding, None, 1_000)
            .err()
            .and_then(|e| e.detail_code)
            .as_deref(),
        Some("mcp_oauth_token_json")
    );
    assert_eq!(
        parse_token_response(br#"{"access_token":"   "}"#, &binding, None, 1_000)
            .err()
            .and_then(|e| e.detail_code)
            .as_deref(),
        Some("mcp_oauth_token_empty")
    );
    let oversized = format!(
        r#"{{"access_token":"{}"}}"#,
        "a".repeat(crate::mcp::MAX_MCP_TOKEN_BYTES + 1)
    );
    assert_eq!(
        parse_token_response(oversized.as_bytes(), &binding, None, 1_000)
            .err()
            .and_then(|e| e.detail_code)
            .as_deref(),
        Some("mcp_oauth_token_empty")
    );

    let parsed = parse_token_response(
        br#"{"access_token":"  tok-1  ","refresh_token":" ","token_type":" ","expires_in":120}"#,
        &binding,
        Some("fallback-ref"),
        10_000,
    )?;
    assert_eq!(parsed.access_token, "tok-1");
    assert_eq!(parsed.refresh_token.as_deref(), Some("fallback-ref"));
    assert_eq!(parsed.token_type, "Bearer");
    assert_eq!(parsed.expires_at_unix_ms, Some(130_000));
    Ok(())
}

#[tokio::test]
async fn get_valid_oauth_access_token_handles_missing_cached_expired_and_http_errors() -> TestResult
{
    let dir = tempdir()?;
    let vault = LocalSecretVault::open(dir.path(), Some(VaultKey::generate()?))?;
    let transport = McpHttpTransport::new();
    let mock = MockServer::start(vec![Scripted::json(
        401,
        &json!({"error": "invalid_grant"}),
    )])
    .await?;
    let server_url = format!("{}/mcp", mock.base());

    assert_eq!(
        get_valid_oauth_access_token(&transport, &vault, "srv-none", &server_url, 10_000).await?,
        None
    );

    let fresh = OAuthTokenSet {
        access_token: "tok-fresh".to_owned(),
        refresh_token: None,
        token_type: "Bearer".to_owned(),
        expires_at_unix_ms: Some(10_000 + OAUTH_EXPIRY_SKEW_MS + 1_000),
        scope: None,
        resource: server_url.clone(),
        issuer: mock.base().to_owned(),
        token_endpoint: format!("{}/token", mock.base()),
        client_id: "https://client.example.test/oauth/client-metadata.json".to_owned(),
    };
    save_oauth_tokens(&vault, "srv-live", &fresh)?;
    assert_eq!(
        get_valid_oauth_access_token(&transport, &vault, "srv-live", &server_url, 10_000)
            .await?
            .as_deref(),
        Some("tok-fresh")
    );

    // Within expiry skew without a refresh token fails closed.
    assert_eq!(
        get_valid_oauth_access_token(
            &transport,
            &vault,
            "srv-live",
            &server_url,
            10_000 + OAUTH_EXPIRY_SKEW_MS,
        )
        .await
        .err()
        .and_then(|e| e.detail_code)
        .as_deref(),
        Some("mcp_oauth_token_expired")
    );

    let mut expiring = fresh;
    expiring.refresh_token = Some("ref-fail".to_owned());
    expiring.expires_at_unix_ms = Some(5_000);
    save_oauth_tokens(&vault, "srv-live", &expiring)?;
    assert_eq!(
        get_valid_oauth_access_token(&transport, &vault, "srv-live", &server_url, 10_000)
            .await
            .err()
            .and_then(|e| e.detail_code)
            .as_deref(),
        Some("mcp_oauth_refresh_http_401")
    );

    assert_eq!(mock.finish().await.len(), 1);
    Ok(())
}

#[tokio::test]
async fn resolve_mcp_http_auth_prioritizes_static_bearer_and_skips_stdio() -> TestResult {
    let dir = tempdir()?;
    let vault = LocalSecretVault::open(dir.path(), Some(VaultKey::generate()?))?;
    let transport = McpHttpTransport::new();
    let server_url = "https://api.example.com/mcp";

    let mut cfg = McpServerConfig {
        id: "srv-auth".to_owned(),
        name: "Auth Server".to_owned(),
        transport: "http".to_owned(),
        command: String::new(),
        args: Vec::new(),
        url: server_url.to_owned(),
        enabled: true,
        env: std::collections::BTreeMap::new(),
        env_secret_keys: Vec::new(),
        auth_mode: "oauth".to_owned(),
    };

    let oauth = OAuthTokenSet {
        access_token: "tok-oauth".to_owned(),
        refresh_token: None,
        token_type: "Bearer".to_owned(),
        expires_at_unix_ms: None,
        scope: None,
        resource: server_url.to_owned(),
        issuer: "https://auth.example.com".to_owned(),
        token_endpoint: "https://auth.example.com/token".to_owned(),
        client_id: "https://client.example.test/oauth/client-metadata.json".to_owned(),
    };
    save_oauth_tokens(&vault, &cfg.id, &oauth)?;

    // Static Bearer token overrides OAuth token.
    vault.put(&bearer_vault_key(&cfg.id), b"static-secret")?;
    assert_eq!(
        resolve_mcp_http_auth(&transport, &vault, &cfg)
            .await?
            .as_deref(),
        Some("static-secret")
    );

    // Whitespace-only static Bearer falls back to OAuth token.
    vault.put(&bearer_vault_key(&cfg.id), b"   ")?;
    assert_eq!(
        resolve_mcp_http_auth(&transport, &vault, &cfg)
            .await?
            .as_deref(),
        Some("tok-oauth")
    );

    // stdio transport and empty URL skip OAuth lookup.
    cfg.transport = "stdio".to_owned();
    assert_eq!(resolve_mcp_http_auth(&transport, &vault, &cfg).await?, None);

    cfg.transport = "http".to_owned();
    cfg.url = "   ".to_owned();
    assert_eq!(resolve_mcp_http_auth(&transport, &vault, &cfg).await?, None);
    Ok(())
}

#[tokio::test]
async fn token_refresh_rejects_loopback_endpoint_for_non_loopback_mcp_server() -> TestResult {
    let dir = tempdir()?;
    let vault = LocalSecretVault::open(dir.path(), Some(VaultKey::generate()?))?;
    let transport = McpHttpTransport::new();
    let mock = MockServer::start(vec![Scripted::json(
        200,
        &json!({"access_token": "should-never-issue"}),
    )])
    .await?;
    let remote_server = "https://api.example.com/mcp";
    let poisoned = OAuthTokenSet {
        access_token: "expired".to_owned(),
        refresh_token: Some("ref-1".to_owned()),
        token_type: "Bearer".to_owned(),
        expires_at_unix_ms: Some(1_000),
        scope: None,
        resource: remote_server.to_owned(),
        issuer: "https://auth.example.com".to_owned(),
        token_endpoint: format!("{}/token", mock.base()),
        client_id: "https://client.example.test/oauth/client-metadata.json".to_owned(),
    };
    save_oauth_tokens(&vault, "srv-remote", &poisoned)?;

    let err = get_valid_oauth_access_token(&transport, &vault, "srv-remote", remote_server, 10_000)
        .await
        .err()
        .ok_or("expected loopback token_endpoint rejection for remote server")?;
    assert_eq!(
        err.detail_code.as_deref(),
        Some("mcp_oauth_loopback_disallowed")
    );
    assert!(mock.finish().await.is_empty());
    Ok(())
}
