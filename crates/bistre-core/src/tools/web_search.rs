//! Lean single-backend web search tool (`web_search`).
//!
//! Replaces the 4-backend scraper cascade with one search path:
//! - Configured `SearXNG` / custom JSON endpoint (loopback or public HTTPS), or
//! - Direct `DuckDuckGo` HTML fallback when set to `auto` / `duckduckgo`.
//!
//! Every search result payload is wrapped with `wrap_untrusted`.

mod parse;

use std::sync::Arc;
use std::time::Duration;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, NetworkHostScope, ToolRiskTier};

use crate::AtomicStopSignal;

use crate::tools::ToolExecutionOutput;
use crate::tools::untrusted::wrap_untrusted;
use bistre_platform::http_clients::loopback_client;
use bistre_platform::http_types::HeaderMap;
use bistre_platform::net::is_loopback_url;
use bistre_platform::ssrf::PublicWebTransport;
use bistre_protocol::url_parse::Url;

const DDG_HTML_URL: &str = "https://html.duckduckgo.com/html/";
const SEARCH_MAX_BYTES: usize = 512 * 1024;
const SEARCH_TIMEOUT: Duration = Duration::from_secs(10);
const MAX_SEARCH_QUERY_BYTES: usize = 1024;

use parse::{parse_ddg_html_hits, parse_json_hits};

/// Parsed search backend selected from `agent.web_search`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum WebSearchBackend {
    /// Default direct `DuckDuckGo` HTML search.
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

/// Validated and sanitized search query (non-empty, control-free, bounded length).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct SanitizedQuery(String);

impl SanitizedQuery {
    /// Sanitizes and validates a raw user/model search query.
    pub(crate) fn parse(raw: &str) -> BistreResult<Self> {
        if raw.contains('\0') {
            return Err(crate::tool_spill::err_invalid("invalid_search_query"));
        }
        let mut out = String::with_capacity(raw.len().min(MAX_SEARCH_QUERY_BYTES));
        let mut prev_space = true;
        for ch in raw.chars() {
            let normalized = if ch.is_whitespace() {
                ' '
            } else if ch.is_control() {
                continue;
            } else {
                ch
            };
            if normalized == ' ' {
                if prev_space {
                    continue;
                }
                prev_space = true;
            } else {
                prev_space = false;
            }
            if out.len().saturating_add(normalized.len_utf8()) > MAX_SEARCH_QUERY_BYTES {
                return Err(crate::tool_spill::err_invalid("search_query_too_long"));
            }
            out.push(normalized);
        }
        if out.ends_with(' ') {
            out.pop();
        }
        if out.is_empty() {
            return Err(crate::tool_spill::err_invalid("empty_search_query"));
        }
        Ok(Self(out))
    }

    pub(crate) fn as_str(&self) -> &str {
        &self.0
    }
}

/// Explicit timeout and size limits for one web search request.
#[derive(Debug, Clone, Copy)]
pub(crate) struct SearchLimits {
    pub(crate) timeout: Duration,
    pub(crate) max_bytes: usize,
}

impl Default for SearchLimits {
    fn default() -> Self {
        Self {
            timeout: SEARCH_TIMEOUT,
            max_bytes: SEARCH_MAX_BYTES,
        }
    }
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
        if clean
            .get(..8)
            .is_some_and(|prefix| prefix.eq_ignore_ascii_case("searxng:"))
            && let Some(rest) = clean.get(8..)
        {
            let url = rest.trim();
            validate_search_url(url)?;
            return Ok(Self::Searxng(url.to_owned()));
        }
        validate_search_url(clean)?;
        Ok(Self::Custom(clean.to_owned()))
    }

    fn endpoint_url(&self) -> &str {
        match self {
            Self::Auto => DDG_HTML_URL,
            Self::Searxng(base) | Self::Custom(base) => base.as_str(),
        }
    }

    fn build_request_url(&self, encoded_query: &str) -> (String, bool) {
        match self {
            Self::Auto => (format!("{DDG_HTML_URL}?q={encoded_query}"), false),
            Self::Searxng(base) => (build_searxng_url(base, encoded_query), true),
            Self::Custom(tpl) => {
                let built = if tpl.contains("{query}") {
                    tpl.replace("{query}", encoded_query)
                } else if tpl.contains('?') {
                    format!("{tpl}&q={encoded_query}")
                } else {
                    format!("{tpl}?q={encoded_query}")
                };
                (built, true)
            }
        }
    }
}

