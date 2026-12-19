//! The `web_fetch` and `web_search` tools (split out of `tools.rs`).
//!
//! `web_fetch` negotiates `text/markdown` first (Cloudflare Markdown for Agents, modern docs),
//! rejects raw binary/media bodies fail-closed, extracts clean main-content Markdown from HTML
//! (headings, fenced code blocks, lists, resolved links, decoded entities), and caps output with
//! head + tail truncation.

use crate::tools::ToolExecutionOutput;
use bistre_protocol::{BistreResult, ToolRiskTier};
use regex::Regex;
use reqwest::header::{ACCEPT, HeaderMap, HeaderValue};
use std::sync::LazyLock;
use std::time::Instant;

macro_rules! web_re {
    ($pat:literal) => {
        LazyLock::new(|| crate::compile_static_regex!($pat, "web_tools"))
    };
}
static RE_HTML_TITLE: LazyLock<Option<Regex>> = web_re!(r"(?is)<title[^>]*>(.*?)</title>");
static RE_STRIP_TAGS: LazyLock<Option<Regex>> =
    web_re!(r"(?is)<(?:script|style)[^>]*>.*?</(?:script|style)>|<[^>]+>");
static RE_ANY_TAG: LazyLock<Option<Regex>> = web_re!(r"(?is)<[^>]+>");
static RE_MAIN_REGION: LazyLock<Option<Regex>> = web_re!(r"(?is)<main\b[^>]*>(.*?)</main>");
static RE_ARTICLE_REGION: LazyLock<Option<Regex>> =
    web_re!(r"(?is)<article\b[^>]*>(.*?)</article>");
static RE_BOILERPLATE: LazyLock<Option<Regex>> = web_re!(
    r"(?is)<script\b[^>]*>.*?</script>|<style\b[^>]*>.*?</style>|<noscript\b[^>]*>.*?</noscript>|<svg\b[^>]*>.*?</svg>|<nav\b[^>]*>.*?</nav>|<header\b[^>]*>.*?</header>|<footer\b[^>]*>.*?</footer>|<aside\b[^>]*>.*?</aside>|<form\b[^>]*>.*?</form>|<!--.*?-->"
);
static RE_PRE_CODE: LazyLock<Option<Regex>> =
    web_re!(r"(?is)<pre\b[^>]*>\s*(?:<code\b[^>]*>)?(.*?)(?:</code>)?\s*</pre>");
