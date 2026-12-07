//! Keyless OSS web search router (`Free (OSS)` cascade, self-hosted `SearXNG`, Custom URL,
//! and legacy `DuckDuckGo` compatibility with bot-challenge detection).

use std::collections::HashMap;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, ToolRiskTier, lock_or_recover};
use regex::Regex;
use reqwest::header::{ACCEPT, HeaderMap, HeaderValue};
use serde_json::Value;

use crate::http_clients::{loopback_client, read_body_capped};
use crate::net::is_loopback_url;
use crate::ssrf::{PublicFetch, PublicWebTransport};
use crate::tools::ToolExecutionOutput;
use crate::web_tools::{percent_decode_url, strip_html_tags};

const SEARX_DIRECTORY_URL: &str = "https://searx.space/data/instances.json";
const MARGINALIA_SEARCH_BASE: &str = "https://api2.marginalia-search.com/search";
const WIKIPEDIA_API_BASE: &str = "https://en.wikipedia.org/w/api.php";
const DDG_HTML_BASE: &str = "https://html.duckduckgo.com/html/";

const SEARX_DIRECTORY_MAX_BYTES: usize = 2 * 1024 * 1024;
const SEARCH_RESPONSE_MAX_BYTES: usize = 512 * 1024;
const SEARX_CACHE_TTL: Duration = Duration::from_hours(6);
const SEARX_HOST_COOLDOWN: Duration = Duration::from_mins(15);
const MAX_SEARX_POOL_SIZE: usize = 24;
const MAX_SEARX_ATTEMPTS: usize = 3;
const MAX_COOLDOWN_ENTRIES: usize = 128;
const DDG_MIN_SPACING: Duration = Duration::from_millis(1_200);
const MAX_SNIPPET_CHARS: usize = 220;

/// Parsed search backend selected from `agent.web_search`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum WebSearchBackend {
    /// Free keyless OSS cascade: live public `SearXNG` pool -> Marginalia + Wikipedia -> paced DDG.
    Auto,
    /// User-configured `SearXNG` instance (`http://127.0.0.1:...` loopback or public HTTPS).
    Searxng(String),
    /// Legacy `"duckduckgo"` setting: paced DDG HTML, falling back to OSS cascade on bot wall.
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
    let parsed = reqwest::Url::parse(raw.trim()).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_search_endpoint")
    })?;
    if !matches!(parsed.scheme(), "http" | "https") {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "invalid_search_endpoint",
        ));
    }
    Ok(())
}

/// Percent-encodes a query string for URL query parameters (`+` for spaces).
pub(crate) fn encode_query_component(raw: &str) -> String {
    raw.bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                (b as char).to_string()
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
        if with_q.contains("format=json") {
            with_q
        } else {
            format!("{with_q}&format=json")
        }
    } else if clean.ends_with("/search") {
        format!("{clean}?q={encoded_query}&format=json")
    } else {
        format!("{clean}/search?q={encoded_query}&format=json")
    }
}

/// Executes a keyless web search using the configured backend.
pub(crate) async fn execute_search(
    web: &PublicWebTransport,
    query: &str,
    max_results: usize,
    endpoint: &str,
) -> BistreResult<ToolExecutionOutput> {
    execute_search_with_topic(web, query, max_results, endpoint, None).await
}

