//! Unit tests for `web_search` backend parsing, cooldown handling, and loopback/SSRF routing.

use super::*;
use crate::test_support::{MockServer, Scripted};

#[test]
fn backend_parse_accepts_auto_searxng_ddg_custom_and_rejects_bad_scheme() -> BistreResult<()> {
    assert_eq!(WebSearchBackend::parse("")?, WebSearchBackend::Auto);
    assert_eq!(WebSearchBackend::parse("auto")?, WebSearchBackend::Auto);
    assert_eq!(
        WebSearchBackend::parse("duckduckgo")?,
        WebSearchBackend::DuckDuckGo
    );
    assert_eq!(
        WebSearchBackend::parse("searxng:http://127.0.0.1:8080")?,
        WebSearchBackend::Searxng("http://127.0.0.1:8080".to_owned())
    );
    assert_eq!(
        WebSearchBackend::parse("https://search.example/q/{query}")?,
        WebSearchBackend::Custom("https://search.example/q/{query}".to_owned())
    );
    assert!(WebSearchBackend::parse("file:///etc/passwd").is_err());
    assert!(WebSearchBackend::parse("searxng:ftp://invalid").is_err());
    Ok(())
}

#[test]
fn retry_after_header_bounds_provider_cooldown() {
    let mut headers = HeaderMap::new();
    headers.insert(
        reqwest::header::RETRY_AFTER,
        HeaderValue::from_static("120"),
    );
    assert_eq!(cooldown_for_status(429, &headers), Duration::from_secs(120));
    assert_eq!(
        cooldown_for_status(403, &HeaderMap::new()),
        PROVIDER_ERROR_COOLDOWN
    );
}

#[tokio::test]
async fn loopback_searxng_executes_and_parses_json_results()
-> Result<(), Box<dyn std::error::Error>> {
    let body = serde_json::json!({
        "results": [{
            "title": "Bistre",
            "url": "https://github.com/baros4294/bistre",
            "content": "Local-first AI client"
        }]
    });
    let srv = MockServer::start(vec![Scripted::json(200, &body)]).await?;
    let web = PublicWebTransport::new();
    let endpoint = format!("searxng:{}", srv.base());
    let out = execute_search(&web, "bistre ai", 5, &endpoint).await?;
    assert!(out.ok);
    assert!(out.output_text.contains("Bistre"));
    assert!(
        out.output_text
            .contains("https://github.com/baros4294/bistre")
    );
    let reqs = srv.finish().await;
    assert_eq!(reqs.len(), 1);
    assert!(
        reqs.first()
            .is_some_and(|r| r.path.contains("/search?q=bistre+ai&format=json"))
    );
    Ok(())
}

#[tokio::test]
async fn loopback_searxng_rejects_bot_challenge_instead_of_returning_garbage()
-> Result<(), Box<dyn std::error::Error>> {
    let srv = MockServer::start(vec![Scripted::json(
        429,
        &serde_json::json!({"error": "rate limited"}),
    )])
    .await?;
    let web = PublicWebTransport::new();
    let endpoint = format!("searxng:{}", srv.base());
    let err = execute_search(&web, "bistre", 5, &endpoint).await;
    assert!(err.is_err());
    if let Err(e) = err {
        assert_eq!(e.key, DiagnosticKey::ProviderRateLimited);
    }
    assert_eq!(srv.finish().await.len(), 1);
    Ok(())
}

#[tokio::test]
async fn custom_endpoint_parses_ddg_html_and_fails_closed_on_500()
-> Result<(), Box<dyn std::error::Error>> {
    let html = concat!(
        r#"<a href="/l/?uddg=https%3A%2F%2Fdocs.rs%2Ftokio&amp;rut=1" "#,
        r#"class="result__a">Tokio</a>"#,
        r#"<div class="result__snippet">Async <b>runtime</b><script>x()</script></div>"#
    );
    let mut fail_html = Scripted::bytes(b"<html>500 Internal Error</html>");
    fail_html.status = 500;
    let srv = MockServer::start(vec![
        Scripted::bytes(html.as_bytes()).with_header("Content-Type", "text/html"),
        fail_html,
    ])
    .await?;
    let web = PublicWebTransport::new();
    let endpoint = format!("{}/search?q={{query}}", srv.base());

    let ok_out = execute_search(&web, "tokio", 5, &endpoint).await?;
    assert!(ok_out.ok);
    assert!(
        ok_out.output_text.contains("https://docs.rs/tokio"),
        "{}",
        ok_out.output_text
    );
    assert!(
        ok_out.output_text.contains("Async runtime"),
        "{}",
        ok_out.output_text
    );
    assert!(
        !ok_out.output_text.contains("x()"),
        "{}",
        ok_out.output_text
    );

    let err = execute_search(&web, "tokio err", 5, &endpoint)
        .await
        .err()
        .ok_or("expected HTTP 500 error")?;
    assert_eq!(err.key, DiagnosticKey::ProviderRequestFailed);
    assert_eq!(err.detail_code.as_deref(), Some("web_search_http_error"));
    assert_eq!(srv.finish().await.len(), 2);
    Ok(())
}

#[tokio::test]
async fn fetch_public_or_loopback_blocks_backslash_ssrf_and_credentials() {
    let web = PublicWebTransport::new();
    let headers = json_headers();
    for blocked in [
        r"http://169.254.169.254\@127.0.0.1/marker",
        "http://user:pw@127.0.0.1:8080/search",
        "file:///etc/passwd",
    ] {
        let err = fetch_public_or_loopback(&web, blocked, &headers)
            .await
            .err();
        assert_eq!(
            err.map(|e| e.key),
            Some(DiagnosticKey::NetworkDestinationBlocked),
            "{blocked}"
        );
    }
}
