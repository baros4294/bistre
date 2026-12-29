//! Unit and integration tests for `web_tools` (URL/SSRF/limits/MIME/HTML/cancellation).

use std::sync::Arc;
use std::time::{Duration, Instant};

use bistre_protocol::{DiagnosticKey, NetworkHostScope};

use super::body::{ResponseMediaClass, format_fetched_body};
use super::{
    FetchLimits, MAX_WEB_FETCH_NETWORK_BYTES, MAX_WEB_FETCH_TEXT_BYTES, MAX_WEB_FETCH_URL_BYTES,
    ValidatedFetchUrl, decode_html_entities, extract_html_title, fetch_with_limits,
    html_to_markdown, strip_html_tags, truncate_head_tail,
};
use crate::providers::AtomicStopSignal;

#[test]
fn html_to_markdown_strips_chrome_preserves_structure_and_resolves_links() {
    let html = r#"
        <html><head><title>Doc</title></head><body>
        <nav>Home | Pricing | Login</nav>
        <main>
            <h1>Guide &amp; Setup</h1>
            <p>Read the <a href="/docs/start">Quick Start</a>.</p>
            <pre><code>let x = 1 &lt; 2;</code></pre>
            <ul><li>First</li><li>Second</li></ul>
        </main>
        <footer>Copyright 2026</footer>
        </body></html>
    "#;
    let md = html_to_markdown(html, "https://example.com/blog/post");
    assert!(!md.contains("Pricing"), "{md}");
    assert!(!md.contains("Copyright"), "{md}");
    assert!(md.contains("# Guide & Setup"), "{md}");
    assert!(
        md.contains("[Quick Start](https://example.com/docs/start)"),
        "{md}"
    );
    assert!(md.contains("```\nlet x = 1 < 2;\n```"), "{md}");
    assert!(md.contains("- First"), "{md}");
}

#[test]
fn format_fetched_body_passes_markdown_and_rejects_binary_and_pdf() {
    let md = format_fetched_body("text/markdown", "https://ex.com", b"# Hi\n\nBody", false);
    assert_eq!(md, "# Hi\n\nBody");
    let img = format_fetched_body("image/png", "https://ex.com/a.png", b"\x89PNG", false);
    assert!(img.contains("Binary response not rendered"), "{img}");
    let pdf = format_fetched_body(
        "application/pdf",
        "https://ex.com/a.pdf",
        b"%PDF-1.7",
        false,
    );
    assert!(pdf.contains("PDF response"), "{pdf}");
}

#[test]
fn response_media_class_sniffs_mislabeled_binary_payloads_fail_closed() {
    assert!(matches!(
        ResponseMediaClass::classify("text/plain", b"\x89PNG\r\n\x1a\nrest"),
        ResponseMediaClass::Binary { .. }
    ));
    assert!(matches!(
        ResponseMediaClass::classify("text/html", b"PK\x03\x04zipdata"),
        ResponseMediaClass::Binary { .. }
    ));
    assert!(matches!(
        ResponseMediaClass::classify("text/plain", b"\x7fELFbinary"),
        ResponseMediaClass::Binary { .. }
    ));
    assert!(matches!(
        ResponseMediaClass::classify("text/plain", b"hello\x00world"),
        ResponseMediaClass::Binary { .. }
    ));
    assert_eq!(
        ResponseMediaClass::classify("text/plain", b"%PDF-1.7"),
        ResponseMediaClass::Pdf
    );
    assert!(matches!(
        ResponseMediaClass::classify("font/woff2; charset=binary", b"wOF2"),
        ResponseMediaClass::Binary { .. }
    ));
    let disguised = format_fetched_body(
        "text/plain",
        "https://example.com/file",
        b"\x89PNG\r\n\x1a\nfake",
        false,
    );
    assert!(
        disguised.contains("Binary response not rendered"),
        "{disguised}"
    );
}

#[test]
fn truncate_head_tail_preserves_both_ends_and_network_cap_notice() {
    let text = format!("START_{}_END", "x".repeat(40_000));
    let clipped = truncate_head_tail(text, 2_000, false);
    assert!(clipped.starts_with("START_"), "{clipped}");
    assert!(clipped.ends_with("_END"), "{clipped}");
    assert!(clipped.contains("bytes omitted"), "{clipped}");

    let both = truncate_head_tail("a".repeat(3_000), 500, true);
    assert!(both.contains("bytes omitted"), "{both}");
    assert!(
        both.contains("[response truncated at network byte cap]"),
        "{both}"
    );

    let multibyte = format!("START_{}_END", "\u{00e9}".repeat(2_000));
    let mb_clipped = truncate_head_tail(multibyte, 501, false);
    assert!(mb_clipped.starts_with("START_"), "{mb_clipped}");
    assert!(mb_clipped.ends_with("_END"), "{mb_clipped}");
}