/// Executes a keyless web search with optional topic focus (`general`, `code`, `papers`),
/// hedged parallel `SearXNG` racing, RRF fusion, and a bounded 10-minute in-memory LRU cache.
pub(crate) async fn execute_search_with_topic(
    web: &PublicWebTransport,
    query: &str,
    max_results: usize,
    endpoint: &str,
    topic: Option<&str>,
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
    let parsed_topic = crate::web_search_engines::SearchTopic::parse(topic);
    let cache_key = format!(
        "{endpoint}|{}|{limit}|{}",
        parsed_topic.as_str(),
        clean_query.to_ascii_lowercase()
    );
    if matches!(backend, WebSearchBackend::Auto)
        && let Some((src, cached_hits)) = crate::web_search_engines::cache_lookup(&cache_key)
    {
        return Ok(ToolExecutionOutput {
            tool_name: "web_search".to_owned(),
            risk_tier: ToolRiskTier::Tier0ReadOnly,
            ok: true,
            summary: format!(
                "search `{clean_query}` ({} cached results via {src})",
                cached_hits.len()
            ),
            output_text: format_hits(&cached_hits),
            diff_text: None,
            checkpoint_id: None,
            duration_ms: i64::try_from(started.elapsed().as_millis()).unwrap_or(0),
            media_attachments: Vec::new(),
        });
    }

    let is_auto = matches!(backend, WebSearchBackend::Auto);
    let (source_label, hits, raw_fallback) = match backend {
        WebSearchBackend::Auto => run_oss_cascade(web, &encoded, limit, parsed_topic).await,
        WebSearchBackend::Searxng(base) => {
            let url = build_searxng_url(&base, &encoded);
            let fetched = fetch_public_or_loopback(web, &url, &json_headers()).await?;
            if is_bot_challenge(fetched.status, &String::from_utf8_lossy(&fetched.body)) {
                return Err(BistreError::with_detail(
                    DiagnosticKey::ProviderRateLimited,
                    "search_rate_limited",
                ));
            }
            let hits = parse_searxng_json(&fetched.body, limit);
            ("searxng", hits, None)
        }
        WebSearchBackend::DuckDuckGo => run_ddg_with_oss_fallback(web, &encoded, limit).await,
        WebSearchBackend::Custom(template) => {
            let url = crate::agent_context::build_web_search_url(&template, &encoded)?;
            let fetched = fetch_public_or_loopback(web, &url, &json_headers()).await?;
            let body_str = String::from_utf8_lossy(&fetched.body);
            if is_bot_challenge(fetched.status, &body_str) {
                return Err(BistreError::with_detail(
                    DiagnosticKey::ProviderRateLimited,
                    "search_rate_limited",
                ));
            }
            let mut hits = parse_custom_json(&fetched.body, limit);
            if hits.is_empty() {
                hits = parse_ddg_html(&body_str, limit);
            }
            let fallback = if hits.is_empty() {
                Some(strip_html_tags(&body_str).chars().take(4_000).collect())
            } else {
                None
            };
            ("custom", hits, fallback)
        }
    };

    if is_auto && !hits.is_empty() {
        crate::web_search_engines::cache_store(cache_key, source_label, &hits);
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

    Ok(ToolExecutionOutput {
        tool_name: "web_search".to_owned(),
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        ok,
        summary: format!("search `{clean_query}` ({count} results via {source_label})"),
        output_text,
        diff_text: None,
        checkpoint_id: None,
        duration_ms: i64::try_from(started.elapsed().as_millis()).unwrap_or(0),
        media_attachments: Vec::new(),
    })
}

async fn run_oss_cascade(
    web: &PublicWebTransport,
    encoded_query: &str,
    limit: usize,
    topic: crate::web_search_engines::SearchTopic,
) -> (&'static str, Vec<SearchHit>, Option<String>) {
    if topic != crate::web_search_engines::SearchTopic::General {
        let topic_hits =
            crate::web_search_engines::query_structured_keyless(web, encoded_query, limit, topic)
                .await;
        if !topic_hits.is_empty() {
            return (topic.as_str(), topic_hits, None);
        }
    }

    let searx_hits = query_public_searxng_pool(web, encoded_query, limit).await;
    if !searx_hits.is_empty() {
        return ("searxng", searx_hits, None);
    }

    let (oss_hits, structured_hits) = tokio::join!(
        query_marginalia_and_wikipedia(web, encoded_query, limit),
        crate::web_search_engines::query_structured_keyless(web, encoded_query, limit, topic),
    );
    let fused = crate::web_search_engines::fuse_rrf(&[oss_hits, structured_hits], limit);
    if !fused.is_empty() {
        return ("oss", fused, None);
    }

    if let Some(ddg_hits) = query_ddg_paced(web, encoded_query, limit).await
        && !ddg_hits.is_empty()
    {
        return ("duckduckgo", ddg_hits, None);
    }
    ("oss", Vec::new(), None)
}

async fn run_ddg_with_oss_fallback(
    web: &PublicWebTransport,
    encoded_query: &str,
    limit: usize,
) -> (&'static str, Vec<SearchHit>, Option<String>) {
    if let Some(ddg_hits) = query_ddg_paced(web, encoded_query, limit).await
        && !ddg_hits.is_empty()
    {
        return ("duckduckgo", ddg_hits, None);
    }
    // DuckDuckGo returned a bot challenge or empty response: fall over to the keyless OSS cascade.
    let searx_hits = query_public_searxng_pool(web, encoded_query, limit).await;
    if !searx_hits.is_empty() {
        return ("searxng", searx_hits, None);
    }
    let oss_hits = query_marginalia_and_wikipedia(web, encoded_query, limit).await;
    ("oss", oss_hits, None)
}

async fn probe_one_searx(
    web: &PublicWebTransport,
    base: &str,
    encoded_query: &str,
    limit: usize,
) -> Option<Vec<SearchHit>> {
    let url = build_searxng_url(base, encoded_query);
    let headers = json_headers();
    let fetched = tokio::time::timeout(
        Duration::from_secs(4),
        web.get_with_headers(&url, &headers, SEARCH_RESPONSE_MAX_BYTES),
    )
    .await
    .ok()
    .and_then(Result::ok)?;
    if !(200..300).contains(&fetched.status) {
        mark_searx_failed(base);
        return None;
    }
    let hits = parse_searxng_json(&fetched.body, limit);
    if hits.is_empty() {
        mark_searx_failed(base);
        None
    } else {
        Some(hits)
    }
}

async fn query_public_searxng_pool(
    web: &PublicWebTransport,
    encoded_query: &str,
    limit: usize,
) -> Vec<SearchHit> {
    let candidates = load_searx_candidates(web).await;
    if candidates.len() >= 2 {
        let (a, b) = tokio::join!(
            probe_one_searx(web, &candidates[0], encoded_query, limit),
            probe_one_searx(web, &candidates[1], encoded_query, limit),
        );
        if let Some(hits) = a.or(b) {
            return hits;
        }
        if let Some(third) = candidates.get(2)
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

async fn query_marginalia_and_wikipedia(
    web: &PublicWebTransport,
    encoded_query: &str,
    limit: usize,
) -> Vec<SearchHit> {
    let mut marg_headers = json_headers();
    marg_headers.insert("api-key", HeaderValue::from_static("public"));
    let marg_url = format!("{MARGINALIA_SEARCH_BASE}?query={encoded_query}&count={limit}");
    let wiki_url = format!(
        "{WIKIPEDIA_API_BASE}?action=query&list=search&srsearch={encoded_query}&format=json&srlimit={limit}"
    );
    let wiki_headers = json_headers();

    let (marg_res, wiki_res) = tokio::join!(
        web.get_with_headers(&marg_url, &marg_headers, SEARCH_RESPONSE_MAX_BYTES),
        web.get_with_headers(&wiki_url, &wiki_headers, SEARCH_RESPONSE_MAX_BYTES),
    );

    let mut combined = Vec::new();
    if let Ok(fetched) = marg_res
        && (200..300).contains(&fetched.status)
    {
        combined.extend(parse_marginalia_json(&fetched.body, limit));
    }
    if combined.len() < limit
        && let Ok(fetched) = wiki_res
        && (200..300).contains(&fetched.status)
    {
        let room = limit.saturating_sub(combined.len());
        combined.extend(parse_wikipedia_json(&fetched.body, room));
    }
    combined.truncate(limit);
    combined
}

async fn query_ddg_paced(
    web: &PublicWebTransport,
    encoded_query: &str,
    limit: usize,
) -> Option<Vec<SearchHit>> {
    static DDG_GATE: OnceLock<tokio::sync::Mutex<Option<Instant>>> = OnceLock::new();
    let gate = DDG_GATE.get_or_init(|| tokio::sync::Mutex::new(None));
    let mut last = gate.lock().await;
    if let Some(prev) = *last {
        let elapsed = prev.elapsed();
        if elapsed < DDG_MIN_SPACING {
            tokio::time::sleep(DDG_MIN_SPACING.saturating_sub(elapsed)).await;
        }
    }
    *last = Some(Instant::now());
    drop(last);

    let url = format!("{DDG_HTML_BASE}?q={encoded_query}");
    let fetched = web.get(&url, SEARCH_RESPONSE_MAX_BYTES).await.ok()?;
    let body = String::from_utf8_lossy(&fetched.body);
    if is_bot_challenge(fetched.status, &body) {
        tracing::info!(
            status = fetched.status,
            "duckduckgo returned bot challenge; falling back to keyless OSS backends"
        );
        return None;
    }
    Some(parse_ddg_html(&body, limit))
}

async fn fetch_public_or_loopback(
    web: &PublicWebTransport,
    url: &str,
    headers: &HeaderMap,
) -> BistreResult<PublicFetch> {
    if is_loopback_url(url) {
        let client = loopback_client(Duration::from_secs(5), Duration::from_secs(20))?;
        let resp = client
            .get(url)
            .headers(headers.clone())
            .send()
            .await
            .map_err(|_| {
                BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "web_search")
            })?;
        let status = resp.status().as_u16();
        let content_type = resp
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .unwrap_or_default()
            .to_owned();
        let body = read_body_capped(
            resp,
            SEARCH_RESPONSE_MAX_BYTES,
            BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "web_search_body"),
            BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "web_search_too_large"),
        )
        .await?;
        return Ok(PublicFetch {
            final_url: url.to_owned(),
            status,
            content_type,
            body,
            truncated: false,
        });
    }
    web.get_with_headers(url, headers, SEARCH_RESPONSE_MAX_BYTES)
        .await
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
    let mut chosen = Vec::with_capacity(MAX_SEARX_ATTEMPTS);
    for offset in 0..len {
        let host = &guard.instances[(start + offset) % len];
        if !guard.cooldowns.contains_key(host) {
            chosen.push(host.clone());
            if chosen.len() >= MAX_SEARX_ATTEMPTS {
                break;
            }
        }
    }
    chosen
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
        .insert(base_url.to_owned(), now + SEARX_HOST_COOLDOWN);
}