static RE_HEADING: LazyLock<Option<Regex>> = web_re!(r"(?is)<h([1-6])\b[^>]*>(.*?)</h[1-6]>");
static RE_LINK: LazyLock<Option<Regex>> =
    web_re!(r#"(?is)<a\b[^>]*href=["']([^"']+)["'][^>]*>(.*?)</a>"#);
static RE_LIST_ITEM: LazyLock<Option<Regex>> = web_re!(r"(?is)<li\b[^>]*>");
static RE_BLOCK_BREAK: LazyLock<Option<Regex>> =
    web_re!(r"(?is)</(?:p|div|section|tr|li|blockquote|ul|ol|table)>|<br\s*/?>");
static RE_TABLE_CELL: LazyLock<Option<Regex>> = web_re!(r"(?is)</(?:td|th)>");
static RE_INLINE_CODE: LazyLock<Option<Regex>> = web_re!(r"(?is)<code\b[^>]*>(.*?)</code>");

/// Maximum bytes read from the network for one `web_fetch` (socket-level stream cap).
pub(crate) const MAX_WEB_FETCH_NETWORK_BYTES: usize = 2 * 1024 * 1024;
/// Maximum readable text returned directly to the model from one `web_fetch` (24 KiB).
pub(crate) const MAX_WEB_FETCH_TEXT_BYTES: usize = 24 * 1024;
/// Maximum raw HTML bytes scanned by regex boilerplate cleanup (`A-178`).
const MAX_HTML_PROCESS_BYTES: usize = 512 * 1024;

fn fetch_headers() -> HeaderMap {
    let mut h = HeaderMap::new();
    h.insert(
        ACCEPT,
        HeaderValue::from_static(
            "text/markdown, text/html;q=0.9, text/plain;q=0.8, application/json;q=0.7",
        ),
    );
    h
}

/// Fetches a public HTTP(S) URL through `PublicWebTransport` (public-IP pinning, validated
/// redirects, streamed body cap) and returns clean Markdown or text.
pub(crate) async fn tool_web_fetch(
    web: &crate::ssrf::PublicWebTransport,
    url: &str,
) -> BistreResult<ToolExecutionOutput> {
    let started = Instant::now();
    let clean_url = url.trim();
    let fetched = web
        .get_with_headers(clean_url, &fetch_headers(), MAX_WEB_FETCH_NETWORK_BYTES)
        .await?;
    let mime = fetched
        .content_type
        .split(';')
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    let rendered = format_fetched_body(&mime, &fetched.final_url, &fetched.body, fetched.truncated);
    let output_text = format!(
        "<untrusted_web_content url=\"{}\">\n{rendered}\n</untrusted_web_content>",
        fetched.final_url
    );

    Ok(ToolExecutionOutput {
        tool_name: "web_fetch".to_owned(),
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        ok: (200..300).contains(&fetched.status),
        summary: format!("fetch {} ({})", fetched.final_url, fetched.status),
        output_text,
        diff_text: None,
        checkpoint_id: None,
        duration_ms: i64::try_from(started.elapsed().as_millis()).unwrap_or(0),
        media_attachments: Vec::new(),
    })
}

fn format_fetched_body(mime: &str, final_url: &str, bytes: &[u8], net_truncated: bool) -> String {
    if mime.starts_with("image/")
        || mime.starts_with("audio/")
        || mime.starts_with("video/")
        || mime == "application/octet-stream"
    {
        return format!(
            "[Binary response not rendered: {mime}, {} bytes from {final_url}]",
            bytes.len()
        );
    }
    if mime == "application/pdf" || bytes.starts_with(b"%PDF-") {
        return format!(
            "[PDF response ({} bytes) from {final_url}: binary PDF not decoded inline]",
            bytes.len()
        );
    }
    let body = String::from_utf8_lossy(bytes);
    let rendered = if mime == "text/markdown"
        || mime == "text/plain"
        || mime == "application/json"
        || mime == "text/csv"
        || mime == "application/xml"
        || mime == "text/xml"
    {
        body.trim().to_owned()
    } else {
        let title = extract_html_title(&body);
        let md = html_to_markdown(&body, final_url);
        match title {
            Some(t) if !md.starts_with(&format!("# {t}")) && !md.starts_with(&t) => {
                format!("# {t}\n\n{md}")
            }
            _ => md,
        }
    };
    truncate_head_tail(rendered, MAX_WEB_FETCH_TEXT_BYTES, net_truncated)
}

/// Keeps 50% head + 50% tail when `text` exceeds `max_bytes` so endings and footers survive.
pub(crate) fn truncate_head_tail(text: String, max_bytes: usize, net_truncated: bool) -> String {
    if text.len() <= max_bytes {
        if net_truncated {
            return format!("{text}\n\n[response truncated at network byte cap]");
        }
        return text;
    }
    let half = max_bytes / 2;
    let head_end = text.floor_char_boundary(half);
    let tail_start = text.ceil_char_boundary(text.len().saturating_sub(half));
    let omitted = text
        .len()
        .saturating_sub(head_end + (text.len() - tail_start));
    format!(
        "{}\n\n[... {omitted} bytes omitted ...]\n\n{}",
        text.get(..head_end).unwrap_or(&text),
        text.get(tail_start..).unwrap_or("")
    )
}

/// Searches the public web (or a user-configured loopback SearXNG/custom endpoint) via
/// `web_search::execute_search` (free keyless universal cascade by default, zero API keys required).
pub(crate) async fn tool_web_search_with_endpoint(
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
    while let Some(&b) = bytes.get(i) {
        if b == b'%'
            && let Some(pair) = bytes.get(i + 1..i + 3)
            && let Ok(hex) = std::str::from_utf8(pair)
            && let Ok(val) = u8::from_str_radix(hex, 16)
        {
            out.push(val);
            i += 3;
            continue;
        }
        out.push(b);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

pub(crate) fn extract_html_title(raw: &str) -> Option<String> {
    let cap = RE_HTML_TITLE.as_ref()?.captures(raw)?;
    let cleaned = decode_html_entities(&strip_html_tags(cap.get(1)?.as_str()));
    let clean = cleaned.trim();
    (!clean.is_empty()).then(|| clean.chars().take(200).collect())
}

pub(crate) fn strip_html_tags(raw: &str) -> String {
    let Some(tag_re) = RE_STRIP_TAGS.as_ref() else {
        return raw.to_owned();
    };
    let no_tags = tag_re.replace_all(raw, " ");
    decode_html_entities(&no_tags)
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

/// Decodes common HTML named and numeric character references (`&amp;`, `&#39;`, `&#x27;`, etc.).
#[must_use]
pub(crate) fn decode_html_entities(raw: &str) -> String {
    if !raw.contains('&') {
        return raw.to_owned();
    }
    let mut out = String::with_capacity(raw.len());
    let mut rest = raw;
    while let Some((before, tail)) = rest.split_once('&') {
        out.push_str(before);
        if let Some((entity, after_semi)) = tail.split_once(';')
            && !entity.is_empty()
            && entity.len() <= 10
            && let Some(ch) = decode_one_entity(entity)
        {
            out.push_str(&ch);
            rest = after_semi;
            continue;
        }
        out.push('&');
        rest = tail;
    }
    out.push_str(rest);
    out
}

fn decode_one_entity(entity: &str) -> Option<String> {
    match entity {
        "amp" => Some("&".to_owned()),
        "lt" => Some("<".to_owned()),
        "gt" => Some(">".to_owned()),
        "quot" => Some("\"".to_owned()),
        "apos" => Some("'".to_owned()),
        "nbsp" => Some(" ".to_owned()),
        "mdash" => Some(" - ".to_owned()),
        "ndash" => Some("-".to_owned()),
        _ => {
            if let Some(hex) = entity
                .strip_prefix("#x")
                .or_else(|| entity.strip_prefix("#X"))
            {
                let Ok(cp) = u32::from_str_radix(hex, 16) else {
                    return None;
                };
                return char::from_u32(cp).map(|c| c.to_string());
            }
            if let Some(dec) = entity.strip_prefix('#') {
                let Ok(cp) = dec.parse::<u32>() else {
                    return None;
                };
                return char::from_u32(cp).map(|c| c.to_string());
            }
            None
        }
    }
}

/// Extracts main-content Markdown from HTML without a headless browser: removes boilerplate
/// chrome (`nav`, `header`, `footer`, `aside`, `script`, `style`, `svg`, `noscript`, `form`),
/// prefers `<main>` or `<article>`, preserves headings, code blocks, lists, and resolved links.
#[must_use]
pub(crate) fn html_to_markdown(raw_html: &str, base_url: &str) -> String {
    let bounded = if raw_html.len() > MAX_HTML_PROCESS_BYTES {
        let cut = raw_html.floor_char_boundary(MAX_HTML_PROCESS_BYTES);
        raw_html.get(..cut).unwrap_or(raw_html)
    } else {
        raw_html
    };
    let focused = extract_main_region(bounded).unwrap_or(bounded);
    let mut text = strip_boilerplate_blocks(focused);
    text = convert_pre_code_blocks(&text);
    text = convert_headings(&text);
    text = convert_links(&text, base_url);
    text = convert_lists_and_breaks(&text);
    let stripped = RE_ANY_TAG
        .as_ref()
        .map_or_else(|| text.clone(), |re| re.replace_all(&text, "").into_owned());
    collapse_markdown_lines(&decode_html_entities(&stripped))
}

fn extract_main_region(html: &str) -> Option<&str> {
    for re in [&*RE_MAIN_REGION, &*RE_ARTICLE_REGION] {
        if let Some(re) = re.as_ref()
            && let Some(cap) = re.captures(html)
            && let Some(inner) = cap.get(1)
            && inner.as_str().len() >= 200
        {
            return Some(inner.as_str());
        }
    }
    None
}

fn strip_boilerplate_blocks(html: &str) -> String {
    RE_BOILERPLATE.as_ref().map_or_else(
        || html.to_owned(),
        |re| re.replace_all(html, "\n").into_owned(),
    )
}

fn convert_pre_code_blocks(html: &str) -> String {
    let Some(re) = RE_PRE_CODE.as_ref() else {
        return html.to_owned();
    };
    re.replace_all(html, |caps: &regex::Captures<'_>| {
        let raw_code = caps.get(1).map_or("", |m| m.as_str());
        let plain = RE_ANY_TAG.as_ref().map_or_else(
            || raw_code.to_owned(),
            |r| r.replace_all(raw_code, "").into_owned(),
        );
        format!("\n\n```\n{}\n```\n\n", plain.trim())
    })
    .into_owned()
}

fn convert_headings(html: &str) -> String {
    let Some(re) = RE_HEADING.as_ref() else {
        return html.to_owned();
    };
    re.replace_all(html, |caps: &regex::Captures<'_>| {
        let lvl = if let Some(m) = caps.get(1)
            && let Ok(n) = m.as_str().parse::<usize>()
        {
            n
        } else {
            2
        }
        .clamp(1, 6);
        let body = strip_html_tags(caps.get(2).map_or("", |m| m.as_str()));
        if body.is_empty() {
            String::new()
        } else {
            format!("\n\n{} {body}\n\n", "#".repeat(lvl))
        }
    })
    .into_owned()
}

fn convert_links(html: &str, base_url: &str) -> String {
    let Some(re) = RE_LINK.as_ref() else {
        return html.to_owned();
    };
    let parsed_base = reqwest::Url::parse(base_url);
    re.replace_all(html, |caps: &regex::Captures<'_>| {
        let raw_href = caps.get(1).map_or("", |m| m.as_str());
        let clean_href: String = raw_href.chars().filter(|c| !c.is_ascii_control()).collect();
        let href = clean_href.trim();
        let label = strip_html_tags(caps.get(2).map_or("", |m| m.as_str()));
        if label.is_empty() || href.is_empty() || href.starts_with('#') {
            return label;
        }
        let parsed = match parsed_base.as_ref() {
            Ok(base) => base.join(href),
            Err(_) => reqwest::Url::parse(href),
        };
        match parsed {
            Ok(u) if matches!(u.scheme(), "http" | "https") => format!("[{label}]({u})"),
            Ok(_) | Err(_) => label,
        }
    })
    .into_owned()
}

fn convert_lists_and_breaks(html: &str) -> String {
    let mut out = html.to_owned();
    if let Some(re) = RE_LIST_ITEM.as_ref() {
        out = re.replace_all(&out, "\n- ").into_owned();
    }
    if let Some(re) = RE_BLOCK_BREAK.as_ref() {
        out = re.replace_all(&out, "\n").into_owned();
    }
    if let Some(re) = RE_TABLE_CELL.as_ref() {
        out = re.replace_all(&out, " | ").into_owned();
    }
    if let Some(re) = RE_INLINE_CODE.as_ref() {
        out = re.replace_all(&out, "`$1`").into_owned();
    }
    out
}

fn collapse_markdown_lines(raw: &str) -> String {
    let mut out = Vec::new();
    let mut blanks = 0_usize;
    let mut in_fence = false;
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with("```") {
            in_fence = !in_fence;
            blanks = 0;
            out.push(trimmed.to_owned());
            continue;
        }
        if in_fence {
            out.push(line.trim_end().to_owned());
            continue;
        }
        if trimmed.is_empty() {
            blanks += 1;
            if blanks <= 1 {
                out.push(String::new());
            }
        } else {
            blanks = 0;
            out.push(trimmed.split_whitespace().collect::<Vec<_>>().join(" "));
        }
    }
    out.join("\n").trim().to_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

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
    fn truncate_head_tail_preserves_both_ends() {
        let text = format!("START_{}_END", "x".repeat(40_000));
        let clipped = truncate_head_tail(text, 2_000, false);
        assert!(clipped.starts_with("START_"), "{clipped}");
        assert!(clipped.ends_with("_END"), "{clipped}");
        assert!(clipped.contains("bytes omitted"), "{clipped}");
    }
}
