//! Lean single-backend web search tool (`web_search`).
//!
//! Replaces the 4-backend scraper cascade (~1.3k LOC) with one clean search path:
//! - Configured `SearXNG` / custom JSON endpoint (loopback or public HTTPS), or
//! - Direct `DuckDuckGo` HTML fallback when set to `auto` / `duckduckgo`.
//!
//! Every search result payload is wrapped with `wrap_untrusted`.

use std::fmt;
use std::time::Duration;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, NetworkHostScope, ToolRiskTier};
use serde::Deserialize;
use serde::de::{DeserializeSeed, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde_json::value::RawValue;

use crate::http_clients::loopback_client;
use crate::http_types::HeaderMap;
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
    crate::net::parse_http_url_without_credentials(
        raw,
        "invalid_search_endpoint",
        DiagnosticKey::InvalidInput,
        "invalid_search_endpoint",
    )?;
    Ok(())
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

/// Resolves the concrete endpoint URL for `agent.web_search` so capability verification checks
/// every backend (including `auto` and `duckduckgo`) against [`NetworkHostScope`].
pub(crate) fn resolve_search_endpoint_url(raw: &str) -> BistreResult<String> {
    match WebSearchBackend::parse(raw)? {
        WebSearchBackend::Auto => Ok(DDG_HTML_URL.to_owned()),
        WebSearchBackend::Searxng(base) | WebSearchBackend::Custom(base) => Ok(base),
    }
}

/// Executes a bounded web search through the configured backend and wraps results with `wrap_untrusted`.
pub(crate) async fn tool_web_search(
    web: &PublicWebTransport,
    backend_setting: &str,
    query: &str,
    max_results: usize,
    host_scope: &NetworkHostScope,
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

    let body = fetch_search_body(web, &url, host_scope).await?;
    let hits = if parse_json {
        parse_json_hits(&body, limit)
    } else {
        parse_ddg_html_hits(&body, limit)
    };

    let formatted = format_hits(clean_query, &hits);
    Ok(ToolExecutionOutput::simple(
        "web_search",
        ToolRiskTier::Tier2ExternalSideEffect,
        true,
        format!("{} search result(s) for '{}'", hits.len(), clean_query),
        wrap_untrusted("web_search", &formatted),
    )
    .already_framed())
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

async fn fetch_search_body(
    web: &PublicWebTransport,
    url: &str,
    host_scope: &NetworkHostScope,
) -> BistreResult<String> {
    let parsed = crate::net::parse_http_url_without_credentials(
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
    let host_allowed = NetworkHostScope::extract_url_host(parsed.as_str())
        .is_some_and(|host| host_scope.allows_host(&host));
    if !host_allowed {
        return Err(BistreError::with_detail(
            DiagnosticKey::NetworkDestinationBlocked,
            "capability_host_denied",
        ));
    }
    if is_loopback_url(parsed.as_str()) {
        let client = loopback_client(SEARCH_TIMEOUT, SEARCH_TIMEOUT)?;
        let resp = client
            .get(parsed.as_str())
            .timeout(SEARCH_TIMEOUT)
            .send()
            .await
            .map_err(|_| {
                BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "search_http")
            })?;
        check_search_status(resp.status().as_u16())?;
        let fetched =
            crate::ssrf::read_capped_mode(resp, parsed.as_str(), SEARCH_MAX_BYTES, false).await?;
        return Ok(String::from_utf8_lossy(&fetched.body).into_owned());
    }
    let headers = HeaderMap::new();
    let fetched = web
        .get_with_headers(parsed.as_str(), &headers, SEARCH_MAX_BYTES, host_scope)
        .await?;
    check_search_status(fetched.status)?;
    Ok(String::from_utf8_lossy(&fetched.body).into_owned())
}

#[derive(Deserialize)]
struct RawSearchHit<'a> {
    #[serde(borrow, default)]
    title: Option<&'a RawValue>,
    #[serde(borrow, default)]
    url: Option<&'a RawValue>,
    #[serde(borrow, default)]
    link: Option<&'a RawValue>,
    #[serde(borrow, default)]
    content: Option<&'a RawValue>,
    #[serde(borrow, default)]
    snippet: Option<&'a RawValue>,
    #[serde(borrow, default)]
    description: Option<&'a RawValue>,
}

fn raw_json_str(raw: Option<&RawValue>) -> Option<String> {
    match serde_json::from_str::<String>(raw?.get()) {
        Ok(s) => Some(s),
        Err(_) => None,
    }
}

fn decode_search_hit(raw: &RawValue) -> Option<SearchHit> {
    let Ok(item) = serde_json::from_str::<RawSearchHit<'_>>(raw.get()) else {
        return None;
    };
    let url = raw_json_str(item.url)
        .or_else(|| raw_json_str(item.link))
        .unwrap_or_default()
        .trim()
        .to_owned();
    if url.is_empty() {
        return None;
    }
    let title = raw_json_str(item.title)
        .unwrap_or_default()
        .trim()
        .to_owned();
    let snippet = raw_json_str(item.content)
        .or_else(|| raw_json_str(item.snippet))
        .or_else(|| raw_json_str(item.description))
        .unwrap_or_default()
        .trim()
        .to_owned();
    Some(SearchHit {
        title: if title.is_empty() { url.clone() } else { title },
        url,
        snippet,
    })
}