/// Parses `https://searx.space/data/instances.json`, keeping healthy public HTTPS instances
/// sorted by lowest median search latency.
pub(crate) fn parse_searx_directory(body: &[u8]) -> Vec<String> {
    let Ok(Value::Object(root)) = serde_json::from_slice::<Value>(body) else {
        return Vec::new();
    };
    let Some(Value::Object(instances)) = root.get("instances") else {
        return Vec::new();
    };
    let mut ranked: Vec<(u64, String)> = Vec::new();
    for (url, meta) in instances {
        if !url.starts_with("https://") || url.contains('@') {
            continue;
        }
        let network = meta
            .get("network_type")
            .and_then(Value::as_str)
            .unwrap_or("normal");
        if network != "normal" {
            continue;
        }
        let status = meta
            .pointer("/http/status_code")
            .and_then(Value::as_u64)
            .unwrap_or(0);
        let has_http_err = meta.pointer("/http/error").is_some_and(|v| !v.is_null());
        if status != 200 || has_http_err {
            continue;
        }
        let latency_ms = meta
            .pointer("/timing/search/all/median")
            .and_then(Value::as_f64)
            .filter(|s| s.is_finite() && *s > 0.0 && *s < 5.0)
            .map_or(9_999, |secs| {
                #[expect(
                    clippy::cast_possible_truncation,
                    clippy::cast_sign_loss,
                    reason = "Bounded positive finite latency in (0.0, 5.0) seconds."
                )]
                let ms = (secs * 1000.0) as u64;
                ms
            });
        ranked.push((latency_ms, url.trim_end_matches('/').to_owned()));
    }
    ranked.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
    ranked
        .into_iter()
        .take(MAX_SEARX_POOL_SIZE)
        .map(|(_, url)| url)
        .collect()
}