fn validate_search_url(raw: &str) -> BistreResult<Url> {
    bistre_platform::net::parse_http_url_without_credentials(
        raw,
        "invalid_search_endpoint",
        DiagnosticKey::InvalidInput,
        "invalid_search_endpoint",
    )
}

/// Percent-encodes a query string for URL query parameters (`+` for spaces).
pub(crate) fn encode_query_component(raw: &str) -> String {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let mut out = String::with_capacity(raw.len());
    for b in raw.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(char::from(b));
            }
            b' ' => out.push('+'),
            other => {
                out.push('%');
                out.push(char::from(
                    HEX.get(usize::from(other >> 4)).copied().unwrap_or(b'0'),
                ));
                out.push(char::from(
                    HEX.get(usize::from(other & 0x0f)).copied().unwrap_or(b'0'),
                ));
            }
        }
    }
    out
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

/// Resolves the concrete endpoint URL for `agent.web_search` so capability verification checks
/// every backend (including `auto` and `duckduckgo`) against [`NetworkHostScope`].
pub(crate) fn resolve_search_endpoint_url(raw: &str) -> BistreResult<String> {
    Ok(WebSearchBackend::parse(raw)?.endpoint_url().to_owned())
}

/// Executes a bounded web search through the configured backend and wraps results with `wrap_untrusted`.
pub(crate) async fn tool_web_search(
    web: &PublicWebTransport,
    backend_setting: &str,
    query: &str,
    max_results: usize,
    host_scope: &NetworkHostScope,
) -> BistreResult<ToolExecutionOutput> {
    tool_web_search_with_limits(
        web,
        backend_setting,
        query,
        max_results,
        host_scope,
        SearchLimits::default(),
        None,
    )
    .await
}

/// Executes a bounded web search with explicit timeout/byte limits and optional cancellation.
pub(crate) async fn tool_web_search_with_limits(
    web: &PublicWebTransport,
    backend_setting: &str,
    query: &str,
    max_results: usize,
    host_scope: &NetworkHostScope,
    limits: SearchLimits,
    cancel_flag: Option<&Arc<AtomicStopSignal>>,
) -> BistreResult<ToolExecutionOutput> {
    check_cancelled(cancel_flag)?;
    let clean_query = SanitizedQuery::parse(query)?;
    let limit = max_results.clamp(1, 10);
    let backend = WebSearchBackend::parse(backend_setting)?;
    let expected_host = validate_search_url(backend.endpoint_url())?
        .host_str()
        .map(str::to_ascii_lowercase);
    let encoded = encode_query_component(clean_query.as_str());
    let (url, parse_json) = backend.build_request_url(&encoded);

    let body = fetch_search_body_with_limits(
        web,
        &url,
        expected_host.as_deref(),
        host_scope,
        limits,
        cancel_flag,
    )
    .await?;
    check_cancelled(cancel_flag)?;

    let hits = if parse_json {
        parse_json_hits(&body, limit)
    } else {
        parse_ddg_html_hits(&body, limit)
    };

    let formatted = format_hits(clean_query.as_str(), &hits);
    Ok(ToolExecutionOutput::simple(
        "web_search",
        ToolRiskTier::Tier2ExternalSideEffect,
        true,
        format!(
            "{} search result(s) for '{}'",
            hits.len(),
            clean_query.as_str()
        ),
        wrap_untrusted("web_search", &formatted),
    )
    .already_framed())
}

fn check_cancelled(cancel_flag: Option<&Arc<AtomicStopSignal>>) -> BistreResult<()> {
    if cancel_flag.is_some_and(|flag| flag.is_stopped()) {
        return Err(crate::tool_spill::err_stream("cancelled"));
    }
    Ok(())
}

fn check_search_status(status: u16) -> BistreResult<()> {
    if status == 429 {
        return Err(BistreError::new(DiagnosticKey::ProviderRateLimited));
    }
    if !(200..300).contains(&status) {
        return Err(BistreError::with_detail(
            DiagnosticKey::ProviderRequestFailed,
            "web_search_http_error",
        ));
    }
    Ok(())
}

