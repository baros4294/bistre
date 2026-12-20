//! Keyless universal web search router (`Free` cascade: Exa keyless MCP -> Tavily keyless REST
//! -> public `SearXNG` pool -> paced `DuckDuckGo` HTML, plus self-hosted `SearXNG`, Custom URL,
//! and legacy `DuckDuckGo` compatibility with bot-challenge detection).

use std::collections::{HashMap, VecDeque};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, ToolRiskTier, lock_or_recover};
use reqwest::Method;
use reqwest::header::{ACCEPT, HeaderMap, HeaderValue};
use serde_json::json;

use crate::http_clients::{loopback_client, read_body_capped};
use crate::net::is_loopback_url;
use crate::ssrf::{PublicFetch, PublicWebTransport};
use crate::tools::ToolExecutionOutput;
use crate::web_search_parse::{
    ExaParseResult, format_hits, is_bot_challenge, parse_custom_json, parse_ddg_html,
    parse_exa_mcp_response, parse_searx_directory, parse_searxng_json, parse_tavily_json,
};
use crate::web_tools::strip_html_tags;

const EXA_MCP_URL: &str = "https://mcp.exa.ai/mcp";
const TAVILY_SEARCH_URL: &str = "https://api.tavily.com/search";
const SEARX_DIRECTORY_URL: &str = "https://searx.space/data/instances.json";
const DDG_HTML_BASE: &str = "https://html.duckduckgo.com/html/";
const DDG_LITE_BASE: &str = "https://lite.duckduckgo.com/lite/";

const SEARX_DIRECTORY_MAX_BYTES: usize = 2 * 1024 * 1024;
const SEARCH_RESPONSE_MAX_BYTES: usize = 512 * 1024;
const PROVIDER_REQUEST_TIMEOUT: Duration = Duration::from_secs(8);
const SEARX_PROBE_TIMEOUT: Duration = Duration::from_secs(4);
const SEARX_CACHE_TTL: Duration = Duration::from_hours(6);
const PROVIDER_RATE_LIMIT_COOLDOWN: Duration = Duration::from_secs(60);
const PROVIDER_ERROR_COOLDOWN: Duration = Duration::from_mins(15);
const MAX_SEARX_ATTEMPTS: usize = 3;
const MAX_COOLDOWN_ENTRIES: usize = 128;
const MAX_SEARCH_CACHE_ENTRIES: usize = 64;
const SEARCH_CACHE_TTL: Duration = Duration::from_secs(600);
const DDG_MIN_SPACING: Duration = Duration::from_millis(1_200);

/// Parsed search backend selected from `agent.web_search`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum WebSearchBackend {
    /// Free keyless universal cascade: Exa MCP -> Tavily REST -> public `SearXNG` -> paced DDG.
    Auto,
    /// User-configured `SearXNG` instance (`http://127.0.0.1:...` loopback or public HTTPS).
    Searxng(String),
    /// Legacy `"duckduckgo"` setting: paced DDG HTML, falling back to Free cascade on bot wall.
    DuckDuckGo,
    /// Custom HTTP(S) URL or `{query}` template (public or loopback; JSON or HTML).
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
        if clean.is_empty() || clean.eq_ignore_ascii_case("auto") {
            return Ok(Self::Auto);
        }
        if clean.eq_ignore_ascii_case("duckduckgo") {
            return Ok(Self::DuckDuckGo);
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
    let invalid =
        || BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_search_endpoint");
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
    let path = if clean.ends_with("/search") {
        clean
    } else {
        &format!("{clean}/search")
    };
    format!("{path}?q={encoded_query}&format=json")
}

#[derive(Default)]
struct SearchCacheState {
    order: VecDeque<String>,
    entries: HashMap<String, (Instant, &'static str, Vec<SearchHit>)>,
}

fn search_cache() -> &'static Mutex<SearchCacheState> {
    static CACHE: OnceLock<Mutex<SearchCacheState>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(SearchCacheState::default()))
}

fn cache_lookup(key: &str) -> Option<(&'static str, Vec<SearchHit>)> {
    let mut guard = lock_or_recover(search_cache(), "web_search_cache");
    let now = Instant::now();
    if let Some((stored_at, src, hits)) = guard.entries.get(key) {
        if now.duration_since(*stored_at) < SEARCH_CACHE_TTL {
            return Some((*src, hits.clone()));
        }
        guard.entries.remove(key);
        guard.order.retain(|k| k != key);
    }
    None
}

