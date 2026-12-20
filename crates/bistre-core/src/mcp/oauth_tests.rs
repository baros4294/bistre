//! Tests for 2026 MCP OAuth 2.1 authorization: RFC 9728 discovery, RFC 8707 resource binding,
//! RFC 9207 `iss` mix-up rejection, `CIMD` validation, PKCE `S256`, loopback `127.0.0.1:0`
//! callback, vault storage, and per-server mutex-guarded single-flight token refresh.

use std::sync::Arc;
use std::time::Duration;

use bistre_crypto::{LocalSecretVault, VaultKey};
use serde_json::{Value, json};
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

    let urls = protected_resource_metadata_urls(
        "https://API.EXAMPLE.COM:443/v1/mcp#frag",
        Some(r#"bearer resource_metadata="https://api.example.com/.well-known/prm""#),
    )?;
    assert_eq!(
        urls,
        vec![
            "https://api.example.com/.well-known/prm".to_owned(),
            "https://api.example.com/.well-known/oauth-protected-resource/v1/mcp".to_owned(),
            "https://api.example.com/.well-known/oauth-protected-resource".to_owned(),
        ]
    );
    Ok(())
}

#[test]
fn cimd_client_id_validation_and_pkce_s256_enforce_security_bounds() -> TestResult {
    assert!(validate_cimd_client_id(DEFAULT_CIMD_CLIENT_ID).is_ok());
    let doc = build_cimd_document(
        DEFAULT_CIMD_CLIENT_ID,
        "Bistre",
        &["http://127.0.0.1:41234/oauth/callback".to_owned()],
    )?;
    assert_eq!(
        doc.get("token_endpoint_auth_method")
            .and_then(Value::as_str),
        Some("none")
    );
    for bad in [
        "http://bistre.app/client.json",
        "https://bistre.app/",
        "https://bistre.app/a/../b.json",
        "https://bistre.app/client.json?x=1",
        "https://127.0.0.1/client.json",
        "https://10.0.0.1/client.json",
    ] {
        assert!(validate_cimd_client_id(bad).is_err(), "{bad} must fail");
    }

    let pkce = generate_pkce_s256()?;
    assert_eq!(pkce.method, "S256");
    assert_eq!(pkce.verifier.len(), 43);
    assert_eq!(pkce.challenge.len(), 43);
    assert_ne!(pkce.verifier, pkce.challenge);
    let debug = format!("{pkce:?}");
    assert!(!debug.contains(&pkce.verifier));
    assert!(debug.contains("[REDACTED]"));
    Ok(())
}

#[test]
fn rfc9207_callback_validation_rejects_issuer_mixup_and_state_tampering() -> TestResult {
    let as_meta = AuthorizationServerMetadata {
        issuer: "https://auth.example.com".to_owned(),
        authorization_endpoint: "https://auth.example.com/authorize".to_owned(),
        token_endpoint: "https://auth.example.com/token".to_owned(),
        registration_endpoint: None,
        code_challenge_methods_supported: vec!["S256".to_owned()],
        authorization_response_iss_parameter_supported: true,
        client_id_metadata_document_supported: true,
    };
    let client_id = resolve_client_id(&as_meta, None, None)?;
    assert_eq!(client_id, DEFAULT_CIMD_CLIENT_ID);

    let (auth_url, flow) = start_authorization_flow(
        "srv-1",
        "https://mcp.example.com/rpc",
        &as_meta,
        &client_id,
        "http://127.0.0.1:45555/oauth/callback",
        Some("tools:read"),
    )?;
    assert!(auth_url.contains("code_challenge_method=S256"));
    assert!(auth_url.contains("resource=https%3A%2F%2Fmcp.example.com%2Frpc"));

    // Mix-up attack: attacker swaps `iss` to a different AS.
    let mixup = validate_authorization_callback(
        &flow,
        &[
            ("code".to_owned(), "abc".to_owned()),
            ("state".to_owned(), flow.state.clone()),
            ("iss".to_owned(), "https://evil-as.example.com".to_owned()),
        ],
    );
    assert_eq!(
        mixup.err().and_then(|e| e.detail_code).as_deref(),
        Some("mcp_oauth_issuer_mismatch")
    );

    // Missing `iss` when AS advertises RFC 9207 support must fail closed.
    let missing_iss = validate_authorization_callback(
        &flow,
        &[
            ("code".to_owned(), "abc".to_owned()),
            ("state".to_owned(), flow.state.clone()),
        ],
    );
    assert_eq!(
        missing_iss.err().and_then(|e| e.detail_code).as_deref(),
        Some("mcp_oauth_missing_issuer")
    );

    // State mismatch must fail closed.
    let bad_state = validate_authorization_callback(
        &flow,
        &[
            ("code".to_owned(), "abc".to_owned()),
            ("state".to_owned(), "wrong-state".to_owned()),
            ("iss".to_owned(), "https://auth.example.com".to_owned()),
        ],
    );
    assert_eq!(
        bad_state.err().and_then(|e| e.detail_code).as_deref(),
        Some("mcp_oauth_state_mismatch")
    );

    // Valid callback passes and returns the authorization code.
    let code = validate_authorization_callback(
        &flow,
        &[
            ("code".to_owned(), "auth-code-99".to_owned()),
            ("state".to_owned(), flow.state.clone()),
            ("iss".to_owned(), "https://auth.example.com".to_owned()),
        ],
    )?;
    assert_eq!(code, "auth-code-99");
    Ok(())
}

