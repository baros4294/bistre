//! Pure response parsers and formatters for keyless web search backends (Exa MCP, Tavily,
//! `SearXNG`, `DuckDuckGo` HTML, and custom JSON endpoints).

use std::sync::LazyLock;

use regex::Regex;
use serde_json::Value;

macro_rules! ddg_re {
    ($pat:literal) => {
        LazyLock::new(|| crate::compile_static_regex!($pat, "web_search_parse"))
    };
}
static RE_DDG_LINK: LazyLock<Option<Regex>> =
    ddg_re!(r#"(?is)<a[^>]*class="result__a"[^>]*href="([^"]+)"[^>]*>(.*?)</a>"#);
static RE_DDG_SNIPPET: LazyLock<Option<Regex>> =
    ddg_re!(r#"(?is)<(?:a|div|span)[^>]*class="result__snippet"[^>]*>(.*?)</(?:a|div|span)>"#);

use crate::web_search::SearchHit;
use crate::web_tools::{percent_decode_url, strip_html_tags};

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
    // Streamable HTTP MCP servers commonly wrap the JSON-RPC payload in an SSE `data:` frame.
    let text = String::from_utf8_lossy(body);
    let mut last_valid = None;
    for line in text.lines() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix("data:")
            && let Ok(val) = serde_json::from_str::<Value>(rest.trim())
        {
            last_valid = Some(val);
        }
    }
    last_valid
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
            "title",
            "url",
            "text",
            limit,
        );
        if !hits.is_empty() {
            return ExaParseResult::Hits(hits);
        }
    }
    let Some(content) = result.get("content").and_then(Value::as_array) else {
        return ExaParseResult::Empty;
    };
    let mut combined_text = String::new();
    for item in content {
        if let Some(txt) = item.get("text").and_then(Value::as_str) {
            if !combined_text.is_empty() {
                combined_text.push('\n');
            }
            combined_text.push_str(txt);
        }
    }
    if combined_text.trim().is_empty() {
        return ExaParseResult::Empty;
    }
    let lower = combined_text.to_ascii_lowercase();
    if lower.contains("free mcp rate limit")
        || lower.contains("rate limit exceeded")
        || lower.contains("quota exhausted")
    {
        return ExaParseResult::Error;
    }
    if let Ok(inner_json) = serde_json::from_str::<Value>(&combined_text) {
        let hits = parse_custom_json(inner_json.to_string().as_bytes(), limit);
        if !hits.is_empty() {
            return ExaParseResult::Hits(hits);
        }
    }
    let hits = parse_exa_text_blob(&combined_text, limit);
    if hits.is_empty() {
        ExaParseResult::Empty
    } else {
        ExaParseResult::Hits(hits)
    }
}

/// Parses Exa MCP `web_search_exa` text output (`Title: ...`, `URL: ...`, `Highlights:` / `Text:`).
fn parse_exa_text_blob(raw: &str, limit: usize) -> Vec<SearchHit> {
    let mut hits = Vec::new();
    let mut cur_title = String::new();
    let mut cur_url = String::new();
    let mut cur_snippet = String::new();
    let mut in_body = false;

    let flush =
        |hits: &mut Vec<SearchHit>, title: &mut String, url: &mut String, snippet: &mut String| {
            if hits.len() >= limit {
                title.clear();
                url.clear();
                snippet.clear();
                return;
            }
            let clean_title = title.trim();
            let clean_url = url.trim();
            if !clean_title.is_empty() && !clean_url.is_empty() {
                let collapsed = snippet.split_whitespace().collect::<Vec<_>>().join(" ");
                hits.push(SearchHit {
                    title: clean_title.to_owned(),
                    url: clean_url.to_owned(),
                    snippet: clip_snippet(&collapsed),
                });
            }
            title.clear();
            url.clear();
            snippet.clear();
        };

    for line in raw.lines() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix("Title:") {
            if !cur_title.is_empty() || !cur_url.is_empty() {
                flush(&mut hits, &mut cur_title, &mut cur_url, &mut cur_snippet);
                if hits.len() >= limit {
                    break;
                }
            }
            rest.trim().clone_into(&mut cur_title);
            in_body = false;
            continue;
        }
        if let Some(rest) = trimmed.strip_prefix("URL:") {
            rest.trim().clone_into(&mut cur_url);
            in_body = false;
            continue;
        }
        if trimmed.starts_with("Author:")
            || trimmed.starts_with("Published:")
            || trimmed.starts_with("Published Date:")
        {
            in_body = false;
            continue;
        }
        if let Some(rest) = trimmed
            .strip_prefix("Highlights:")
            .or_else(|| trimmed.strip_prefix("Text:"))
        {
            in_body = true;
            if !rest.trim().is_empty() {
                if !cur_snippet.is_empty() {
                    cur_snippet.push(' ');
                }
                cur_snippet.push_str(rest.trim());
            }
            continue;
        }
        if in_body && !trimmed.is_empty() && cur_snippet.len() < MAX_SNIPPET_CHARS * 2 {
            let clean = trimmed.trim_start_matches('#').trim();
            if !clean.is_empty() {
                if !cur_snippet.is_empty() {
                    cur_snippet.push(' ');
                }
                cur_snippet.push_str(clean);
            }
        }
    }
    flush(&mut hits, &mut cur_title, &mut cur_url, &mut cur_snippet);
    hits
}

