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
