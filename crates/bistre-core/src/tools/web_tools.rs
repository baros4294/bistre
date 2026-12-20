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
/// Maximum raw HTML bytes scanned by boilerplate cleanup (`A-178`).
const MAX_HTML_PROCESS_BYTES: usize = 512 * 1024;
const MAX_ATTR_QUOTE_LOOKAHEAD: usize = 256;

/// Fetches a public HTTP(S) URL through `PublicWebTransport` (public-IP pinning, validated
/// redirects, streamed body cap) and returns clean Markdown or text.
pub(crate) async fn tool_web_fetch(
    web: &crate::ssrf::PublicWebTransport,
    url: &str,
) -> BistreResult<ToolExecutionOutput> {
    let started = Instant::now();
    let mut headers = HeaderMap::new();
    let accept = "text/markdown, text/html;q=0.9, text/plain;q=0.8, application/json;q=0.7";
    headers.insert(ACCEPT, HeaderValue::from_static(accept));
    let fetched = web
        .get_with_headers(url.trim(), &headers, MAX_WEB_FETCH_NETWORK_BYTES)
        .await?;
    let mime = fetched
        .content_type
        .split(';')
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    let rendered = format_fetched_body(&mime, &fetched.final_url, &fetched.body, fetched.truncated);
    let url_out = &fetched.final_url;
    Ok(ToolExecutionOutput {
        tool_name: "web_fetch".to_owned(),
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        ok: (200..300).contains(&fetched.status),
        summary: format!("fetch {url_out} ({})", fetched.status),
        output_text: format!(
            "<untrusted_web_content url=\"{url_out}\">\n{rendered}\n</untrusted_web_content>"
        ),
        diff_text: None,
        checkpoint_id: None,
        duration_ms: i64::try_from(started.elapsed().as_millis()).unwrap_or(0),
        media_attachments: Vec::new(),
    })
}