/// Detects HTTP status codes and HTML/text markers indicating a bot challenge or CAPTCHA wall.
pub(crate) fn is_bot_challenge(status: u16, body: &str) -> bool {
    if matches!(status, 202 | 403 | 429) {
        return true;
    }
    let lower = body.to_ascii_lowercase();
    lower.contains("error-lite")
        || lower.contains("anomaly.js")
        || lower.contains("bots.html")
        || lower.contains("challenge-form")
        || lower.contains("please complete the following challenge")
        || (lower.contains("captcha") && lower.contains("robot"))
}

pub(crate) fn parse_searxng_json(body: &[u8], limit: usize) -> Vec<SearchHit> {
    let Ok(val) = serde_json::from_slice::<Value>(body) else {
        return Vec::new();
    };
    extract_array_hits(
        val.get("results").and_then(Value::as_array),
        "title",
        "url",
        "content",
        limit,
    )
}

pub(crate) fn parse_marginalia_json(body: &[u8], limit: usize) -> Vec<SearchHit> {
    let Ok(val) = serde_json::from_slice::<Value>(body) else {
        return Vec::new();
    };
    extract_array_hits(
        val.get("results").and_then(Value::as_array),
        "title",
        "url",
        "description",
        limit,
    )
}

pub(crate) fn parse_wikipedia_json(body: &[u8], limit: usize) -> Vec<SearchHit> {
    let Ok(val) = serde_json::from_slice::<Value>(body) else {
        return Vec::new();
    };
    let Some(items) = val.pointer("/query/search").and_then(Value::as_array) else {
        return Vec::new();
    };
    let mut hits = Vec::new();
    for item in items.iter().take(limit) {
        let title = item
            .get("title")
            .and_then(Value::as_str)
            .map_or_default(str::trim);
        if title.is_empty() {
            continue;
        }
        let slug = encode_query_component(&title.replace(' ', "_"));
        let snippet = item
            .get("snippet")
            .and_then(Value::as_str)
            .map_or_default(strip_html_tags);
        hits.push(SearchHit {
            title: title.to_owned(),
            url: format!("https://en.wikipedia.org/wiki/{slug}"),
            snippet: clip_snippet(&snippet),
        });
    }
    hits
}