fn cache_store(key: String, source: &'static str, hits: &[SearchHit]) {
    if hits.is_empty() {
        return;
    }
    let mut guard = lock_or_recover(search_cache(), "web_search_cache");
    let now = Instant::now();
    guard.order.retain(|k| k != &key);
    while guard.order.len() >= MAX_SEARCH_CACHE_ENTRIES {
        if let Some(evicted) = guard.order.pop_front() {
            guard.entries.remove(&evicted);
        }
    }
    guard.order.push_back(key.clone());
    guard.entries.insert(key, (now, source, hits.to_vec()));
}

fn provider_cooldowns() -> &'static Mutex<HashMap<&'static str, Instant>> {
    static COOLDOWNS: OnceLock<Mutex<HashMap<&'static str, Instant>>> = OnceLock::new();
    COOLDOWNS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn is_provider_cooling_down(provider: &'static str) -> bool {
    let mut guard = lock_or_recover(provider_cooldowns(), "search_provider_cooldowns");
    let now = Instant::now();
    guard.retain(|_, until| *until > now);
    guard.contains_key(provider)
}

fn mark_provider_cooldown(provider: &'static str, duration: Duration) {
    let mut guard = lock_or_recover(provider_cooldowns(), "search_provider_cooldowns");
    let now = Instant::now();
    guard.retain(|_, until| *until > now);
    guard.insert(provider, now + duration);
}

fn cooldown_for_status(status: u16, headers: &HeaderMap) -> Duration {
    if status == 429 {
        if let Some(val) = headers.get(reqwest::header::RETRY_AFTER)
            && let Ok(raw) = val.to_str()
            && let Ok(secs) = raw.trim().parse::<u64>()
        {
            return Duration::from_secs(secs.clamp(5, 900));
        }
        return PROVIDER_RATE_LIMIT_COOLDOWN;
    }
    PROVIDER_ERROR_COOLDOWN
}

fn search_output(
    ok: bool,
    summary: String,
    output_text: String,
    started: Instant,
) -> ToolExecutionOutput {
    ToolExecutionOutput {
        tool_name: "web_search".to_owned(),
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        ok,
        summary,
        output_text,
        diff_text: None,
        checkpoint_id: None,
        duration_ms: i64::try_from(started.elapsed().as_millis()).unwrap_or(0),
        media_attachments: Vec::new(),
    }
}

/// Executes a keyless web search using the configured backend behind a bounded 10-minute cache.
pub(crate) async fn execute_search(
    web: &PublicWebTransport,
    query: &str,
    max_results: usize,
    endpoint: &str,
) -> BistreResult<ToolExecutionOutput> {
    let started = Instant::now();
    let clean_query = query.trim();
    if clean_query.is_empty() {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "empty_search_query",
        ));
    }
    let limit = max_results.clamp(1, 10);
    let encoded = encode_query_component(clean_query);
    let backend = WebSearchBackend::parse(endpoint)?;
    let is_auto = matches!(backend, WebSearchBackend::Auto);
    let cache_key = format!("{endpoint}|{limit}|{}", clean_query.to_ascii_lowercase());
    if is_auto && let Some((src, cached_hits)) = cache_lookup(&cache_key) {
        let n = cached_hits.len();
        let summary = format!("search `{clean_query}` ({n} cached results via {src})");
        return Ok(search_output(
            true,
            summary,
            format_hits(&cached_hits),
            started,
        ));
    }

    let (source_label, hits, raw_fallback) = match backend {
        WebSearchBackend::Auto => run_free_cascade(web, clean_query, &encoded, limit).await,
        WebSearchBackend::Searxng(base) => {
            let url = build_searxng_url(&base, &encoded);
            let fetched = fetch_public_or_loopback(web, &url, &json_headers()).await?;
            let body_str = String::from_utf8_lossy(&fetched.body);
            check_endpoint_status(fetched.status, &body_str)?;
            ("searxng", parse_searxng_json(&fetched.body, limit), None)
        }
        WebSearchBackend::DuckDuckGo => {
            run_ddg_with_free_fallback(web, clean_query, &encoded, limit).await
        }
        WebSearchBackend::Custom(template) => {
            let url = crate::agent_context::build_web_search_url(&template, &encoded)?;
            let fetched = fetch_public_or_loopback(web, &url, &json_headers()).await?;
            let body_str = String::from_utf8_lossy(&fetched.body);
            check_endpoint_status(fetched.status, &body_str)?;
            let mut hits = parse_custom_json(&fetched.body, limit);
            if hits.is_empty() {
                hits = parse_ddg_html(&body_str, limit);
            }
            let fallback = if hits.is_empty() {
                let clean: String = strip_html_tags(&body_str).chars().take(4_000).collect();
                (!clean.is_empty()).then_some(clean)
            } else {
                None
            };
            ("custom", hits, fallback)
        }
    };

    if is_auto && !hits.is_empty() {
        cache_store(cache_key, source_label, &hits);
    }
    let count = hits.len();
    let ok = count > 0 || raw_fallback.as_deref().is_some_and(|s| !s.is_empty());
    let output_text = if count > 0 {
        format_hits(&hits)
    } else if let Some(text) = raw_fallback {
        text
    } else {
        format!("No search results found for `{clean_query}` ({source_label}).")
    };
    let summary = format!("search `{clean_query}` ({count} results via {source_label})");
    Ok(search_output(ok, summary, output_text, started))
}