struct SearchHitsSeed {
    limit: usize,
}

impl<'de> DeserializeSeed<'de> for SearchHitsSeed {
    type Value = Vec<SearchHit>;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<Self::Value, D::Error> {
        deserializer.deserialize_any(self)
    }
}

impl<'de> Visitor<'de> for SearchHitsSeed {
    type Value = Vec<SearchHit>;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a search results array or object")
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
        let mut hits = Vec::with_capacity(self.limit);
        while let Some(raw) = seq.next_element::<&'de RawValue>()? {
            if hits.len() < self.limit
                && let Some(hit) = decode_search_hit(raw)
            {
                hits.push(hit);
            }
        }
        Ok(hits)
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
        let mut results_raw: Option<&'de RawValue> = None;
        let mut items_raw: Option<&'de RawValue> = None;
        while let Some(key) = map.next_key::<String>()? {
            match key.as_str() {
                "results" => results_raw = Some(map.next_value()?),
                "items" => items_raw = Some(map.next_value()?),
                _ => {
                    let _ignored = map.next_value::<IgnoredAny>()?;
                }
            }
        }
        let chosen = results_raw.or(items_raw);
        let Some(arr_raw) = chosen else {
            return Ok(Vec::new());
        };
        let mut de = serde_json::Deserializer::from_str(arr_raw.get());
        let Ok(hits) = (Self { limit: self.limit }).deserialize(&mut de) else {
            return Ok(Vec::new());
        };
        Ok(hits)
    }
}

fn parse_json_hits(raw: &str, limit: usize) -> Vec<SearchHit> {
    if limit == 0 {
        return Vec::new();
    }
    let mut de = serde_json::Deserializer::from_str(raw);
    let Ok(hits) = (SearchHitsSeed { limit }).deserialize(&mut de) else {
        return Vec::new();
    };
    hits
}