#[test]
fn validated_fetch_url_rejects_malformed_ssrf_and_out_of_scope_hosts() {
    let any = NetworkHostScope::AnyPublic;
    assert_eq!(
        ValidatedFetchUrl::parse("   ", &any).err().map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );
    assert_eq!(
        ValidatedFetchUrl::parse("https://example.com/a\nb", &any)
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );
    let oversized = format!(
        "https://example.com/{}",
        "a".repeat(MAX_WEB_FETCH_URL_BYTES)
    );
    assert_eq!(
        ValidatedFetchUrl::parse(&oversized, &any)
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );
    assert_eq!(
        ValidatedFetchUrl::parse("http://127.0.0.1/secret", &any)
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::NetworkDestinationBlocked)
    );
    assert_eq!(
        ValidatedFetchUrl::parse("https://user:pass@example.com/", &any)
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::NetworkDestinationBlocked)
    );
    assert_eq!(
        ValidatedFetchUrl::parse("file:///etc/passwd", &any)
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::NetworkDestinationBlocked)
    );
    let scoped = NetworkHostScope::allow_hosts(["docs.example.com"]);
    assert_eq!(
        ValidatedFetchUrl::parse("https://other.example.com/", &scoped)
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::NetworkDestinationBlocked)
    );
    let parsed = ValidatedFetchUrl::parse("  https://docs.example.com/guide  ", &scoped);
    assert!(parsed.is_ok());
    if let Ok(url) = parsed {
        assert_eq!(url.as_str(), "https://docs.example.com/guide");
    }
}

#[test]
fn fetch_limits_enforce_strict_bounds() {
    assert!(FetchLimits::default().validate().is_ok());
    let zero_net = FetchLimits {
        max_network_bytes: 0,
        ..FetchLimits::default()
    };
    assert_eq!(
        zero_net.validate().err().map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );
    let over_net = FetchLimits {
        max_network_bytes: MAX_WEB_FETCH_NETWORK_BYTES + 1,
        ..FetchLimits::default()
    };
    assert_eq!(
        over_net.validate().err().map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );
    let over_text = FetchLimits {
        max_text_bytes: MAX_WEB_FETCH_TEXT_BYTES + 1,
        ..FetchLimits::default()
    };
    assert_eq!(
        over_text.validate().err().map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );
    let zero_timeout = FetchLimits {
        timeout: Duration::ZERO,
        ..FetchLimits::default()
    };
    assert_eq!(
        zero_timeout.validate().err().map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );
}

#[tokio::test]
async fn tool_web_fetch_cancellable_stops_immediately_when_cancelled() {
    let web = crate::ssrf::PublicWebTransport::new();
    let cancel = Arc::new(AtomicStopSignal::new());
    cancel.request_user_cancel();
    let res = fetch_with_limits(
        &web,
        "https://example.com",
        &NetworkHostScope::AnyPublic,
        FetchLimits::default(),
        Some(&cancel),
    )
    .await;
    assert_eq!(
        res.err().map(|e| (e.key, e.detail_code)),
        Some((
            DiagnosticKey::ProviderStreamInterrupted,
            Some("cancelled".to_owned())
        ))
    );
}

#[test]
fn strip_html_handles_unclosed_scripts_quoted_gt_comments_and_entities() {
    let messy = concat!(
        r#"<p title="a > b">Hello<!-- x -> y --> 1 < 2 &rsquo;ok&rsquo;</p>"#,
        r#"<script>steal();<div class="cut"#
    );
    assert_eq!(strip_html_tags(messy), "Hello 1 < 2 'ok'");
    assert_eq!(strip_html_tags("Keep<STYLE>body{color:red}"), "Keep");
    assert_eq!(strip_html_tags("Clean<div class=\"truncated"), "Clean");
    let title = extract_html_title("<title>A &amp;lt;b&amp;gt; B</title>");
    assert_eq!(title.as_deref(), Some("A &lt;b&gt; B"));
    assert_eq!(decode_html_entities(&"&".repeat(20_000)).len(), 20_000);
}

