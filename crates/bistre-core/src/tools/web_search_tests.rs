//! Unit tests for `web_search` backend parsing, loopback/SSRF handling, DDG HTML parsing, and grounding.

use super::*;
use crate::test_support::{MockServer, Scripted};

#[test]
fn backend_parse_accepts_auto_ddg_searxng_custom_and_rejects_invalid() -> BistreResult<()> {
    assert_eq!(WebSearchBackend::parse("")?, WebSearchBackend::Auto);
    assert_eq!(WebSearchBackend::parse("auto")?, WebSearchBackend::Auto);
    assert_eq!(
        WebSearchBackend::parse("duckduckgo")?,
        WebSearchBackend::Auto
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
    assert!(WebSearchBackend::parse("http://user:pw@127.0.0.1:8080").is_err());
    assert!(WebSearchBackend::parse("searxng:http://user:pw@127.0.0.1:8080").is_err());
    Ok(())
}

#[tokio::test]
async fn loopback_searxng_executes_and_extracts_grounding_title_and_url()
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
    let out = tool_web_search(
        &web,
        &endpoint,
        "bistre ai",
        5,
        &NetworkHostScope::AnyPublic,
    )
    .await?;
    assert!(out.ok);
    assert!(
        out.output_text
            .contains("1. Bistre: https://github.com/baros4294/bistre"),
        "{}",
        out.output_text
    );

    let sources = crate::grounding::extract_sources_from_tool_call(
        "web_search",
        r#"{"query":"bistre ai"}"#,
        &out.output_text,
    );
    assert_eq!(sources.len(), 1, "sources: {sources:?}");
    assert_eq!(
        sources
            .first()
            .map(crate::grounding::GroundingSource::title),
        Some("Bistre")
    );
    assert_eq!(
        sources.first().map(crate::grounding::GroundingSource::url),
        Some("https://github.com/baros4294/bistre")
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
async fn loopback_searxng_fails_closed_on_429_and_500() -> Result<(), Box<dyn std::error::Error>> {
    let mut server_err = Scripted::bytes(b"<html>500 Internal Error</html>");
    server_err.status = 500;
    let srv = MockServer::start(vec![
        Scripted::json(429, &serde_json::json!({"error": "rate limited"})),
        server_err,
    ])
    .await?;
    let web = PublicWebTransport::new();
    let endpoint = format!("searxng:{}", srv.base());

    let rate_err = tool_web_search(&web, &endpoint, "bistre", 5, &NetworkHostScope::AnyPublic)
        .await
        .err()
        .ok_or("expected HTTP 429 error")?;
    assert_eq!(rate_err.key, DiagnosticKey::ProviderRateLimited);

    let http_err = tool_web_search(
        &web,
        &endpoint,
        "bistre err",
        5,
        &NetworkHostScope::AnyPublic,
    )
    .await
    .err()
    .ok_or("expected HTTP 500 error")?;
    assert_eq!(http_err.key, DiagnosticKey::ProviderRequestFailed);
    assert_eq!(
        http_err.detail_code.as_deref(),
        Some("web_search_http_error")
    );
    assert_eq!(srv.finish().await.len(), 2);
    Ok(())
}

#[tokio::test]
async fn fetch_search_body_blocks_backslash_ssrf_credentials_and_bad_schemes() {
    let web = PublicWebTransport::new();
    for blocked in [
        r"http://169.254.169.254\@127.0.0.1/marker",
        "http://user:pw@127.0.0.1:8080/search",
        "file:///etc/passwd",
    ] {
        let err = fetch_search_body(&web, blocked, &NetworkHostScope::AnyPublic)
            .await
            .err();
        assert_eq!(
            err.map(|e| e.key),
            Some(DiagnosticKey::NetworkDestinationBlocked),
            "{blocked}"
        );
    }
}

#[test]
fn parse_ddg_html_handles_both_attr_orders_unwraps_uddg_and_strips_scripts() {
    let html = concat!(
        r#"<div class="result">"#,
        r#"<a href="/l/?uddg=https%3A%2F%2Fdocs.rs%2Ftokio&amp;rut=1" class="result__a"><b>Tokio</b> Docs</a>"#,
        r#"<div class="result__snippet">Async <b>runtime</b><script>x()</script></div>"#,
        r#"</div>"#,
        r#"<div class="result">"#,
        r#"<a class="result__a" href="https://duckduckgo.com/l/?uddg=https%3A%2F%2Frust-lang.org%2F&amp;rut=2">Rust Lang</a>"#,
        r#"<a class="result__snippet">Systems language</a>"#,
        r#"</div>"#,
        r#"<div class="result">"#,
        r#"<a href="/l/?uddg=javascript%3Aalert(1)" class="result__a">Bad Scheme</a>"#,
        r#"</div>"#,
    );

    let hits = parse_ddg_html_hits(html, 5);
    assert_eq!(hits.len(), 2, "hits: {hits:?}");
    assert_eq!(
        hits.first(),
        Some(&SearchHit {
            title: "Tokio Docs".to_owned(),
            url: "https://docs.rs/tokio".to_owned(),
            snippet: "Async runtime".to_owned(),
        })
    );
    assert_eq!(
        hits.get(1),
        Some(&SearchHit {
            title: "Rust Lang".to_owned(),
            url: "https://rust-lang.org/".to_owned(),
            snippet: "Systems language".to_owned(),
        })
    );
}

#[test]
fn parse_json_hits_handles_results_items_top_array_fallbacks_and_limit() {
    let from_items = parse_json_hits(
        r#"{"items":[{"link":" https://a.example ","snippet":" s1 "},{"title":"","url":"https://b.example","description":"d2"},42,{"url":"https://c.example"}]}"#,
        2,
    );
    assert_eq!(
        from_items,
        vec![
            SearchHit {
                title: "https://a.example".to_owned(),
                url: "https://a.example".to_owned(),
                snippet: "s1".to_owned(),
            },
            SearchHit {
                title: "https://b.example".to_owned(),
                url: "https://b.example".to_owned(),
                snippet: "d2".to_owned(),
            },
        ]
    );

    let from_array = parse_json_hits(
        r#"[{"title":" Top ","url":"https://top.example","content":" body "}]"#,
        5,
    );
    assert_eq!(
        from_array,
        vec![SearchHit {
            title: "Top".to_owned(),
            url: "https://top.example".to_owned(),
            snippet: "body".to_owned(),
        }]
    );
    assert_eq!(parse_json_hits("not json", 5), Vec::new());
}

#[test]
fn sanitized_query_rejects_empty_nul_oversized_and_strips_control_chars() -> BistreResult<()> {
    assert_eq!(
        SanitizedQuery::parse("  rust\t\nasync\x07  query  ")?.as_str(),
        "rust async query"
    );
    for bad in ["", "   \n\t  ", "a\0b", &"x".repeat(1025)] {
        let err = SanitizedQuery::parse(bad).err();
        assert_eq!(err.map(|e| e.key), Some(DiagnosticKey::InvalidInput));
    }
    Ok(())
}

#[tokio::test]
async fn template_host_hijack_and_preflight_cancellation_are_blocked()
-> Result<(), Box<dyn std::error::Error>> {
    let web = PublicWebTransport::new();
    let hijack = tool_web_search(
        &web,
        "https://{query}.example.com/search",
        "evil",
        3,
        &NetworkHostScope::AnyPublic,
    )
    .await
    .err()
    .ok_or("expected host mismatch error")?;
    assert_eq!(hijack.key, DiagnosticKey::NetworkDestinationBlocked);
    assert_eq!(hijack.detail_code.as_deref(), Some("search_host_mismatch"));

    let cancel = Arc::new(AtomicStopSignal::with_reason(
        crate::providers::RunStopReason::UserCancel,
    ));
    let cancelled = tool_web_search_with_limits(
        &web,
        "auto",
        "bistre",
        3,
        &NetworkHostScope::AnyPublic,
        SearchLimits::default(),
        Some(&cancel),
    )
    .await
    .err()
    .ok_or("expected cancelled error")?;
    assert_eq!(cancelled.key, DiagnosticKey::ProviderStreamInterrupted);
    assert_eq!(cancelled.detail_code.as_deref(), Some("cancelled"));
    Ok(())
}

#[test]
fn parse_json_and_html_reject_unsafe_hit_urls_and_bound_field_sizes() {
    let long_title = "T".repeat(400);
    let long_snippet = "S".repeat(800);
    let payload = serde_json::json!({
        "results": [
            {"title": "Bad JS", "url": "javascript:alert(1)", "content": "x"},
            {"title": "Bad Creds", "url": "https://u:p@example.com/a", "content": "x"},
            {"title": long_title, "url": "https://safe.example/ok", "content": long_snippet}
        ]
    })
    .to_string();
    let hits = parse_json_hits(&payload, 5);
    assert_eq!(hits.len(), 1);
    let hit = hits.first();
    assert_eq!(hit.map(|h| h.url.as_str()), Some("https://safe.example/ok"));
    assert!(hit.is_some_and(|h| h.title.len() <= 256 && h.snippet.len() <= 512));

    let html = r#"<a data-href="https://wrong.example" href="https://right.example" class="result__a">Right</a>"#;
    let html_hits = parse_ddg_html_hits(html, 5);
    assert_eq!(
        html_hits.first().map(|h| h.url.as_str()),
        Some("https://right.example")
    );
}