fn parse_ddg_html_hits(html: &str, limit: usize) -> Vec<SearchHit> {
    let mut hits = Vec::new();
    let tags = find_result_a_tags(html);
    for (idx, &(tag_start, tag_end)) in tags.iter().enumerate() {
        let Some(open_tag) = html.get(tag_start..tag_end) else {
            continue;
        };
        let is_result_link = extract_attr(open_tag, "class")
            .is_some_and(|cls| cls.split_whitespace().any(|tok| tok == "result__a"));
        if !is_result_link {
            continue;
        }
        let Some(raw_href) = extract_attr(open_tag, "href") else {
            continue;
        };
        let Some(url) = unwrap_ddg_url(&raw_href) else {
            continue;
        };
        let next_start = tags.get(idx + 1).map_or(html.len(), |&(s, _)| s);
        let after_tag = html.get(tag_end + 1..next_start).unwrap_or("");
        let (title, rest) = after_tag
            .split_once("</a>")
            .or_else(|| after_tag.split_once("</A>"))
            .map_or((String::new(), ""), |(inner, tail)| {
                (strip_html_tags(inner), tail)
            });
        let snippet = extract_ddg_snippet(rest);
        if !title.is_empty() {
            hits.push(SearchHit {
                title: title.trim().to_owned(),
                url,
                snippet: snippet.trim().to_owned(),
            });
            if hits.len() >= limit {
                break;
            }
        }
    }
    hits
}

fn find_result_a_tags(html: &str) -> Vec<(usize, usize)> {
    let mut out = Vec::new();
    let mut offset = 0;
    while let Some(rel) = html.get(offset..).and_then(|s| s.find("result__a")) {
        let pos = offset + rel;
        offset = pos + "result__a".len();
        let Some(before) = html.get(..pos) else {
            continue;
        };
        let Some(tag_start) = before.rfind('<') else {
            continue;
        };
        let Some(tag_head) = html.get(tag_start..pos) else {
            continue;
        };
        if !(tag_head.starts_with("<a") || tag_head.starts_with("<A"))
            || !tag_head
                .as_bytes()
                .get(2)
                .is_some_and(u8::is_ascii_whitespace)
        {
            continue;
        }
        let Some(end_rel) = html.get(pos..).and_then(|s| s.find('>')) else {
            break;
        };
        let tag_end = pos + end_rel;
        if out
            .last()
            .is_none_or(|&(prev_start, _)| prev_start != tag_start)
        {
            out.push((tag_start, tag_end));
        }
    }
    out
}

fn extract_ddg_snippet(fragment: &str) -> String {
    fragment
        .split_once("class=\"result__snippet\"")
        .or_else(|| fragment.split_once("class='result__snippet'"))
        .and_then(|(_, rest)| rest.split_once('>'))
        .and_then(|(_, after)| {
            after
                .split_once("</div>")
                .or_else(|| after.split_once("</a>"))
                .or_else(|| after.split_once("</"))
        })
        .map_or_default(|(inner, _)| strip_html_tags(inner))
}

fn unwrap_ddg_url(raw_href: &str) -> Option<String> {
    let decoded = crate::web_tools::decode_html_entities(raw_href);
    let trimmed = decoded.trim();
    let candidate = if let Some((_, query)) = trimmed.split_once("/l/?") {
        let uddg = query
            .split('&')
            .find_map(|pair| pair.strip_prefix("uddg="))?;
        percent_decode(uddg)
    } else {
        trimmed.to_owned()
    };
    let clean = candidate.trim();
    match crate::url_parse::Url::parse(clean) {
        Ok(parsed)
            if matches!(parsed.scheme(), "http" | "https") && parsed.host_str().is_some() =>
        {
            Some(clean.to_owned())
        }
        Ok(_) | Err(_) => None,
    }
}

fn percent_decode(raw: &str) -> String {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while let Some(&b) = bytes.get(i) {
        if b == b'%'
            && let (Some(&hi), Some(&lo)) = (bytes.get(i + 1), bytes.get(i + 2))
            && let (Some(h), Some(l)) = (hex_nibble(hi), hex_nibble(lo))
        {
            out.push((h << 4) | l);
            i += 3;
            continue;
        }
        out.push(if b == b'+' { b' ' } else { b });
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn extract_attr(fragment: &str, attr: &str) -> Option<String> {
    for quote in ['"', '\''] {
        let needle = format!("{attr}={quote}");
        if let Some((_, after)) = fragment.split_once(&needle)
            && let Some((val, _)) = after.split_once(quote)
        {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_owned());
            }
        }
    }
    None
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
