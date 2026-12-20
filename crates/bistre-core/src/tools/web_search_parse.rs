//! Pure response parsers and formatters for keyless web search backends (Exa MCP, Tavily,
//! `SearXNG`, `DuckDuckGo` HTML/Lite, and custom JSON endpoints).

use std::sync::LazyLock;

use regex::Regex;
use serde_json::Value;

use crate::web_search::SearchHit;
use crate::web_tools::{decode_html_entities, percent_decode_url, strip_html_tags};

macro_rules! ddg_re {
    ($pat:literal) => {
        LazyLock::new(|| crate::compile_static_regex!($pat, "web_search_parse"))
    };
}
static RE_DDG_ANCHOR: LazyLock<Option<Regex>> = ddg_re!(r"(?is)<a\b([^>]*)>(.*?)</a>");
static RE_HTML_ATTR: LazyLock<Option<Regex>> =
    ddg_re!(r#"(?i)([a-z0-9:_-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))"#);
static RE_DDG_SNIPPET: LazyLock<Option<Regex>> = ddg_re!(
    r#"(?is)<(?:a|div|span|td)\b[^>]*class=["'][^"']*\b(?:result__snippet|result-snippet)\b[^"']*["'][^>]*>(.*?)(?:</(?:a|div|span|td)>|$)"#
);

const MAX_SEARX_POOL_SIZE: usize = 24;
const MAX_SNIPPET_CHARS: usize = 240;

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum ExaParseResult {
    Hits(Vec<SearchHit>),
    Empty,
    Error,
}

fn extract_jsonrpc_value(body: &[u8]) -> Option<Value> {
    if let Ok(val) = serde_json::from_slice::<Value>(body) {
        return Some(val);
    }
    let text = String::from_utf8_lossy(body);
    text.lines()
        .filter_map(|line| line.trim().strip_prefix("data:"))
        .filter_map(|rest| match serde_json::from_str::<Value>(rest.trim()) {
            Ok(v) => Some(v),
            Err(_) => None,
        })
        .last()
}

pub(crate) fn parse_exa_mcp_response(body: &[u8], limit: usize) -> ExaParseResult {
    let Some(root) = extract_jsonrpc_value(body) else {
        return ExaParseResult::Empty;
    };
    if root.get("error").is_some_and(|v| !v.is_null()) {
        return ExaParseResult::Error;
    }
    let Some(result) = root.get("result") else {
        return ExaParseResult::Empty;
    };
    if result
        .get("isError")
        .and_then(Value::as_bool)
        .unwrap_or(false)
    {
        return ExaParseResult::Error;
    }
    if let Some(structured) = result.get("structuredContent") {
        let hits = extract_array_hits(
            structured.get("results").and_then(Value::as_array),
            ("title", "url", "text"),
            limit,
        );
        if !hits.is_empty() {
            return ExaParseResult::Hits(hits);
        }
    }
    let Some(content) = result.get("content").and_then(Value::as_array) else {
        return ExaParseResult::Empty;
    };
    let combined = content
        .iter()
        .filter_map(|item| item.get("text").and_then(Value::as_str))
        .collect::<Vec<_>>()
        .join("\n");
    if combined.trim().is_empty() {
        return ExaParseResult::Empty;
    }
    let lower = combined.to_ascii_lowercase();
    if [
        "free mcp rate limit",
        "rate limit exceeded",
        "quota exhausted",
    ]
    .iter()
    .any(|p| lower.contains(p))
    {
        return ExaParseResult::Error;
    }
    if let Ok(inner_json) = serde_json::from_str::<Value>(&combined) {
        let hits = parse_custom_json(inner_json.to_string().as_bytes(), limit);
        if !hits.is_empty() {
            return ExaParseResult::Hits(hits);
        }
    }
    let hits = parse_exa_text_blob(&combined, limit);
    if hits.is_empty() {
        ExaParseResult::Empty
    } else {
        ExaParseResult::Hits(hits)
    }
}

fn push_exa_hit(
    hits: &mut Vec<SearchHit>,
    title: &mut String,
    url: &mut String,
    snippet: &mut String,
    limit: usize,
) {
    let (clean_t, clean_u) = (title.trim(), url.trim());
    if hits.len() < limit && !clean_t.is_empty() && !clean_u.is_empty() {
        let collapsed = snippet.split_whitespace().collect::<Vec<_>>().join(" ");
        hits.push(SearchHit {
            title: clean_t.to_owned(),
            url: clean_u.to_owned(),
            snippet: clip_snippet(&collapsed),
        });
    }
    title.clear();
    url.clear();
    snippet.clear();
}

/// Parses Exa MCP `web_search_exa` text output (`Title: ...`, `URL: ...`, `Highlights:` / `Text:`).
fn parse_exa_text_blob(raw: &str, limit: usize) -> Vec<SearchHit> {
    let (mut hits, mut title, mut url, mut snippet, mut in_body) = (
        Vec::new(),
        String::new(),
        String::new(),
        String::new(),
        false,
    );
    for line in raw.lines() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix("Title:") {
            if !title.is_empty() || !url.is_empty() {
                push_exa_hit(&mut hits, &mut title, &mut url, &mut snippet, limit);
                if hits.len() >= limit {
                    break;
                }
            }
            rest.trim().clone_into(&mut title);
            in_body = false;
        } else if let Some(rest) = trimmed.strip_prefix("URL:") {
            rest.trim().clone_into(&mut url);
            in_body = false;
        } else if ["Author:", "Published:", "Published Date:"]
            .iter()
            .any(|p| trimmed.starts_with(p))
        {
            in_body = false;
        } else if let Some(rest) = trimmed
            .strip_prefix("Highlights:")
            .or_else(|| trimmed.strip_prefix("Text:"))
        {
            in_body = true;
            append_snippet_piece(&mut snippet, rest.trim());
        } else if in_body && snippet.len() < MAX_SNIPPET_CHARS * 2 {
            append_snippet_piece(&mut snippet, trimmed.trim_start_matches('#').trim());
        }
    }
    push_exa_hit(&mut hits, &mut title, &mut url, &mut snippet, limit);
    hits
}