fn format_fetched_body(mime: &str, final_url: &str, bytes: &[u8], net_truncated: bool) -> String {
    let n = bytes.len();
    if mime == "application/octet-stream"
        || ["image/", "audio/", "video/"]
            .iter()
            .any(|p| mime.starts_with(p))
    {
        return format!("[Binary response not rendered: {mime}, {n} bytes from {final_url}]");
    }
    if mime == "application/pdf" || bytes.starts_with(b"%PDF-") {
        return format!(
            "[PDF response ({n} bytes) from {final_url}: binary PDF not decoded inline]"
        );
    }
    let body = String::from_utf8_lossy(bytes);
    let plain = matches!(
        mime,
        "text/markdown"
            | "text/plain"
            | "application/json"
            | "text/csv"
            | "application/xml"
            | "text/xml"
    );
    let rendered = if plain {
        body.trim().to_owned()
    } else {
        let md = html_to_markdown(&body, final_url);
        match extract_html_title(&body) {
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
        return if net_truncated {
            format!("{text}\n\n[response truncated at network byte cap]")
        } else {
            text
        };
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
/// `web_search::execute_search` (free keyless universal cascade, zero API keys required).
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
    let cleaned = strip_html_tags(RE_HTML_TITLE.as_ref()?.captures(raw)?.get(1)?.as_str());
    (!cleaned.is_empty()).then(|| cleaned.chars().take(200).collect())
}

pub(crate) fn strip_html_tags(raw: &str) -> String {
    decode_html_entities(&strip_html_raw(raw, " "))
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

/// Single-pass `O(N)` HTML tag/comment/raw-element stripper that never leaks `<script>`/`<style>`/
/// `<noscript>` blocks (closed or unclosed), quoted `>` inside attributes, or unclosed `<tag...`
/// fragments while preserving literal `<` (e.g. `1 < 2`).
fn strip_html_raw(raw: &str, sep: &str) -> String {
    let bytes = raw.as_bytes();
    let mut out = String::with_capacity(raw.len());
    let (mut i, mut last) = (0_usize, 0_usize);
    while let Some(&ch) = bytes.get(i) {
        if ch == b'<'
            && let Some(next) = skip_html_construct(bytes, i)
        {
            out.push_str(raw.get(last..i).unwrap_or(""));
            if !sep.is_empty() && !out.is_empty() && !out.ends_with(sep) {
                out.push_str(sep);
            }
            (i, last) = (next, next);
        } else {
            i += 1;
        }
    }
    out.push_str(raw.get(last..).unwrap_or(""));
    out
}

fn skip_html_construct(bytes: &[u8], start: usize) -> Option<usize> {
    let &after = bytes.get(start + 1)?;
    if bytes.get(start..start + 4) == Some(b"<!--") {
        let rest = bytes.get(start + 4..).unwrap_or(&[]);
        let end = rest
            .windows(3)
            .position(|w| w == b"-->")
            .map_or(bytes.len(), |rel| start + 4 + rel + 3);
        return Some(end);
    }
    if matches!(after, b'!' | b'?') {
        return Some(find_tag_end(bytes, start + 2));
    }
    let is_close = after == b'/' && bytes.get(start + 2).is_some_and(u8::is_ascii_alphabetic);
    if !after.is_ascii_alphabetic() && !is_close {
        return None;
    }
    let mut name_end = start + 1 + usize::from(is_close);
    while bytes
        .get(name_end)
        .is_some_and(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b':'))
    {
        name_end += 1;
    }
    let tag_end = find_tag_end(bytes, name_end);
    let tag = bytes.get(start + 1..name_end).unwrap_or(&[]);
    let is_raw = !is_close
        && bytes.get(tag_end.saturating_sub(2)) != Some(&b'/')
        && (tag.eq_ignore_ascii_case(b"script")
            || tag.eq_ignore_ascii_case(b"style")
            || tag.eq_ignore_ascii_case(b"noscript"));
    Some(if is_raw {
        find_closing_raw_tag(bytes, tag_end, tag)
    } else {
        tag_end
    })
}

fn find_tag_end(bytes: &[u8], mut i: usize) -> usize {
    while let Some(&b) = bytes.get(i) {
        if b == b'>' {
            return i + 1;
        }
        if matches!(b, b'"' | b'\'') {
            let win = bytes.get(i + 1..(i + 1 + MAX_ATTR_QUOTE_LOOKAHEAD).min(bytes.len()));
            if let Some(rel) = win.and_then(|s| s.iter().position(|&c| c == b)) {
                i += rel + 2;
                continue;
            }
        }
        i += 1;
    }
    bytes.len()
}

fn find_closing_raw_tag(bytes: &[u8], mut i: usize, tag: &[u8]) -> usize {
    let n = tag.len();
    while let Some(&b) = bytes.get(i) {
        if b == b'<'
            && bytes.get(i + 1) == Some(&b'/')
            && bytes
                .get(i + 2..i + 2 + n)
                .is_some_and(|s| s.eq_ignore_ascii_case(tag))
            && bytes
                .get(i + 2 + n)
                .is_none_or(|c| c.is_ascii_whitespace() || matches!(c, b'>' | b'/'))
        {
            return find_tag_end(bytes, i + 2 + n);
        }
        i += 1;
    }
    bytes.len()
}

/// Decodes common HTML named and numeric character references in `O(N)` time.
#[must_use]
pub(crate) fn decode_html_entities(raw: &str) -> String {
    if !raw.contains('&') {
        return raw.to_owned();
    }
    let mut out = String::with_capacity(raw.len());
    let mut rest = raw;
    while let Some((before, tail)) = rest.split_once('&') {
        out.push_str(before);
        let win = tail.as_bytes().get(..tail.len().min(12)).unwrap_or(&[]);
        if let Some(semi) = win.iter().position(|&b| b == b';')
            && semi > 0
            && let Some(entity) = tail.get(..semi)
            && let Some(ch) = decode_one_entity(entity)
        {
            out.push_str(&ch);
            rest = tail.get(semi + 1..).unwrap_or("");
            continue;
        }
        out.push('&');
        rest = tail;
    }
    out.push_str(rest);
    out
}

fn decode_one_entity(entity: &str) -> Option<String> {
    if let Some(num) = entity.strip_prefix('#') {
        let cp = match num.strip_prefix(['x', 'X']) {
            Some(hex) => u32::from_str_radix(hex, 16),
            None => num.parse::<u32>(),
        };
        return match cp {
            Ok(v) if v != 0 => char::from_u32(v).map(|c| c.to_string()),
            _ => None,
        };
    }
    let mapped = match entity.to_ascii_lowercase().as_str() {
        "amp" => "&",
        "lt" => "<",
        "gt" => ">",
        "quot" | "ldquo" | "rdquo" => "\"",
        "apos" | "lsquo" | "rsquo" => "'",
        "nbsp" => " ",
        "mdash" => " - ",
        "ndash" => "-",
        "hellip" => "...",
        _ => return None,
    };
    Some(mapped.to_owned())
}

/// Extracts main-content Markdown from HTML without a headless browser: removes boilerplate
/// chrome (`nav`, `header`, `footer`, `aside`, `script`, `style`, `svg`, `noscript`, `form`),
/// prefers `<main>` or `<article>`, preserves headings, code blocks, lists, and resolved links.
#[must_use]
pub(crate) fn html_to_markdown(raw_html: &str, base_url: &str) -> String {
    let bounded = if raw_html.len() > MAX_HTML_PROCESS_BYTES {
        raw_html
            .get(..raw_html.floor_char_boundary(MAX_HTML_PROCESS_BYTES))
            .unwrap_or(raw_html)
    } else {
        raw_html
    };
    let focused = extract_main_region(bounded).unwrap_or(bounded);
    let mut text = RE_BOILERPLATE.as_ref().map_or_else(
        || focused.to_owned(),
        |re| re.replace_all(focused, "\n").into_owned(),
    );
    text = convert_pre_code_blocks(&text);
    text = convert_headings(&text);
    text = convert_links(&text, base_url);
    text = convert_lists_and_breaks(&text);
    let stripped = strip_html_raw(&text, "");
    collapse_markdown_lines(&decode_html_entities(&stripped))
}

fn extract_main_region(html: &str) -> Option<&str> {
    [&*RE_MAIN_REGION, &*RE_ARTICLE_REGION]
        .into_iter()
        .find_map(|re| {
            let inner = re.as_ref()?.captures(html)?.get(1)?.as_str();
            (inner.len() >= 200).then_some(inner)
        })
}

fn convert_pre_code_blocks(html: &str) -> String {
    let Some(re) = RE_PRE_CODE.as_ref() else {
        return html.to_owned();
    };
    re.replace_all(html, |c: &regex::Captures<'_>| {
        let plain = strip_html_raw(c.get(1).map_or("", |m| m.as_str()), "");
        format!("\n\n```\n{}\n```\n\n", plain.trim())
    })
    .into_owned()
}

fn convert_headings(html: &str) -> String {
    let Some(re) = RE_HEADING.as_ref() else {
        return html.to_owned();
    };
    re.replace_all(html, |caps: &regex::Captures<'_>| {
        let lvl = caps
            .get(1)
            .and_then(|m| m.as_str().bytes().next())
            .map_or(2, |b| usize::from(b.saturating_sub(b'0')))
            .clamp(1, 6);
        let raw_body = strip_html_raw(caps.get(2).map_or("", |m| m.as_str()), " ");
        let body = raw_body.split_whitespace().collect::<Vec<_>>().join(" ");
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
        let decoded = decode_html_entities(caps.get(1).map_or("", |m| m.as_str()));
        let href: String = decoded.chars().filter(|c| !c.is_ascii_control()).collect();
        let href = href.trim();
        let label = strip_html_raw(caps.get(2).map_or("", |m| m.as_str()), " ")
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ");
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
    let rules = [
        (&*RE_LIST_ITEM, "\n- "),
        (&*RE_BLOCK_BREAK, "\n"),
        (&*RE_TABLE_CELL, " | "),
        (&*RE_INLINE_CODE, "`$1`"),
    ];
    rules
        .into_iter()
        .fold(html.to_owned(), |acc, (re, rep)| match re.as_ref() {
            Some(r) => r.replace_all(&acc, rep).into_owned(),
            None => acc,
        })
}

fn collapse_markdown_lines(raw: &str) -> String {
    let (mut out, mut blanks, mut in_fence) = (Vec::new(), 0_usize, false);
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with("```") {
            in_fence = !in_fence;
            blanks = 0;
            out.push(trimmed.to_owned());
        } else if in_fence {
            out.push(line.trim_end().to_owned());
        } else if trimmed.is_empty() {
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

    #[test]
    fn strip_html_handles_unclosed_scripts_quoted_gt_comments_and_entities() {
        let messy = concat!(
            r#"<p title="a > b">Hello<!-- x -> y --> 1 < 2 &rsquo;ok&rsquo;</p>"#,
            r#"<script>steal();<div class="cut"#
        );
        assert_eq!(strip_html_tags(messy), "Hello 1 < 2 'ok'");
        assert_eq!(strip_html_tags("Keep<STYLE>body{color:red}"), "Keep");
        assert_eq!(strip_html_tags("Clean<div class=\"truncated"), "Clean");
        let title = extract_html_title("<title>A &amp;lt;b&amp;gt; B</title>");
        assert_eq!(title.as_deref(), Some("A &lt;b&gt; B"));
        assert_eq!(decode_html_entities(&"&".repeat(20_000)).len(), 20_000);
    }
}