fn check_endpoint_status(status: u16, body: &str) -> BistreResult<()> {
    if is_bot_challenge(status, body) {
        return Err(BistreError::with_detail(
            DiagnosticKey::ProviderRateLimited,
            "search_rate_limited",
        ));
    }
    if !(200..300).contains(&status) {
        return Err(BistreError::with_detail(
            DiagnosticKey::ProviderRequestFailed,
            "web_search_http_error",
        ));
    }
    Ok(())
}

async fn run_keyless_non_ddg(
    web: &PublicWebTransport,
    clean_query: &str,
    encoded_query: &str,
    limit: usize,
) -> Option<(&'static str, Vec<SearchHit>)> {
    if !is_provider_cooling_down("exa") {
        let hits = query_exa_mcp(web, clean_query, limit).await;
        if !hits.is_empty() {
            return Some(("exa", hits));
        }
    }
    if !is_provider_cooling_down("tavily") {
        let hits = query_tavily_keyless(web, clean_query, limit).await;
        if !hits.is_empty() {
            return Some(("tavily", hits));
        }
    }
    let searx_hits = query_public_searxng_pool(web, encoded_query, limit).await;
    (!searx_hits.is_empty()).then_some(("searxng", searx_hits))
}

async fn run_free_cascade(
    web: &PublicWebTransport,
    clean_query: &str,
    encoded_query: &str,
    limit: usize,
) -> (&'static str, Vec<SearchHit>, Option<String>) {
    if let Some((src, hits)) = run_keyless_non_ddg(web, clean_query, encoded_query, limit).await {
        return (src, hits, None);
    }
    if let Some(ddg_hits) = query_ddg_paced(web, encoded_query, limit).await
        && !ddg_hits.is_empty()
    {
        return ("duckduckgo", ddg_hits, None);
    }
    ("free", Vec::new(), None)
}

async fn run_ddg_with_free_fallback(
    web: &PublicWebTransport,
    clean_query: &str,
    encoded_query: &str,
    limit: usize,
) -> (&'static str, Vec<SearchHit>, Option<String>) {
    if let Some(ddg_hits) = query_ddg_paced(web, encoded_query, limit).await
        && !ddg_hits.is_empty()
    {
        return ("duckduckgo", ddg_hits, None);
    }
    if let Some((src, hits)) = run_keyless_non_ddg(web, clean_query, encoded_query, limit).await {
        return (src, hits, None);
    }
    ("duckduckgo", Vec::new(), None)
}

async fn query_exa_mcp(
    web: &PublicWebTransport,
    clean_query: &str,
    limit: usize,
) -> Vec<SearchHit> {
    let mut headers = HeaderMap::new();
    headers.insert(
        ACCEPT,
        HeaderValue::from_static("application/json, text/event-stream"),
    );
    let payload = json!({
        "jsonrpc": "2.0", "id": 1, "method": "tools/call",
        "params": {
            "name": "web_search_exa",
            "arguments": { "query": clean_query, "numResults": limit }
        }
    });
    let req = web.send_json(
        Method::POST,
        EXA_MCP_URL,
        headers,
        &payload,
        SEARCH_RESPONSE_MAX_BYTES,
    );
    let Ok(Ok((status, resp_headers, body))) =
        tokio::time::timeout(PROVIDER_REQUEST_TIMEOUT, req).await
    else {
        return Vec::new();
    };
    if !status.is_success() {
        mark_provider_cooldown("exa", cooldown_for_status(status.as_u16(), &resp_headers));
        return Vec::new();
    }
    match parse_exa_mcp_response(&body, limit) {
        ExaParseResult::Hits(hits) => hits,
        ExaParseResult::Error => {
            mark_provider_cooldown("exa", PROVIDER_ERROR_COOLDOWN);
            Vec::new()
        }
        ExaParseResult::Empty => Vec::new(),
    }
}