fn append_snippet_piece(dst: &mut String, piece: &str) {
    if piece.is_empty() {
        return;
    }
    if !dst.is_empty() {
        dst.push(' ');
    }
    dst.push_str(piece);
}

pub(crate) fn parse_tavily_json(body: &[u8], limit: usize) -> Vec<SearchHit> {
    let Ok(val) = serde_json::from_slice::<Value>(body) else {
        return Vec::new();
    };
    extract_array_hits(
        val.get("results").and_then(Value::as_array),
        ("title", "url", "content"),
        limit,
    )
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
        let normal = meta
            .get("network_type")
            .and_then(Value::as_str)
            .unwrap_or("normal")
            == "normal";
        let status = meta
            .pointer("/http/status_code")
            .and_then(Value::as_u64)
            .unwrap_or(0);
        let has_err = meta.pointer("/http/error").is_some_and(|v| !v.is_null());
        if !normal || status != 200 || has_err {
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
        .map(|(_, u)| u)
        .collect()
}

/// Detects HTTP status codes and HTML/text markers indicating a bot challenge or CAPTCHA wall.
pub(crate) fn is_bot_challenge(status: u16, body: &str) -> bool {
    if matches!(status, 202 | 403 | 429) {
        return true;
    }
    if has_ddg_result_links(body) {
        return false;
    }
    let lower = body.to_ascii_lowercase();
    let markers = [
        "error-lite",
        "anomaly.js",
        "anomaly-modal",
        "bots.html",
        "bots use duckduckgo",
        "challenge-form",
        "cf-challenge",
        "verify you are human",
        "please complete the following challenge",
    ];
    markers.iter().any(|m| lower.contains(m))
        || (lower.contains("captcha") && lower.contains("robot"))
}

pub(crate) fn parse_searxng_json(body: &[u8], limit: usize) -> Vec<SearchHit> {
    parse_tavily_json(body, limit)
}

pub(crate) fn parse_custom_json(body: &[u8], limit: usize) -> Vec<SearchHit> {
    const SHAPES: &[(&str, &str, &str, &str)] = &[
        ("/results", "title", "url", "content"),
        ("/results", "title", "url", "text"),
        ("/results", "title", "url", "description"),
        ("/organic", "title", "link", "snippet"),
        ("/web/results", "title", "url", "description"),
    ];
    let Ok(val) = serde_json::from_slice::<Value>(body) else {
        return Vec::new();
    };
    for &(ptr, title_k, url_k, snippet_k) in SHAPES {
        let hits = extract_array_hits(
            val.pointer(ptr).and_then(Value::as_array),
            (title_k, url_k, snippet_k),
            limit,
        );
        if !hits.is_empty() {
            return hits;
        }
    }
    Vec::new()
}

fn extract_array_hits(
    items: Option<&Vec<Value>>,
    (title_key, url_key, snippet_key): (&str, &str, &str),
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
        let field = |k| item.get(k).and_then(Value::as_str);
        let title = field(title_key).map_or_default(strip_html_tags);
        let url = field(url_key).map_or_default(str::trim);
        if title.is_empty() || url.is_empty() {
            continue;
        }
        let snippet = field(snippet_key).map_or_default(strip_html_tags);
        hits.push(SearchHit {
            title,
            url: url.to_owned(),
            snippet: clip_snippet(&snippet),
        });
    }
    hits
}