#[test]
fn nested_article_and_nested_boilerplate_preserve_outer_content() {
    let filler = "Primary article body text. ".repeat(10);
    let html = format!(
        concat!(
            "<html><body>",
            "<nav>Outer nav<nav>Inner nav</nav>Trailing nav leak</nav>",
            "<article>",
            "<h1>Main Story</h1>",
            "<p>{filler}</p>",
            "<aside>Outer aside<aside>Inner aside</aside>Trailing aside leak</aside>",
            "<svg><g><svg><path d='M0 0'/></svg>Trailing svg leak</g></svg>",
            "<article><p>Embedded quote card</p></article>",
            "<p>Conclusion after nested article.</p>",
            "</article>",
            "</body></html>"
        ),
        filler = filler
    );
    let md = html_to_markdown(&html, "https://example.com/news");
    assert!(md.contains("# Main Story"), "{md}");
    assert!(md.contains("Embedded quote card"), "{md}");
    assert!(md.contains("Conclusion after nested article."), "{md}");
    assert!(!md.contains("Trailing nav leak"), "{md}");
    assert!(!md.contains("Trailing aside leak"), "{md}");
    assert!(!md.contains("Trailing svg leak"), "{md}");
}

#[test]
fn pre_code_preserves_html_markup_verbatim_without_transforms() {
    let html = concat!(
        "<main>",
        "<pre><code>",
        "&lt;h1&gt;Raw Heading&lt;/h1&gt;\n",
        "&lt;a href=\"/x\"&gt;Raw Link&lt;/a&gt;\n",
        "&lt;ul&gt;&lt;li&gt;Raw Item&lt;/li&gt;&lt;/ul&gt;",
        "</code></pre>",
        "<p>Inline <code>&lt;span&gt;</code> outside pre.</p>",
        "</main>"
    );
    let md = html_to_markdown(html, "https://example.com");
    assert!(
        md.contains("```\n<h1>Raw Heading</h1>\n<a href=\"/x\">Raw Link</a>\n<ul><li>Raw Item</li></ul>\n```"),
        "{md}"
    );
    assert!(!md.contains("# Raw Heading"), "{md}");
    assert!(!md.contains("[Raw Link]"), "{md}");
    assert!(md.contains("Inline `<span>` outside pre."), "{md}");
}

#[test]
fn quoted_gt_diverse_href_forms_and_malformed_tags_handled_safely() {
    let html = concat!(
        r#"<p title="a > b" data-x='1 > 0'>Intro</p>"#,
        r#"<p><a data-href="/wrong" href='/single?a=1&amp;b=2'>Single</a></p>"#,
        r#"<p><a href=https://example.org/unquoted target=_blank>Unquoted</a></p>"#,
        r#"<p><a href="javascript:alert(1)">Blocked</a></p>"#,
        r#"<table><tr><th>Col A</th><th>Col B</th></tr></table>"#,
        r#"<nav>Unclosed nav<p>Must not leak"#
    );
    let md = html_to_markdown(html, "https://example.com/base/");
    assert!(md.contains("Intro"), "{md}");
    assert!(
        md.contains("[Single](https://example.com/single?a=1&b=2)"),
        "{md}"
    );
    assert!(
        md.contains("[Unquoted](https://example.org/unquoted)"),
        "{md}"
    );
    assert!(
        md.contains("Blocked") && !md.contains("javascript:"),
        "{md}"
    );
    assert!(md.contains("Col A | Col B |"), "{md}");
    assert!(!md.contains("Must not leak"), "{md}");
}

#[test]
fn large_512kib_html_processes_in_linear_time() {
    let chunk =
        r#"<div title="x > y"><p>Item <a href="/p">link</a> &amp; <code>v</code></p></div>"#;
    let repeats = (512 * 1024) / chunk.len() + 10;
    let mut html = String::with_capacity(520 * 1024);
    html.push_str("<html><body><main>");
    for _ in 0..repeats {
        html.push_str(chunk);
    }
    html.push_str("</main></body></html>");
    let started = Instant::now();
    let md = html_to_markdown(&html, "https://example.com");
    let elapsed = started.elapsed();
    assert!(md.contains("[link](https://example.com/p) & `v`"));
    assert!(elapsed.as_secs() < 2, "took {elapsed:?} on 512 KiB HTML");
}