async fn query_tavily_keyless(
    web: &PublicWebTransport,
    clean_query: &str,
    limit: usize,
) -> Vec<SearchHit> {
    let mut headers = json_headers();
    headers.insert("X-Tavily-Access-Mode", HeaderValue::from_static("keyless"));
    let payload = json!({ "query": clean_query, "max_results": limit });
    let req = web.send_json(
        Method::POST,
        TAVILY_SEARCH_URL,
        headers,
        &payload,
        SEARCH_RESPONSE_MAX_BYTES,
    );
    let Ok(Ok((status, resp_headers, body))) =
        tokio::time::timeout(PROVIDER_REQUEST_TIMEOUT, req).await
    else {
        return Vec::new();
    };
    if !status.is_success() {
        mark_provider_cooldown(
            "tavily",
            cooldown_for_status(status.as_u16(), &resp_headers),
        );
        return Vec::new();
    }
    parse_tavily_json(&body, limit)
}

async fn probe_one_searx(
    web: &PublicWebTransport,
    base: &str,
    encoded_query: &str,
    limit: usize,
) -> Option<Vec<SearchHit>> {
    let url = build_searxng_url(base, encoded_query);
    let headers = json_headers();
    let req = web.get_with_headers(&url, &headers, SEARCH_RESPONSE_MAX_BYTES);
    let Ok(Ok(fetched)) = tokio::time::timeout(SEARX_PROBE_TIMEOUT, req).await else {
        return None;
    };
    if !(200..300).contains(&fetched.status) {
        mark_searx_failed(base);
        return None;
    }
    let hits = parse_searxng_json(&fetched.body, limit);
    if hits.is_empty() {
        mark_searx_failed(base);
        None
    } else {
        promote_searx_host(base);
        Some(hits)
    }
}

async fn query_public_searxng_pool(
    web: &PublicWebTransport,
    encoded_query: &str,
    limit: usize,
) -> Vec<SearchHit> {
    let candidates = load_searx_candidates(web).await;
    if let [first, second, rest @ ..] = candidates.as_slice() {
        let (a, b) = tokio::join!(
            probe_one_searx(web, first, encoded_query, limit),
            probe_one_searx(web, second, encoded_query, limit),
        );
        if let Some(hits) = a.or(b) {
            return hits;
        }
        if let Some(third) = rest.first()
            && let Some(hits) = probe_one_searx(web, third, encoded_query, limit).await
        {
            return hits;
        }
        return Vec::new();
    }
    for base in candidates {
        if let Some(hits) = probe_one_searx(web, &base, encoded_query, limit).await {
            return hits;
        }
    }
    Vec::new()
}

async fn pace_ddg_request() {
    static DDG_GATE: OnceLock<tokio::sync::Mutex<Option<Instant>>> = OnceLock::new();
    let mut last = DDG_GATE
        .get_or_init(|| tokio::sync::Mutex::new(None))
        .lock()
        .await;
    if let Some(prev) = *last {
        let elapsed = prev.elapsed();
        if elapsed < DDG_MIN_SPACING {
            tokio::time::sleep(DDG_MIN_SPACING.saturating_sub(elapsed)).await;
        }
    }
    *last = Some(Instant::now());
}

async fn query_ddg_paced(
    web: &PublicWebTransport,
    encoded_query: &str,
    limit: usize,
) -> Option<Vec<SearchHit>> {
    if is_provider_cooling_down("duckduckgo") {
        return None;
    }
    let mut headers = HeaderMap::new();
    let accept = "text/html,application/xhtml+xml;q=0.9,*/*;q=0.8";
    headers.insert(ACCEPT, HeaderValue::from_static(accept));
    let mut challenged = false;
    for base in [DDG_HTML_BASE, DDG_LITE_BASE] {
        pace_ddg_request().await;
        let url = format!("{base}?q={encoded_query}");
        let req = web.get_with_headers(&url, &headers, SEARCH_RESPONSE_MAX_BYTES);
        let Ok(Ok(fetched)) = tokio::time::timeout(PROVIDER_REQUEST_TIMEOUT, req).await else {
            continue;
        };
        let body = String::from_utf8_lossy(&fetched.body);
        if is_bot_challenge(fetched.status, &body) {
            challenged = true;
            tracing::info!(
                status = fetched.status,
                base,
                "duckduckgo challenge; trying fallback"
            );
            continue;
        }
        if (200..300).contains(&fetched.status) {
            let hits = parse_ddg_html(&body, limit);
            if !hits.is_empty() {
                return Some(hits);
            }
        }
    }
    if challenged {
        mark_provider_cooldown("duckduckgo", PROVIDER_RATE_LIMIT_COOLDOWN);
    }
    None
}

