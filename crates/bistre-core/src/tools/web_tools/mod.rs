//! The `web_fetch` and `web_search` tools.
//!
//! `web_fetch` enforces typed URL/SSRF/scope/size/timeout/MIME boundaries, negotiates
//! `text/markdown` first, rejects raw binary or mislabeled binary bodies fail-closed, extracts
//! main-content Markdown from HTML, supports mid-fetch cancellation, and caps output with
//! head + tail truncation.

mod body;
mod html_scan;
mod markdown;

#[cfg(test)]
mod tests;

use std::sync::Arc;
use std::time::{Duration, Instant};

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, NetworkHostScope, ToolRiskTier};

use crate::providers::AtomicStopSignal;
use crate::tools::ToolExecutionOutput;
use bistre_platform::http_types::{ACCEPT, HeaderMap, HeaderValue};

#[cfg(any(feature = "desktop-host", test))]
pub(crate) use body::truncate_head_tail;
#[cfg(test)]
use html_scan::extract_html_title;
pub(crate) use html_scan::{decode_html_entities, strip_html_tags};
#[cfg(test)]
use markdown::html_to_markdown;

/// Maximum bytes read from the network for one `web_fetch` (socket-level stream cap).
pub(crate) const MAX_WEB_FETCH_NETWORK_BYTES: usize = 2 * 1024 * 1024;
/// Maximum readable text returned directly to the model from one `web_fetch` (24 KiB).
pub(crate) const MAX_WEB_FETCH_TEXT_BYTES: usize = 24 * 1024;
/// Maximum byte length accepted for a `web_fetch` URL before parsing.
pub(crate) const MAX_WEB_FETCH_URL_BYTES: usize = 8 * 1024;
/// Default wall-clock timeout for a single `web_fetch` request (including redirect hops).
pub(crate) const DEFAULT_WEB_FETCH_TIMEOUT: Duration = Duration::from_secs(30);

const WEB_FETCH_ACCEPT_HEADER: &str =
    "text/markdown, text/html;q=0.9, text/plain;q=0.8, application/json;q=0.7";

/// Typed URL validated against syntax, control-character, credential, SSRF, and host-scope rules.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct ValidatedFetchUrl {
    normalized: String,
}

impl ValidatedFetchUrl {
    /// Parses and validates `raw` against public-web SSRF and `host_scope` boundaries.
    pub(crate) fn parse(raw: &str, host_scope: &NetworkHostScope) -> BistreResult<Self> {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "Web fetch rejected: URL is empty. Provide a valid public http:// or https:// URL.",
            ));
        }
        if trimmed.len() > MAX_WEB_FETCH_URL_BYTES {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "Web fetch rejected: URL exceeds 8192-byte limit. Shorten the URL or remove excess query parameters.",
            ));
        }
        if trimmed.chars().any(char::is_control) {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "Web fetch rejected: URL contains control characters. Remove newlines or control bytes and retry.",
            ));
        }
        let parsed = bistre_platform::ssrf::validate_public_url_for_scope(trimmed, host_scope)?;
        Ok(Self {
            normalized: parsed.to_string(),
        })
    }

    pub(crate) fn as_str(&self) -> &str {
        &self.normalized
    }
}

/// Bounded transport and rendering limits for one `web_fetch` invocation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct FetchLimits {
    pub(crate) max_network_bytes: usize,
    pub(crate) max_text_bytes: usize,
    pub(crate) timeout: Duration,
}

impl Default for FetchLimits {
    fn default() -> Self {
        Self {
            max_network_bytes: MAX_WEB_FETCH_NETWORK_BYTES,
            max_text_bytes: MAX_WEB_FETCH_TEXT_BYTES,
            timeout: DEFAULT_WEB_FETCH_TIMEOUT,
        }
    }
}

impl FetchLimits {
    pub(crate) fn validate(self) -> BistreResult<Self> {
        if self.max_network_bytes == 0 || self.max_network_bytes > MAX_WEB_FETCH_NETWORK_BYTES {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "Web fetch rejected: network byte limit is out of bounds. Use a cap between 1 and 2097152 bytes.",
            ));
        }
        if self.max_text_bytes == 0 || self.max_text_bytes > MAX_WEB_FETCH_TEXT_BYTES {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "Web fetch rejected: text byte limit is out of bounds. Use a cap between 1 and 24576 bytes.",
            ));
        }
        if self.timeout.is_zero() || self.timeout > Duration::from_secs(120) {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "Web fetch rejected: timeout is out of bounds. Use a timeout between 1 ms and 120 s.",
            ));
        }
        Ok(self)
    }
}