fn extract_html_attr<'a>(attrs: &'a str, name: &str) -> Option<&'a str> {
    RE_HTML_ATTR.as_ref()?.captures_iter(attrs).find_map(|cap| {
        cap.get(1)?
            .as_str()
            .eq_ignore_ascii_case(name)
            .then(|| {
                cap.get(2)
                    .or_else(|| cap.get(3))
                    .or_else(|| cap.get(4))
                    .map(|m| m.as_str())
            })
            .flatten()
    })
}

fn has_ddg_class(attrs: &str) -> bool {
    extract_html_attr(attrs, "class").is_some_and(|cls| {
        cls.split_whitespace().any(|tok| {
            tok.eq_ignore_ascii_case("result__a") || tok.eq_ignore_ascii_case("result-link")
        })
    })
}

fn has_ddg_result_links(body: &str) -> bool {
    RE_DDG_ANCHOR.as_ref().is_some_and(|re| {
        re.captures_iter(body)
            .any(|cap| cap.get(1).is_some_and(|m| has_ddg_class(m.as_str())))
    })
}

fn resolve_ddg_href(raw_href: &str) -> Option<String> {
    let decoded = decode_html_entities(raw_href);
    let clean = decoded.trim();
    if clean.is_empty() {
        return None;
    }
    let extracted = clean
        .find("?uddg=")
        .or_else(|| clean.find("&uddg="))
        .and_then(|pos| clean.get(pos + 6..))
        .and_then(|rest| rest.split(['&', '#']).next())
        .map(percent_decode_url);
    let mut url = extracted.unwrap_or_else(|| clean.to_owned());
    if url.starts_with("//") {
        url = format!("https:{url}");
    }
    let parsed = match reqwest::Url::parse(&url) {
        Ok(u) if matches!(u.scheme(), "http" | "https") && u.host_str().is_some() => u,
        _ => return None,
    };
    let host = parsed.host_str().unwrap_or("");
    if (host == "duckduckgo.com" || host.ends_with(".duckduckgo.com"))
        && (parsed.path().starts_with("/y.js") || parsed.path().starts_with("/l/"))
    {
        return None;
    }
    Some(url)
}