pub(crate) fn parse_tavily_json(body: &[u8], limit: usize) -> Vec<SearchHit> {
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
    let text_results = extract_array_hits(
        val.get("results").and_then(Value::as_array),
        "title",
        "url",
        "text",
        limit,
    );
    if !text_results.is_empty() {
        return text_results;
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
    extract_array_hits(
        val.pointer("/web/results").and_then(Value::as_array),
        "title",
        "url",
        "description",
        limit,
    )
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

pub(crate) fn parse_ddg_html(body: &str, limit: usize) -> Vec<SearchHit> {
    let mut hits = Vec::new();
    let Some(link_re) = RE_DDG_LINK.as_ref() else {
        return hits;
    };
    let snippets: Vec<String> = RE_DDG_SNIPPET.as_ref().map_or_default(|re| {
        re.captures_iter(body)
            .take(limit)
            .map(|c| clip_snippet(&strip_html_tags(c.get(1).map_or("", |m| m.as_str()))))
            .collect()
    });

    for (idx, cap) in link_re.captures_iter(body).enumerate() {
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
        let snippet = snippets.get(idx).cloned().unwrap_or_default();
        hits.push(SearchHit {
            title,
            url: href,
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
        let ok_html = r#"<a class="result__a" href="https://rust-lang.org">Rust</a>"#;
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
        let err_res = parse_exa_mcp_response(err_payload, 5);
        assert_eq!(err_res, ExaParseResult::Error);
    }

    #[test]
    fn parsers_handle_tavily_searxng_ddg_snippets_and_custom_json() {
        let tavily = br#"{"results":[{"title":"Rust","url":"https://rust-lang.org","content":"Systems language"}]}"#;
        let t_hits = parse_tavily_json(tavily, 5);
        assert_eq!(t_hits.len(), 1);
        let t0 = t_hits
            .first()
            .map(|h| (h.title.as_str(), h.snippet.as_str()));
        assert_eq!(t0, Some(("Rust", "Systems language")));

        let searx = br#"{"results":[{"title":"Rust","url":"https://rust-lang.org","content":"Systems language"}]}"#;
        assert_eq!(parse_searxng_json(searx, 5).len(), 1);

        let ddg = r#"<a class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Frust-lang.org">Rust Lang</a><a class="result__snippet">Reliable software</a>"#;
        let d_hits = parse_ddg_html(ddg, 5);
        assert_eq!(d_hits.len(), 1);
        assert_eq!(
            d_hits.first().map(|h| (h.url.as_str(), h.snippet.as_str())),
            Some(("https://rust-lang.org", "Reliable software"))
        );

        let organic =
            br#"{"organic":[{"title":"Doc","link":"https://doc.example","snippet":"Guide"}]}"#;
        let o_hits = parse_custom_json(organic, 5);
        assert_eq!(o_hits.len(), 1);
        let u = o_hits.first().map(|h| h.url.as_str());
        assert_eq!(u, Some("https://doc.example"));
    }
}