fn build_fetch_headers() -> HeaderMap {
    let mut headers = HeaderMap::new();
    headers.insert(ACCEPT, HeaderValue::from_static(WEB_FETCH_ACCEPT_HEADER));
    headers
}

fn build_fetch_output(
    started: Instant,
    fetched: &bistre_platform::ssrf::PublicFetch,
    max_text_bytes: usize,
) -> ToolExecutionOutput {
    let rendered = body::format_fetched_body_with_cap(
        &fetched.content_type,
        &fetched.final_url,
        &fetched.body,
        fetched.truncated,
        max_text_bytes,
    );
    let url_out = &fetched.final_url;
    ToolExecutionOutput::simple(
        "web_fetch",
        ToolRiskTier::Tier2ExternalSideEffect,
        (200..300).contains(&fetched.status),
        format!("fetch {url_out} ({})", fetched.status),
        crate::tools::untrusted::wrap_untrusted(&format!("web_fetch:{url_out}"), &rendered),
    )
    .with_duration(started)
}

/// Fetches a public HTTP(S) URL through `PublicWebTransport` (public-IP pinning, validated
/// redirects, streamed body cap, bounded timeout) and returns clean Markdown or text.
pub(crate) async fn tool_web_fetch(
    web: &bistre_platform::ssrf::PublicWebTransport,
    url: &str,
    host_scope: &NetworkHostScope,
) -> BistreResult<ToolExecutionOutput> {
    fetch_with_limits(web, url, host_scope, FetchLimits::default(), None).await
}

/// Fetches a public HTTP(S) URL with explicit limits and optional mid-fetch cancellation.
pub(crate) async fn fetch_with_limits(
    web: &bistre_platform::ssrf::PublicWebTransport,
    url: &str,
    host_scope: &NetworkHostScope,
    limits: FetchLimits,
    cancel_flag: Option<&Arc<AtomicStopSignal>>,
) -> BistreResult<ToolExecutionOutput> {
    if cancel_flag.is_some_and(|flag| flag.is_stopped()) {
        return Err(crate::tool_spill::err_stream("cancelled"));
    }
    let started = Instant::now();
    let validated = ValidatedFetchUrl::parse(url, host_scope)?;
    let limits = limits.validate()?;
    let headers = build_fetch_headers();
    let fetch_fut = tokio::time::timeout(
        limits.timeout,
        web.get_with_headers(
            validated.as_str(),
            &headers,
            limits.max_network_bytes,
            host_scope,
        ),
    );
    let fetched = match cancel_flag {
        Some(flag) => {
            tokio::select! {
                biased;
                () = crate::providers::until_cancelled(flag) => {
                    return Err(crate::tool_spill::err_stream("cancelled"));
                }
                res = fetch_fut => map_timeout_result(res)?,
            }
        }
        None => map_timeout_result(fetch_fut.await)?,
    };
    if cancel_flag.is_some_and(|flag| flag.is_stopped()) {
        return Err(crate::tool_spill::err_stream("cancelled"));
    }
    Ok(build_fetch_output(started, &fetched, limits.max_text_bytes))
}

fn map_timeout_result(
    res: Result<BistreResult<bistre_platform::ssrf::PublicFetch>, tokio::time::error::Elapsed>,
) -> BistreResult<bistre_platform::ssrf::PublicFetch> {
    res.map_err(|_| {
        BistreError::with_detail(
            DiagnosticKey::ProviderRequestFailed,
            "Web fetch timed out: remote host did not respond within the fetch deadline. Retry or target a faster endpoint.",
        )
    })?
}

/// Searches the public web (or a user-configured loopback `SearXNG`/custom endpoint) via
/// `web_search::tool_web_search`.
pub(crate) async fn tool_web_search_with_endpoint(
    web: &bistre_platform::ssrf::PublicWebTransport,
    query: &str,
    max_results: usize,
    endpoint: &str,
    host_scope: &NetworkHostScope,
) -> BistreResult<ToolExecutionOutput> {
    crate::web_search::tool_web_search(web, endpoint, query, max_results, host_scope).await
}