pub(crate) fn parse_custom_json(body: &[u8], limit: usize) -> Vec<SearchHit> {
    let Ok(val) = serde_json::from_slice::<Value>(body) else {
        return Vec::new();
    };
    let searx = extract_array_hits(
        val.get("results").and_then(Value::as_array),
        "title",
        "url",
        "content",
        limit,
    );
    if !searx.is_empty() {
        return searx;
    }
    let desc_results = extract_array_hits(
        val.get("results").and_then(Value::as_array),
        "title",
        "url",
        "description",
        limit,
    );
    if !desc_results.is_empty() {
        return desc_results;
    }
    let organic = extract_array_hits(
        val.get("organic").and_then(Value::as_array),
        "title",
        "link",
        "snippet",
        limit,
    );
    if !organic.is_empty() {
        return organic;
    }
    let web_results = extract_array_hits(
        val.pointer("/web/results").and_then(Value::as_array),
        "title",
        "url",
        "description",
        limit,
    );
    if !web_results.is_empty() {
        return web_results;
    }
    parse_wikipedia_json(body, limit)
}

fn extract_array_hits(
    items: Option<&Vec<Value>>,
    title_key: &str,
    url_key: &str,
    snippet_key: &str,
    limit: usize,
) -> Vec<SearchHit> {
    let Some(items) = items else {
        return Vec::new();
    };
    let mut hits = Vec::new();
    for item in items {
        if hits.len() >= limit {
            break;
        }
        let title = item
            .get(title_key)
            .and_then(Value::as_str)
            .map_or_default(strip_html_tags);
        let url = item
            .get(url_key)
            .and_then(Value::as_str)
            .map_or_default(str::trim);
        if title.is_empty() || url.is_empty() {
            continue;
        }
        let snippet = item
            .get(snippet_key)
            .and_then(Value::as_str)
            .map_or_default(strip_html_tags);
        hits.push(SearchHit {
            title,
            url: url.to_owned(),
            snippet: clip_snippet(&snippet),
        });
    }
    hits
}