pub(crate) fn parse_ddg_html(body: &str, limit: usize) -> Vec<SearchHit> {
    let mut hits = Vec::new();
    let Some(anchor_re) = RE_DDG_ANCHOR.as_ref() else {
        return hits;
    };
    let anchors: Vec<(usize, usize, &str, &str)> = anchor_re
        .captures_iter(body)
        .filter_map(|cap| {
            let full = cap.get(0)?;
            let attrs = cap.get(1)?.as_str();
            has_ddg_class(attrs).then(|| {
                (
                    full.start(),
                    full.end(),
                    attrs,
                    cap.get(2).map_or("", |m| m.as_str()),
                )
            })
        })
        .collect();
    for (idx, &(_, end, attrs, inner)) in anchors.iter().enumerate() {
        if hits.len() >= limit {
            break;
        }
        let title = strip_html_tags(inner);
        let Some(url) = extract_html_attr(attrs, "href").and_then(resolve_ddg_href) else {
            continue;
        };
        if title.is_empty() {
            continue;
        }
        let seg_end = anchors.get(idx + 1).map_or(body.len(), |a| a.0);
        let seg = body.get(end..seg_end).unwrap_or("");
        let snippet = RE_DDG_SNIPPET
            .as_ref()
            .and_then(|re| re.captures(seg))
            .and_then(|c| c.get(1))
            .map_or_default(|m| clip_snippet(&strip_html_tags(m.as_str())));
        hits.push(SearchHit {
            title,
            url,
            snippet,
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

pub(crate) fn format_hits(hits: &[SearchHit]) -> String {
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
                "http://insecure.example/": {"network_type": "normal", "http": {"status_code": 200}},
                "https://broken.example/": {"network_type": "normal", "http": {"status_code": 503, "error": "down"}},
                "https://onion.example/": {"network_type": "tor", "http": {"status_code": 200}}
            }
        }"#;
        let pool = parse_searx_directory(json);
        assert_eq!(pool, vec!["https://fast.example", "https://slow.example"]);
    }

    #[test]
    fn bot_challenge_detects_ddg_captcha_and_rate_limit_statuses() {
        assert!(is_bot_challenge(202, "<html>anomaly.js</html>"));
        assert!(is_bot_challenge(200, "Unfortunately bots error-lite+4458"));
        assert!(is_bot_challenge(
            200,
            "<div class='anomaly-modal'>Bots use DuckDuckGo</div>"
        ));
        assert!(is_bot_challenge(429, "Too Many Requests"));
        let ok_html =
            r#"<a class="result__a" href="https://rust-lang.org">Captcha robot guide</a>"#;
        assert!(!is_bot_challenge(200, ok_html));
    }

    #[test]
    fn parses_exa_mcp_sse_and_detects_tool_errors() {
        let sse = b"event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"Title: Rust Programming Language\\nURL: https://rust-lang.org/\\nPublished: N/A\\nHighlights:\\nFast and memory-safe systems language.\\n\\nTitle: Cargo Book\\nURL: https://doc.rust-lang.org/cargo/\\nText:\\nRust package manager.\"}]}}\n\n";
        let parsed = parse_exa_mcp_response(sse, 5);
        assert_eq!(
            parsed,
            ExaParseResult::Hits(vec![
                SearchHit {
                    title: "Rust Programming Language".to_owned(),
                    url: "https://rust-lang.org/".to_owned(),
                    snippet: "Fast and memory-safe systems language.".to_owned(),
                },
                SearchHit {
                    title: "Cargo Book".to_owned(),
                    url: "https://doc.rust-lang.org/cargo/".to_owned(),
                    snippet: "Rust package manager.".to_owned(),
                },
            ])
        );
        let err_payload = br#"{"jsonrpc":"2.0","id":1,"result":{"isError":true,"content":[{"type":"text","text":"You've hit Exa's free MCP rate limit."}]}}"#;
        assert_eq!(
            parse_exa_mcp_response(err_payload, 5),
            ExaParseResult::Error
        );
    }

    #[test]
    fn parsers_handle_tavily_searxng_ddg_snippets_and_custom_json() {
        let tavily = br#"{"results":[{"title":"Rust","url":"https://rust-lang.org","content":"Systems language"}]}"#;
        let t_hits = parse_tavily_json(tavily, 5);
        assert_eq!(t_hits.len(), 1);
        assert_eq!(
            t_hits
                .first()
                .map(|h| (h.title.as_str(), h.snippet.as_str())),
            Some(("Rust", "Systems language"))
        );
        assert_eq!(parse_searxng_json(tavily, 5).len(), 1);

        let ddg = r#"<a class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Frust-lang.org">Rust Lang</a><a class="result__snippet">Reliable software</a>"#;
        let d_hits = parse_ddg_html(ddg, 5);
        assert_eq!(
            d_hits.first().map(|h| (h.url.as_str(), h.snippet.as_str())),
            Some(("https://rust-lang.org", "Reliable software"))
        );
        let organic =
            br#"{"organic":[{"title":"Doc","link":"https://doc.example","snippet":"Guide"}]}"#;
        assert_eq!(
            parse_custom_json(organic, 5)
                .first()
                .map(|h| h.url.as_str()),
            Some("https://doc.example")
        );
    }

    #[test]
    fn ddg_html_and_lite_handle_uddg_attr_order_ads_and_missing_snippets() {
        let html = concat!(
            r#"<a class="result__a" href="/y.js?ad_domain=ads.example">Sponsored</a>"#,
            r#"<a href="/l/?kh=-1&amp;uddg=https%3A%2F%2Fdocs.rs%2Fserde%3Fa%3D1%26b%3D2&amp;rut=9" class="result__a title">Serde &amp; Docs</a>"#,
            r#"<a class='result-link' href='//example.org/lite'>Lite Hit</a>"#,
            r#"<td class='result-snippet'>Lite <b>snippet</b><script>bad()</script><div class="cut"#
        );
        let hits = parse_ddg_html(html, 5);
        assert_eq!(hits.len(), 2);
        assert_eq!(
            hits.first()
                .map(|h| (h.title.as_str(), h.url.as_str(), h.snippet.as_str())),
            Some(("Serde & Docs", "https://docs.rs/serde?a=1&b=2", ""))
        );
        assert_eq!(
            hits.get(1)
                .map(|h| (h.title.as_str(), h.url.as_str(), h.snippet.as_str())),
            Some(("Lite Hit", "https://example.org/lite", "Lite snippet"))
        );
    }
}
