//! The `web_fetch` and `web_search` tools (split out of `tools.rs`).

use crate::tools::ToolExecutionOutput;
use bistre_protocol::{BistreResult, ToolRiskTier};
use regex::Regex;
use std::time::Instant;

/// Maximum bytes read from the network for one `web_fetch` (socket-level stream cap).
pub(crate) const MAX_WEB_FETCH_NETWORK_BYTES: usize = 2 * 1024 * 1024;
/// Maximum readable text returned to the model from one `web_fetch`.
pub(crate) const MAX_WEB_FETCH_TEXT_BYTES: usize = 64 * 1024;

/// Fetches a public HTTP(S) URL through `PublicWebTransport` (public-IP pinning, validated
/// redirects, streamed body cap) and returns readable text with HTML tags stripped.
pub async fn tool_web_fetch(
    web: &crate::ssrf::PublicWebTransport,
    url: &str,
) -> BistreResult<ToolExecutionOutput> {
    let started = Instant::now();
    let clean_url = url.trim();
    let fetched = web.get(clean_url, MAX_WEB_FETCH_NETWORK_BYTES).await?;
    let body = String::from_utf8_lossy(&fetched.body);
    let page_title = extract_html_title(&body);
    let mut capped = strip_html_tags(&body);
    if let Some(title) = page_title
        && !capped.starts_with(&title)
    {
        capped = format!("Title: {title}\n{capped}");
    }
    if capped.len() > MAX_WEB_FETCH_TEXT_BYTES || fetched.truncated {
        truncate_utf8_in_place(&mut capped, MAX_WEB_FETCH_TEXT_BYTES);
        capped.push_str("...[truncated]");
    }

    Ok(ToolExecutionOutput {
        tool_name: "web_fetch".to_owned(),
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        ok: (200..300).contains(&fetched.status),
        summary: format!("fetch {} ({})", fetched.final_url, fetched.status),
        output_text: capped,
        diff_text: None,
        checkpoint_id: None,
        duration_ms: i64::try_from(started.elapsed().as_millis()).unwrap_or(0),
        media_attachments: Vec::new(),
    })
}

/// Searches the public web (or a user-configured loopback SearXNG/custom endpoint) via
/// `web_search::execute_search` (keyless OSS cascade by default, zero API keys required).
pub async fn tool_web_search_with_endpoint(
    web: &crate::ssrf::PublicWebTransport,
    query: &str,
    max_results: usize,
    endpoint: &str,
) -> BistreResult<ToolExecutionOutput> {
    crate::web_search::execute_search(web, query, max_results, endpoint).await
}

pub(crate) fn percent_decode_url(raw: &str) -> String {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let Ok(hex) = std::str::from_utf8(&bytes[i + 1..i + 3])
            && let Ok(val) = u8::from_str_radix(hex, 16)
        {
            out.push(val);
            i += 3;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

pub(crate) fn truncate_utf8_in_place(text: &mut String, max_bytes: usize) {
    text.truncate(text.floor_char_boundary(max_bytes));
}

pub(crate) fn extract_html_title(raw: &str) -> Option<String> {
    let re = Regex::new(r"(?is)<title[^>]*>(.*?)</title>").ok()?;
    let cap = re.captures(raw)?;
    let cleaned = strip_html_tags(cap.get(1)?.as_str());
    let clean = cleaned.trim();
    (!clean.is_empty()).then(|| clean.chars().take(200).collect())
}

pub(crate) fn strip_html_tags(raw: &str) -> String {
    let tag_re = match Regex::new(r"(?is)<(?:script|style)[^>]*>.*?</(?:script|style)>|<[^>]+>") {
        Ok(re) => re,
        Err(err) => {
            tracing::warn!(%err, "html tag pattern invalid; text returned unstripped");
            return raw.to_owned();
        }
    };
    let no_tags = tag_re.replace_all(raw, " ");
    no_tags.split_whitespace().collect::<Vec<_>>().join(" ")
}
