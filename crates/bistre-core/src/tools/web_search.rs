//! Lean single-backend web search tool (`web_search`).
//!
//! Replaces the 4-backend scraper cascade (~1.3k LOC) with one clean search path:
//! - Configured `SearXNG` / custom JSON endpoint (loopback or public HTTPS), or
//! - Direct DuckDuckGo HTML fallback when set to `auto` / `duckduckgo`.
//! Every search result payload is wrapped with `wrap_untrusted`.

use std::time::Duration;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, ToolRiskTier};
use reqwest::header::HeaderMap;
use serde_json::Value;

use crate::http_clients::loopback_client;
use crate::net::is_loopback_url;
use crate::ssrf::PublicWebTransport;
use crate::tools::ToolExecutionOutput;
use crate::tools::untrusted::wrap_untrusted;
use crate::web_tools::strip_html_tags;

const DDG_HTML_URL: &str = "https://html.duckduckgo.com/html/";
const SEARCH_MAX_BYTES: usize = 512 * 1024;
const SEARCH_TIMEOUT: Duration = Duration::from_secs(10);

/// Parsed search backend selected from `agent.web_search`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum WebSearchBackend {
    /// Default direct DuckDuckGo HTML search.
    Auto,
    /// User-configured `SearXNG` JSON instance (`http://127.0.0.1:...` or public HTTPS).
    Searxng(String),
    /// Custom HTTP(S) URL or `{query}` template returning JSON results.
    Custom(String),
}

/// One normalized search hit returned to the model.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct SearchHit {
    pub(crate) title: String,
    pub(crate) url: String,
    pub(crate) snippet: String,
}

impl WebSearchBackend {
    /// Parses `agent.web_search` into a validated backend variant.
    pub(crate) fn parse(raw: &str) -> BistreResult<Self> {
        let clean = raw.trim();
        if clean.is_empty()
            || clean.eq_ignore_ascii_case("auto")
            || clean.eq_ignore_ascii_case("duckduckgo")
        {
            return Ok(Self::Auto);
        }
        if let Some(rest) = clean
            .strip_prefix("searxng:")
            .or_else(|| clean.strip_prefix("SEARXNG:"))
        {
            let url = rest.trim();
            validate_search_url(url)?;
            return Ok(Self::Searxng(url.to_owned()));
        }
        validate_search_url(clean)?;
        Ok(Self::Custom(clean.to_owned()))
    }
}

fn validate_search_url(raw: &str) -> BistreResult<()> {
    let invalid = || crate::tool_spill::err_invalid("invalid_search_endpoint");
    let parsed = reqwest::Url::parse(raw.trim()).map_err(|_| invalid())?;
    matches!(parsed.scheme(), "http" | "https")
        .then_some(())
        .ok_or_else(invalid)
}

/// Percent-encodes a query string for URL query parameters (`+` for spaces).
pub(crate) fn encode_query_component(raw: &str) -> String {
    raw.bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                char::from(b).to_string()
            }
            b' ' => "+".to_owned(),
            other => format!("%{other:02X}"),
        })
        .collect()
}

/// Builds a `SearXNG` JSON query URL from an instance base URL or template.
pub(crate) fn build_searxng_url(base_or_template: &str, encoded_query: &str) -> String {
    let clean = base_or_template.trim().trim_end_matches('/');
    if clean.contains("{query}") {
        return clean.replace("{query}", encoded_query);
    }
    if clean.contains('?') {
        let with_q = format!("{clean}&q={encoded_query}");
        return if with_q.contains("format=json") {
            with_q
        } else {
            format!("{with_q}&format=json")
        };
    }
    format!("{clean}/search?q={encoded_query}&format=json")
}

/// Executes a bounded web search through the configured backend and wraps results with `wrap_untrusted`.
pub(crate) async fn tool_web_search(
    web: &PublicWebTransport,
    backend_setting: &str,
    query: &str,
    max_results: usize,
) -> BistreResult<ToolExecutionOutput> {
    let clean_query = query.trim();
    if clean_query.is_empty() {
        return Err(crate::tool_spill::err_invalid("empty_search_query"));
    }
    let limit = max_results.clamp(1, 10);
    let backend = WebSearchBackend::parse(backend_setting)?;
    let encoded = encode_query_component(clean_query);

    let (url, parse_json) = match &backend {
        WebSearchBackend::Auto => (format!("{DDG_HTML_URL}?q={encoded}"), false),
        WebSearchBackend::Searxng(base) => (build_searxng_url(base, &encoded), true),
        WebSearchBackend::Custom(tpl) => {
            let built = if tpl.contains("{query}") {
                tpl.replace("{query}", &encoded)
            } else if tpl.contains('?') {
                format!("{tpl}&q={encoded}")
            } else {
                format!("{tpl}?q={encoded}")
            };
            (built, true)
        }
    };

    let body = fetch_search_body(web, &url).await?;
    let hits = if parse_json {
        parse_json_hits(&body, limit)
    } else {
        parse_ddg_html_hits(&body, limit)
    };

    let formatted = format_hits(clean_query, &hits);
    Ok(ToolExecutionOutput {
        tool_name: "web_search".to_owned(),
        risk_tier: ToolRiskTier::Tier2ExternalSideEffect,
        ok: true,
        summary: format!("{} search result(s) for '{}'", hits.len(), clean_query),
        output_text: wrap_untrusted("web_search", &formatted),
        diff_text: None,
        checkpoint_id: None,
        duration_ms: 0,
        media_attachments: Vec::new(),
    })
}