pub(crate) fn parse_ddg_html(body: &str, limit: usize) -> Vec<SearchHit> {
    let mut hits = Vec::new();
    let Ok(link_re) =
        Regex::new(r#"(?is)<a[^>]*class="result__a"[^>]*href="([^"]+)"[^>]*>(.*?)</a>"#)
    else {
        return hits;
    };
    for cap in link_re.captures_iter(body) {
        if hits.len() >= limit {
            break;
        }
        let raw_href = cap.get(1).map_or("", |m| m.as_str()).trim();
        let title = strip_html_tags(cap.get(2).map_or("", |m| m.as_str()));
        if title.is_empty() {
            continue;
        }
        let href = raw_href
            .split("uddg=")
            .nth(1)
            .and_then(|rest| rest.split('&').next())
            .map_or_else(|| raw_href.to_owned(), percent_decode_url);
        hits.push(SearchHit {
            title,
            url: href,
            snippet: String::new(),
        });
    }
    hits
}

pub(crate) fn clip_snippet(raw: &str) -> String {
    let clean = raw.trim();
    if clean.chars().count() <= MAX_SNIPPET_CHARS {
        clean.to_owned()
    } else {
        let head: String = clean.chars().take(MAX_SNIPPET_CHARS).collect();
        format!("{}...", head.trim_end())
    }
}

fn format_hits(hits: &[SearchHit]) -> String {
    let mut lines = Vec::with_capacity(hits.len());
    for (idx, hit) in hits.iter().enumerate() {
        if hit.snippet.is_empty() {
            lines.push(format!("{}. {}: {}", idx + 1, hit.title, hit.url));
        } else {
            lines.push(format!(
                "{}. {}: {}\n   {}",
                idx + 1,
                hit.title,
                hit.url,
                hit.snippet
            ));
        }
    }
    lines.join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::{MockServer, Scripted};

    #[test]
    fn backend_parse_accepts_auto_searxng_ddg_custom_and_rejects_bad_scheme() {
        assert_eq!(
            WebSearchBackend::parse("").ok(),
            Some(WebSearchBackend::Auto)
        );
        assert_eq!(
            WebSearchBackend::parse("auto").ok(),
            Some(WebSearchBackend::Auto)
        );
        assert_eq!(
            WebSearchBackend::parse("duckduckgo").ok(),
            Some(WebSearchBackend::DuckDuckGo)
        );
        assert_eq!(
            WebSearchBackend::parse("searxng:http://127.0.0.1:8080").ok(),
            Some(WebSearchBackend::Searxng(
                "http://127.0.0.1:8080".to_owned()
            ))
        );
        assert_eq!(
            WebSearchBackend::parse("https://search.example/q/{query}").ok(),
            Some(WebSearchBackend::Custom(
                "https://search.example/q/{query}".to_owned()
            ))
        );
        assert!(WebSearchBackend::parse("file:///etc/passwd").is_err());
        assert!(WebSearchBackend::parse("searxng:ftp://invalid").is_err());
    }

    #[test]
    fn searx_directory_filters_normal_healthy_https_and_orders_by_latency() {
        let json = br#"{
            "instances": {
                "https://slow.example/": {
                    "network_type": "normal",
                    "http": {"status_code": 200, "error": null},
                    "timing": {"search": {"all": {"median": 2.4}}}
                },
                "https://fast.example": {
                    "network_type": "normal",
                    "http": {"status_code": 200},
                    "timing": {"search": {"all": {"median": 0.45}}}
                },
                "http://insecure.example/": {
                    "network_type": "normal",
                    "http": {"status_code": 200}
                },
                "https://broken.example/": {
                    "network_type": "normal",
                    "http": {"status_code": 503, "error": "down"}
                },
                "https://onion.example/": {
                    "network_type": "tor",
                    "http": {"status_code": 200}
                }
            }
        }"#;
        let pool = parse_searx_directory(json);
        assert_eq!(pool, vec!["https://fast.example", "https://slow.example"]);
    }

    #[test]
    fn bot_challenge_detects_ddg_captcha_and_rate_limit_statuses() {
        assert!(is_bot_challenge(202, "<html>anomaly.js</html>"));
        assert!(is_bot_challenge(200, "Unfortunately bots error-lite+4458"));
        assert!(is_bot_challenge(429, "Too Many Requests"));
        assert!(!is_bot_challenge(
            200,
            r#"<a class="result__a" href="https://rust-lang.org">Rust</a>"#
        ));
    }

    #[test]
    fn parsers_handle_searxng_marginalia_wikipedia_and_custom_json() {
        let searx = br#"{"results":[{"title":"Rust","url":"https://rust-lang.org","content":"Systems language"}]}"#;
        let s_hits = parse_searxng_json(searx, 5);
        assert_eq!(s_hits.len(), 1);
        assert_eq!(s_hits[0].title, "Rust");
        assert_eq!(s_hits[0].snippet, "Systems language");

        let marg = br#"{"results":[{"title":"Indie","url":"https://indie.example","description":"Text web"}]}"#;
        let m_hits = parse_marginalia_json(marg, 5);
        assert_eq!(m_hits.len(), 1);
        assert_eq!(m_hits[0].snippet, "Text web");

        let wiki = br#"{"query":{"search":[{"title":"Rust (programming language)","snippet":"<span class=\"searchmatch\">Rust</span> is fast"}]}}"#;
        let w_hits = parse_wikipedia_json(wiki, 5);
        assert_eq!(w_hits.len(), 1);
        assert!(w_hits[0].url.contains("Rust_%28programming_language%29"));
        assert_eq!(w_hits[0].snippet, "Rust is fast");

        let organic =
            br#"{"organic":[{"title":"Doc","link":"https://doc.example","snippet":"Guide"}]}"#;
        let o_hits = parse_custom_json(organic, 5);
        assert_eq!(o_hits.len(), 1);
        assert_eq!(o_hits[0].url, "https://doc.example");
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
        assert!(reqs[0].path.contains("/search?q=bistre+ai&format=json"));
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
}