fn oauth_exchange_mock_scripts(port: u16) -> Vec<Scripted> {
    let base = format!("http://127.0.0.1:{port}");
    vec![
        Scripted::json(
            200,
            &json!({
                "resource": format!("{base}/mcp"),
                "authorization_servers": [base.clone()],
                "scopes_supported": ["tools"]
            }),
        ),
        Scripted::json(
            200,
            &json!({
                "issuer": base.clone(),
                "authorization_endpoint": format!("{base}/authorize"),
                "token_endpoint": format!("{base}/token"),
                "code_challenge_methods_supported": ["S256"],
                "authorization_response_iss_parameter_supported": true,
                "client_id_metadata_document_supported": true
            }),
        ),
        Scripted::json(
            200,
            &json!({
                "access_token": "tok-initial",
                "refresh_token": "ref-1",
                "token_type": "Bearer",
                "expires_in": 3600
            }),
        ),
    ]
}

#[tokio::test]
async fn discovery_and_loopback_callback_complete_authorization_code_exchange() -> TestResult {
    let mock = MockServer::start_with(oauth_exchange_mock_scripts).await?;
    let server_url = format!("{}/mcp", mock.base());
    let transport = McpHttpTransport::new();
    let hint = format!(
        "Bearer resource_metadata=\"{}/.well-known/oauth-protected-resource/mcp\"",
        mock.base()
    );
    let prm = discover_protected_resource(&transport, &server_url, Some(&hint)).await?;
    let issuer = prm.authorization_servers.first().ok_or("missing as")?;
    let as_meta = discover_authorization_server(&transport, issuer, true).await?;
    let client_id = resolve_client_id(&as_meta, None, None)?;

    let (listener, redirect_uri) = bind_loopback_oauth_callback().await?;
    assert!(redirect_uri.starts_with("http://127.0.0.1:"));
    let (_auth_url, flow) = start_authorization_flow(
        "oauth-srv",
        &server_url,
        &as_meta,
        &client_id,
        &redirect_uri,
        Some("tools"),
    )?;
    let mut hit_url = Url::parse(&redirect_uri)?;
    hit_url
        .query_pairs_mut()
        .append_pair("code", "good-code")
        .append_pair("state", &flow.state)
        .append_pair("iss", &as_meta.issuer);
    let client =
        crate::http_clients::loopback_client(Duration::from_secs(5), Duration::from_secs(5))?;
    let (code_res, cb_res) = tokio::join!(
        await_loopback_oauth_callback(listener, &flow, Duration::from_secs(5)),
        client.get(hit_url).send()
    );
    assert_eq!(cb_res?.status().as_u16(), 200);
    let code = code_res?;
    assert_eq!(code, "good-code");

    let tokens = exchange_authorization_code(&transport, &flow, &code, 1_000).await?;
    assert_eq!(tokens.access_token, "tok-initial");
    assert_eq!(tokens.resource, server_url);
    let dbg = format!("{tokens:?}");
    assert!(!dbg.contains("tok-initial") && !dbg.contains("ref-1"));
    assert_eq!(mock.finish().await.len(), 3);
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
        client_id: DEFAULT_CIMD_CLIENT_ID.to_owned(),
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

fn assert_blocked<T>(res: BistreResult<T>) -> TestResult {
    let err = res.err().ok_or("expected NetworkDestinationBlocked")?;
    assert_eq!(
        err.key,
        bistre_protocol::DiagnosticKey::NetworkDestinationBlocked
    );
    Ok(())
}

#[tokio::test]
async fn remote_server_blocks_loopback_oauth_discovery_and_flow_endpoints() -> TestResult {
    let mock = MockServer::start(vec![]).await?;
    let base = mock.base().to_owned();
    let remote = "https://remote-mcp.invalid/mcp";
    let transport = McpHttpTransport::new();
    let hint = format!(r#"Bearer resource_metadata="{base}/inert-prm-marker""#);
    assert_blocked(discover_protected_resource(&transport, remote, Some(&hint)).await)?;
    assert_blocked(discover_authorization_server(&transport, &base, false).await)?;

    let mut as_meta = AuthorizationServerMetadata {
        issuer: "https://auth.remote-mcp.invalid".to_owned(),
        authorization_endpoint: format!("{base}/inert-auth-marker"),
        token_endpoint: "https://auth.remote-mcp.invalid/token".to_owned(),
        registration_endpoint: None,
        code_challenge_methods_supported: vec!["S256".to_owned()],
        authorization_response_iss_parameter_supported: true,
        client_id_metadata_document_supported: true,
    };
    let cb = "http://127.0.0.1:45555/oauth/callback";
    assert_blocked(start_authorization_flow(
        "remote-srv",
        remote,
        &as_meta,
        DEFAULT_CIMD_CLIENT_ID,
        cb,
        Some("tools"),
    ))?;
    as_meta.authorization_endpoint = "https://auth.remote-mcp.invalid/authorize".to_owned();
    as_meta.token_endpoint = format!("{base}/inert-token-marker");
    assert_blocked(start_authorization_flow(
        "remote-srv",
        remote,
        &as_meta,
        DEFAULT_CIMD_CLIENT_ID,
        cb,
        Some("tools"),
    ))?;

    assert_blocked(validate_oauth_endpoint(&format!("{base}/as"), false))?;
    assert!(validate_oauth_endpoint(&format!("{base}/as"), true).is_ok());
    assert!(mock.finish().await.is_empty());
    Ok(())
}

#[tokio::test]
async fn remote_server_blocks_loopback_oauth_code_exchange_and_refresh() -> TestResult {
    let dir = tempdir()?;
    let vault = LocalSecretVault::open(dir.path(), Some(VaultKey::generate()?))?;
    let mock = MockServer::start(vec![]).await?;
    let base = mock.base().to_owned();
    let remote = "https://remote-mcp.invalid/mcp";
    let transport = McpHttpTransport::new();

    let flow = PendingOAuthFlow {
        server_id: "remote-srv".to_owned(),
        resource: remote.to_owned(),
        expected_issuer: "https://auth.remote-mcp.invalid".to_owned(),
        issuer_required: true,
        token_endpoint: format!("{base}/inert-token-marker"),
        client_id: DEFAULT_CIMD_CLIENT_ID.to_owned(),
        redirect_uri: "http://127.0.0.1:45555/oauth/callback".to_owned(),
        state: "state-token".to_owned(),
        pkce_verifier: "verifier-token".to_owned(),
    };
    assert_blocked(exchange_authorization_code(&transport, &flow, "auth-code", 1_000).await)?;

    let persisted = OAuthTokenSet {
        access_token: "tok-expired".to_owned(),
        refresh_token: Some("ref-1".to_owned()),
        token_type: "Bearer".to_owned(),
        expires_at_unix_ms: Some(10_000),
        scope: Some("tools".to_owned()),
        resource: remote.to_owned(),
        issuer: "https://auth.remote-mcp.invalid".to_owned(),
        token_endpoint: format!("{base}/inert-refresh-marker"),
        client_id: DEFAULT_CIMD_CLIENT_ID.to_owned(),
    };
    save_oauth_tokens(&vault, "remote-srv", &persisted)?;
    assert_blocked(
        get_valid_oauth_access_token(&transport, &vault, "remote-srv", remote, 100_000).await,
    )?;
    assert!(mock.finish().await.is_empty());
    Ok(())
}