async fn fetch_search_body(web: &PublicWebTransport, url: &str) -> BistreResult<String> {
    if is_loopback_url(url) {
        let client = loopback_client(SEARCH_TIMEOUT, SEARCH_TIMEOUT)?;
        let resp = client
            .get(url)
            .timeout(SEARCH_TIMEOUT)
            .send()
            .await
            .map_err(|_| {
                BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "search_http")
            })?;
        let bytes = resp.bytes().await.map_err(|_| {
            BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "search_read")
        })?;
        let slice = bytes
            .get(..bytes.len().min(SEARCH_MAX_BYTES))
            .unwrap_or(&bytes);
        return Ok(String::from_utf8_lossy(slice).into_owned());
    }
    let headers = HeaderMap::new();
    let fetched = web
        .get_with_headers(url, &headers, SEARCH_MAX_BYTES)
        .await?;
    Ok(String::from_utf8_lossy(&fetched.body).into_owned())
}

fn parse_json_hits(raw: &str, limit: usize) -> Vec<SearchHit> {
    let Ok(val) = serde_json::from_str::<Value>(raw) else {
        return Vec::new();
    };
    let arr = val
        .get("results")
        .or_else(|| val.get("items"))
        .and_then(Value::as_array)
        .or_else(|| val.as_array());
    let Some(items) = arr else {
        return Vec::new();
    };
    let mut hits = Vec::with_capacity(items.len().min(limit));
    for item in items {
        let title = item
            .get("title")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim()
            .to_owned();
        let url = item
            .get("url")
            .or_else(|| item.get("link"))
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim()
            .to_owned();
        let snippet = item
            .get("content")
            .or_else(|| item.get("snippet"))
            .or_else(|| item.get("description"))
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim()
            .to_owned();
        if !url.is_empty() {
            hits.push(SearchHit {
                title: if title.is_empty() { url.clone() } else { title },
                url,
                snippet,
            });
            if hits.len() >= limit {
                break;
            }
        }
    }
    hits
}

fn parse_ddg_html_hits(html: &str, limit: usize) -> Vec<SearchHit> {
    let mut hits = Vec::new();
    for chunk in html.split("class=\"result__a\"").skip(1) {
        let href = extract_attr(chunk, "href").unwrap_or_default();
        let title = chunk
            .split_once('>')
            .and_then(|(_, rest)| rest.split_once("</a>"))
            .map(|(inner, _)| strip_html_tags(inner))
            .unwrap_or_default();
        let snippet = chunk
            .split_once("class=\"result__snippet\"")
            .and_then(|(_, rest)| rest.split_once('>'))
            .and_then(|(_, after)| after.split_once("</"))
            .map(|(inner, _)| strip_html_tags(inner))
            .unwrap_or_default();
        if !href.is_empty() && !title.is_empty() {
            hits.push(SearchHit {
                title: title.trim().to_owned(),
                url: href,
                snippet: snippet.trim().to_owned(),
            });
            if hits.len() >= limit {
                break;
            }
        }
    }
    hits
}

fn extract_attr(fragment: &str, attr: &str) -> Option<String> {
    let needle = format!("{attr}=\"");
    let (_, after) = fragment.split_once(&needle)?;
    let (val, _) = after.split_once('"')?;
    let trimmed = val.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_owned())
}

fn format_hits(query: &str, hits: &[SearchHit]) -> String {
    if hits.is_empty() {
        return format!("No web search results found for '{query}'.");
    }
    let mut out = String::new();
    for (idx, hit) in hits.iter().enumerate() {
        out.push_str(&format!(
            "{}. {}\n   URL: {}\n",
            idx + 1,
            hit.title,
            hit.url
        ));
        if !hit.snippet.is_empty() {
            out.push_str(&format!("   {}\n", hit.snippet));
        }
    }
    out.trim_end().to_owned()
}