async fn fetch_public_or_loopback(
    web: &PublicWebTransport,
    url: &str,
    headers: &HeaderMap,
) -> BistreResult<PublicFetch> {
    if !is_loopback_url(url) {
        return web
            .get_with_headers(url, headers, SEARCH_RESPONSE_MAX_BYTES)
            .await;
    }
    let req_err = |d| BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, d);
    let client = loopback_client(Duration::from_secs(5), Duration::from_secs(20))?;
    let resp = client
        .get(url)
        .headers(headers.clone())
        .send()
        .await
        .map_err(|_| req_err("web_search"))?;
    let status = resp.status().as_u16();
    let content_type = resp
        .headers()
        .get(reqwest::header::CONTENT_TYPE)
        .and_then(|v| match v.to_str() {
            Ok(s) => Some(s.to_owned()),
            Err(_) => None,
        })
        .unwrap_or_default();
    let body = read_body_capped(
        resp,
        SEARCH_RESPONSE_MAX_BYTES,
        req_err("web_search_body"),
        req_err("web_search_too_large"),
    )
    .await?;
    Ok(PublicFetch {
        final_url: url.to_owned(),
        status,
        content_type,
        body,
        truncated: false,
    })
}

fn json_headers() -> HeaderMap {
    let mut headers = HeaderMap::new();
    headers.insert(ACCEPT, HeaderValue::from_static("application/json"));
    headers
}

#[derive(Default)]
struct SearxPoolState {
    instances: Vec<String>,
    fetched_at: Option<Instant>,
    cursor: usize,
    cooldowns: HashMap<String, Instant>,
}

fn searx_pool() -> &'static Mutex<SearxPoolState> {
    static POOL: OnceLock<Mutex<SearxPoolState>> = OnceLock::new();
    POOL.get_or_init(|| Mutex::new(SearxPoolState::default()))
}

async fn load_searx_candidates(web: &PublicWebTransport) -> Vec<String> {
    let now = Instant::now();
    let needs_refresh = {
        let guard = lock_or_recover(searx_pool(), "searx_pool");
        guard
            .fetched_at
            .is_none_or(|t| now.duration_since(t) >= SEARX_CACHE_TTL)
            || guard.instances.is_empty()
    };

    if needs_refresh
        && let Ok(fetched) = web
            .get_with_headers(
                SEARX_DIRECTORY_URL,
                &json_headers(),
                SEARX_DIRECTORY_MAX_BYTES,
            )
            .await
        && (200..300).contains(&fetched.status)
    {
        let parsed = parse_searx_directory(&fetched.body);
        if !parsed.is_empty() {
            let mut guard = lock_or_recover(searx_pool(), "searx_pool");
            guard.instances = parsed;
            guard.fetched_at = Some(Instant::now());
        }
    }

    let mut guard = lock_or_recover(searx_pool(), "searx_pool");
    let now = Instant::now();
    guard.cooldowns.retain(|_, until| *until > now);
    if guard.instances.is_empty() {
        return Vec::new();
    }
    let len = guard.instances.len();
    let start = guard.cursor % len;
    guard.cursor = guard.cursor.wrapping_add(1);
    (0..len)
        .filter_map(|off| guard.instances.get((start + off) % len))
        .filter(|host| !guard.cooldowns.contains_key(*host))
        .take(MAX_SEARX_ATTEMPTS)
        .cloned()
        .collect()
}

fn promote_searx_host(base_url: &str) {
    let mut guard = lock_or_recover(searx_pool(), "searx_pool");
    if let Some(pos) = guard.instances.iter().position(|u| u == base_url)
        && pos > 0
    {
        let host = guard.instances.remove(pos);
        guard.instances.insert(0, host);
        guard.cursor = 0;
    }
}

fn mark_searx_failed(base_url: &str) {
    let mut guard = lock_or_recover(searx_pool(), "searx_pool");
    let now = Instant::now();
    guard.cooldowns.retain(|_, until| *until > now);
    if guard.cooldowns.len() >= MAX_COOLDOWN_ENTRIES
        && let Some(oldest) = guard
            .cooldowns
            .iter()
            .min_by_key(|(_, until)| **until)
            .map(|(k, _)| k.clone())
    {
        guard.cooldowns.remove(&oldest);
    }
    guard
        .cooldowns
        .insert(base_url.to_owned(), now + PROVIDER_ERROR_COOLDOWN);
}

#[cfg(test)]
mod tests {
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
}