fn validate_outbound_url(
    url: &str,
    expected_host: Option<&str>,
    host_scope: &NetworkHostScope,
) -> BistreResult<Url> {
    let parsed = bistre_platform::net::parse_http_url_without_credentials(
        url,
        "invalid_url",
        DiagnosticKey::NetworkDestinationBlocked,
        "scheme",
    )
    .map_err(|err| {
        if err.key == DiagnosticKey::InvalidInput {
            BistreError::with_detail(DiagnosticKey::NetworkDestinationBlocked, "invalid_url")
        } else {
            err
        }
    })?;
    if let Some(expected) = expected_host
        && !parsed
            .host_str()
            .is_some_and(|actual| actual.eq_ignore_ascii_case(expected))
    {
        return Err(BistreError::with_detail(
            DiagnosticKey::NetworkDestinationBlocked,
            "search_host_mismatch",
        ));
    }
    let host_allowed = NetworkHostScope::extract_url_host(parsed.as_str())
        .is_some_and(|host| host_scope.allows_host(&host));
    if !host_allowed {
        return Err(BistreError::with_detail(
            DiagnosticKey::NetworkDestinationBlocked,
            "capability_host_denied",
        ));
    }
    Ok(parsed)
}

#[cfg(test)]
async fn fetch_search_body(
    web: &PublicWebTransport,
    url: &str,
    host_scope: &NetworkHostScope,
) -> BistreResult<String> {
    fetch_search_body_with_limits(web, url, None, host_scope, SearchLimits::default(), None).await
}

async fn fetch_search_body_with_limits(
    web: &PublicWebTransport,
    url: &str,
    expected_host: Option<&str>,
    host_scope: &NetworkHostScope,
    limits: SearchLimits,
    cancel_flag: Option<&Arc<AtomicStopSignal>>,
) -> BistreResult<String> {
    check_cancelled(cancel_flag)?;
    let parsed = validate_outbound_url(url, expected_host, host_scope)?;
    let max_bytes = limits.max_bytes.clamp(1, SEARCH_MAX_BYTES);
    let fetch_fut = tokio::time::timeout(
        limits.timeout,
        fetch_validated_url(web, &parsed, host_scope, limits.timeout, max_bytes),
    );
    let outcome = match cancel_flag {
        Some(flag) => {
            tokio::select! {
                biased;
                () = crate::providers::until_cancelled(flag) => {
                    return Err(crate::tool_spill::err_stream("cancelled"));
                }
                res = fetch_fut => res,
            }
        }
        None => fetch_fut.await,
    };
    outcome.map_err(|_| {
        BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "web_search_timeout")
    })?
}

async fn fetch_validated_url(
    web: &PublicWebTransport,
    parsed: &Url,
    host_scope: &NetworkHostScope,
    timeout: Duration,
    max_bytes: usize,
) -> BistreResult<String> {
    if is_loopback_url(parsed.as_str()) {
        let client = loopback_client(timeout, timeout)?;
        let resp = client
            .get(parsed.as_str())
            .timeout(timeout)
            .send()
            .await
            .map_err(|_| {
                BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "search_http")
            })?;
        check_search_status(resp.status().as_u16())?;
        let fetched =
            bistre_platform::ssrf::read_capped_mode(resp, parsed.as_str(), max_bytes, false)
                .await?;
        return Ok(String::from_utf8_lossy(&fetched.body).into_owned());
    }
    let headers = HeaderMap::new();
    let fetched = web
        .get_with_headers(parsed.as_str(), &headers, max_bytes, host_scope)
        .await?;
    check_search_status(fetched.status)?;
    Ok(String::from_utf8_lossy(&fetched.body).into_owned())
}

fn format_hits(query: &str, hits: &[SearchHit]) -> String {
    if hits.is_empty() {
        return format!("No web search results found for '{query}'.");
    }
    let mut lines = Vec::new();
    for (idx, hit) in hits.iter().enumerate() {
        lines.push(format!("{}. {}: {}", idx + 1, hit.title, hit.url));
        if !hit.snippet.is_empty() {
            lines.push(format!("   {}", hit.snippet));
        }
    }
    lines.join("\n")
}

#[cfg(test)]
#[path = "web_search_tests.rs"]
mod web_search_tests;
