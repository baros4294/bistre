//! The `web_fetch` and `web_search` tools (split out of `tools.rs`).
//!
//! `web_fetch` negotiates `text/markdown` first (Cloudflare Markdown for Agents, modern docs),
//! rejects raw binary/media bodies fail-closed, extracts clean main-content Markdown from HTML
//! (headings, fenced code blocks, lists, resolved links, decoded entities), and caps output with
//! head + tail truncation.

use crate::http_types::{ACCEPT, HeaderMap, HeaderValue};
use crate::tools::ToolExecutionOutput;
use bistre_protocol::{BistreResult, NetworkHostScope, ToolRiskTier};
use std::time::Instant;

/// Maximum bytes read from the network for one `web_fetch` (socket-level stream cap).
pub(crate) const MAX_WEB_FETCH_NETWORK_BYTES: usize = 2 * 1024 * 1024;
/// Maximum readable text returned directly to the model from one `web_fetch` (24 KiB).
pub(crate) const MAX_WEB_FETCH_TEXT_BYTES: usize = 24 * 1024;
/// Maximum raw HTML bytes scanned by boilerplate cleanup.
const MAX_HTML_PROCESS_BYTES: usize = 512 * 1024;
const MAX_ATTR_QUOTE_LOOKAHEAD: usize = 256;
const MIN_FOCUS_REGION_BYTES: usize = 200;

/// Fetches a public HTTP(S) URL through `PublicWebTransport` (public-IP pinning, validated
/// redirects, streamed body cap) and returns clean Markdown or text.
pub(crate) async fn tool_web_fetch(
    web: &crate::ssrf::PublicWebTransport,
    url: &str,
    host_scope: &NetworkHostScope,
) -> BistreResult<ToolExecutionOutput> {
    let started = Instant::now();
    let mut headers = HeaderMap::new();
    let accept = "text/markdown, text/html;q=0.9, text/plain;q=0.8, application/json;q=0.7";
    headers.insert(ACCEPT, HeaderValue::from_static(accept));
    let fetched = web
        .get_with_headers(
            url.trim(),
            &headers,
            MAX_WEB_FETCH_NETWORK_BYTES,
            host_scope,
        )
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
    Ok(ToolExecutionOutput::simple(
        "web_fetch",
        ToolRiskTier::Tier2ExternalSideEffect,
        (200..300).contains(&fetched.status),
        format!("fetch {url_out} ({})", fetched.status),
        crate::tools::untrusted::wrap_untrusted(&format!("web_fetch:{url_out}"), &rendered),
    )
    .with_duration(started))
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

/// Searches the public web (or a user-configured loopback `SearXNG`/custom endpoint) via
/// `web_search::tool_web_search`.
pub(crate) async fn tool_web_search_with_endpoint(
    web: &crate::ssrf::PublicWebTransport,
    query: &str,
    max_results: usize,
    endpoint: &str,
    host_scope: &NetworkHostScope,
) -> BistreResult<ToolExecutionOutput> {
    crate::web_search::tool_web_search(web, endpoint, query, max_results, host_scope).await
}

const RAW_TAGS: &[&str] = &["script", "style", "noscript"];
const SKIP_TAGS: &[&str] = &["svg", "nav", "header", "footer", "aside", "form"];
const BLOCK_CLOSE_TAGS: &[&str] = &[
    "p",
    "div",
    "section",
    "tr",
    "li",
    "blockquote",
    "ul",
    "ol",
    "table",
];

fn is_any_tag(tag: &str, list: &[&str]) -> bool {
    list.iter().any(|n| tag.eq_ignore_ascii_case(n))
}

fn heading_level(tag: &str) -> Option<usize> {
    match tag.as_bytes() {
        [b'h' | b'H', d @ b'1'..=b'6'] => Some(usize::from(d - b'0')),
        _ => None,
    }
}

pub(crate) fn extract_html_title(raw: &str) -> Option<String> {
    let mut scanner = HtmlScanner::new(raw);
    let mut title_start = None;
    while let Some(tok) = scanner.next_token() {
        let HtmlToken::Tag(t) = tok else {
            continue;
        };
        if !t.is_close && !t.self_closing && is_any_tag(t.name, RAW_TAGS) {
            scanner.skip_raw_element(t.name);
        } else if t.name.eq_ignore_ascii_case("title") {
            if !t.is_close && !t.self_closing && title_start.is_none() {
                title_start = Some(t.end);
            } else if t.is_close
                && let Some(from) = title_start
            {
                let cleaned = strip_html_tags(raw.get(from..t.start).unwrap_or(""));
                return (!cleaned.is_empty()).then(|| cleaned.chars().take(200).collect());
            }
        }
    }
    None
}

pub(crate) fn strip_html_tags(raw: &str) -> String {
    let decoded = decode_html_entities(&strip_html_raw(raw, " "));
    let mut out = String::with_capacity(decoded.len());
    push_collapsed_ws(&mut out, &decoded);
    out
}

fn strip_html_raw(raw: &str, sep: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut scanner = HtmlScanner::new(raw);
    while let Some(tok) = scanner.next_token() {
        match tok {
            HtmlToken::Text(text) => out.push_str(text),
            HtmlToken::Tag(t) => {
                if !t.is_close && !t.self_closing && is_any_tag(t.name, RAW_TAGS) {
                    scanner.skip_raw_element(t.name);
                }
                if !sep.is_empty() && !out.is_empty() && !out.ends_with(sep) {
                    out.push_str(sep);
                }
            }
            HtmlToken::Skip => {
                if !sep.is_empty() && !out.is_empty() && !out.ends_with(sep) {
                    out.push_str(sep);
                }
            }
        }
    }
    out
}

struct HtmlTag<'a> {
    name: &'a str,
    attrs: &'a str,
    is_close: bool,
    self_closing: bool,
    start: usize,
    end: usize,
}

enum HtmlToken<'a> {
    Text(&'a str),
    Skip,
    Tag(HtmlTag<'a>),
}

struct HtmlScanner<'a> {
    src: &'a str,
    pos: usize,
}

impl<'a> HtmlScanner<'a> {
    fn new(src: &'a str) -> Self {
        Self { src, pos: 0 }
    }

    fn skip_raw_element(&mut self, tag: &str) {
        self.pos = find_closing_raw_tag(self.src.as_bytes(), self.pos, tag.as_bytes());
    }

    fn next_token(&mut self) -> Option<HtmlToken<'a>> {
        let bytes = self.src.as_bytes();
        if self.pos >= bytes.len() {
            return None;
        }
        let start = self.pos;
        let mut i = start;
        while let Some(&ch) = bytes.get(i) {
            if ch == b'<' {
                if let Some((tok, next)) = self.scan_construct(bytes, i) {
                    if i > start {
                        self.pos = i;
                        return Some(HtmlToken::Text(self.src.get(start..i).unwrap_or("")));
                    }
                    self.pos = next;
                    return Some(tok);
                }
                i += 1;
            } else {
                i += bytes
                    .get(i..)
                    .and_then(|s| s.iter().position(|&b| b == b'<'))
                    .unwrap_or(bytes.len() - i);
            }
        }
        self.pos = bytes.len();
        Some(HtmlToken::Text(self.src.get(start..).unwrap_or("")))
    }

    fn scan_construct(&self, bytes: &[u8], start: usize) -> Option<(HtmlToken<'a>, usize)> {
        let &after = bytes.get(start + 1)?;
        if bytes.get(start..start + 4) == Some(b"<!--") {
            let end = bytes
                .get(start + 4..)
                .and_then(|r| r.windows(3).position(|w| w == b"-->"))
                .map_or(bytes.len(), |rel| start + 4 + rel + 3);
            return Some((HtmlToken::Skip, end));
        }
        if matches!(after, b'!' | b'?') {
            return Some((HtmlToken::Skip, find_tag_end(bytes, start + 2)));
        }
        let is_close = after == b'/' && bytes.get(start + 2).is_some_and(u8::is_ascii_alphabetic);
        if !after.is_ascii_alphabetic() && !is_close {
            return None;
        }
        let name_start = start + 1 + usize::from(is_close);
        let mut name_end = name_start;
        while bytes
            .get(name_end)
            .is_some_and(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b':'))
        {
            name_end += 1;
        }
        let end = find_tag_end(bytes, name_end);
        let closed = end > name_end && bytes.get(end - 1) == Some(&b'>');
        let inner_end = if closed { end - 1 } else { end };
        let self_closing =
            !is_close && closed && bytes.get(inner_end.saturating_sub(1)) == Some(&b'/');
        let attr_end = inner_end.saturating_sub(usize::from(self_closing));
        let tag = HtmlTag {
            name: self.src.get(name_start..name_end).unwrap_or(""),
            attrs: self.src.get(name_end..attr_end).unwrap_or(""),
            is_close,
            self_closing,
            start,
            end,
        };
        Some((HtmlToken::Tag(tag), end))
    }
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
    push_decoded_entities(&mut out, raw);
    out
}

fn push_decoded_entities(out: &mut String, mut rest: &str) {
    while let Some((before, tail)) = rest.split_once('&') {
        out.push_str(before);
        let win = tail.as_bytes().get(..tail.len().min(12)).unwrap_or(&[]);
        if let Some(semi) = win.iter().position(|&b| b == b';')
            && semi > 0
            && let Some(entity) = tail.get(..semi)
            && push_one_entity(out, entity)
        {
            rest = tail.get(semi + 1..).unwrap_or("");
            continue;
        }
        out.push('&');
        rest = tail;
    }
    out.push_str(rest);
}

fn push_one_entity(out: &mut String, entity: &str) -> bool {
    if let Some(num) = entity.strip_prefix('#') {
        let cp = match num.strip_prefix(['x', 'X']) {
            Some(hex) => u32::from_str_radix(hex, 16),
            None => num.parse::<u32>(),
        };
        if let Ok(v) = cp
            && v != 0
            && let Some(ch) = char::from_u32(v)
        {
            out.push(ch);
            return true;
        }
        return false;
    }
    let mut lower = [0_u8; 12];
    let bytes = entity.as_bytes();
    let Some(dst_slice) = lower.get_mut(..bytes.len()) else {
        return false;
    };
    for (dst, &src) in dst_slice.iter_mut().zip(bytes) {
        *dst = src.to_ascii_lowercase();
    }
    let mapped = match &*dst_slice {
        b"amp" => "&",
        b"lt" => "<",
        b"gt" => ">",
        b"quot" | b"ldquo" | b"rdquo" => "\"",
        b"apos" | b"lsquo" | b"rsquo" => "'",
        b"nbsp" => " ",
        b"mdash" => " - ",
        b"ndash" => "-",
        b"hellip" => "...",
        _ => return false,
    };
    out.push_str(mapped);
    true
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
    let focused = find_focus_region(bounded);
    let mut emitter = MarkdownEmitter::new(base_url, focused.len());
    emitter.run(focused);
    collapse_markdown_lines(&emitter.out)
}

#[derive(Default)]
struct RegionTracker {
    depth: usize,
    start: Option<usize>,
}

impl RegionTracker {
    fn step<'a>(&mut self, html: &'a str, t: &HtmlTag<'_>) -> Option<&'a str> {
        if !t.is_close && !t.self_closing {
            if self.depth == 0 {
                self.start = Some(t.end);
            }
            self.depth += 1;
        } else if t.is_close && self.depth > 0 {
            self.depth -= 1;
            if self.depth == 0
                && let Some(from) = self.start.take()
                && t.start.saturating_sub(from) >= MIN_FOCUS_REGION_BYTES
            {
                return html.get(from..t.start);
            }
        }
        None
    }
}

fn find_focus_region(html: &str) -> &str {
    let mut scanner = HtmlScanner::new(html);
    let (mut main_r, mut art_r, mut best_art) =
        (RegionTracker::default(), RegionTracker::default(), None);
    while let Some(tok) = scanner.next_token() {
        let HtmlToken::Tag(t) = tok else {
            continue;
        };
        if !t.is_close && !t.self_closing && is_any_tag(t.name, RAW_TAGS) {
            scanner.skip_raw_element(t.name);
        } else if t.name.eq_ignore_ascii_case("main") {
            if let Some(slice) = main_r.step(html, &t) {
                return slice;
            }
        } else if t.name.eq_ignore_ascii_case("article")
            && best_art.is_none()
            && let Some(slice) = art_r.step(html, &t)
        {
            best_art = Some(slice);
        }
    }
    best_art.unwrap_or(html)
}

fn extract_attr<'a>(mut rest: &'a str, target: &str) -> Option<&'a str> {
    while !rest.is_empty() {
        rest = rest.trim_start();
        let name_end = rest
            .bytes()
            .position(|b| !(b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b':')))
            .unwrap_or(rest.len());
        let Some((name, tail)) = (name_end > 0)
            .then(|| rest.split_at_checked(name_end))
            .flatten()
        else {
            let mut chars = rest.chars();
            chars.next();
            rest = chars.as_str();
            continue;
        };
        let Some(after_eq) = tail.trim_start().strip_prefix('=') else {
            rest = tail;
            continue;
        };
        let after_eq = after_eq.trim_start();
        let (val, next) = match after_eq.as_bytes().first() {
            Some(&q @ (b'"' | b'\'')) => {
                let inner = after_eq.get(1..).unwrap_or("");
                inner.split_once(char::from(q)).unwrap_or((inner, ""))
            }
            Some(_) => {
                let end = after_eq
                    .bytes()
                    .position(|b| b.is_ascii_whitespace())
                    .unwrap_or(after_eq.len());
                after_eq.split_at_checked(end).unwrap_or((after_eq, ""))
            }
            None => return None,
        };
        if name.eq_ignore_ascii_case(target) {
            return Some(val);
        }
        rest = next;
    }
    None
}

#[derive(Default)]
struct MarkdownEmitter<'a> {
    base_url: Option<crate::url_parse::Url>,
    out: String,
    skip_tag: Option<&'a str>,
    skip_depth: usize,
    pre_depth: usize,
    pre_buf: String,
    heading: Option<(usize, String)>,
    link: Option<(Option<String>, String)>,
    in_inline_code: bool,
}

impl<'a> MarkdownEmitter<'a> {
    fn new(base_url: &str, cap: usize) -> Self {
        let base_url = match crate::url_parse::Url::parse(base_url) {
            Ok(u) => Some(u),
            Err(_) => None,
        };
        Self {
            base_url,
            out: String::with_capacity(cap.min(MAX_WEB_FETCH_TEXT_BYTES * 2)),
            ..Self::default()
        }
    }

    fn run(&mut self, html: &'a str) {
        let mut scanner = HtmlScanner::new(html);
        while let Some(tok) = scanner.next_token() {
            match tok {
                HtmlToken::Text(text) if self.skip_tag.is_none() => {
                    let dst = if self.pre_depth > 0 {
                        &mut self.pre_buf
                    } else {
                        self.active_buf()
                    };
                    push_decoded_entities(dst, text);
                }
                HtmlToken::Tag(t) => self.on_tag(&mut scanner, &t),
                HtmlToken::Text(_) | HtmlToken::Skip => {}
            }
        }
        if self.pre_depth > 0 {
            self.pre_depth = 0;
            self.flush_pre();
        }
        if self.in_inline_code {
            self.in_inline_code = false;
            self.active_buf().push('`');
        }
        self.flush_link();
        self.flush_heading();
    }

    fn active_buf(&mut self) -> &mut String {
        if let Some((_, ref mut buf)) = self.link {
            buf
        } else if let Some((_, ref mut buf)) = self.heading {
            buf
        } else {
            &mut self.out
        }
    }

    fn on_tag(&mut self, scanner: &mut HtmlScanner<'a>, t: &HtmlTag<'a>) {
        if !t.is_close && !t.self_closing && is_any_tag(t.name, RAW_TAGS) {
            scanner.skip_raw_element(t.name);
            if self.skip_tag.is_none() && self.pre_depth == 0 {
                self.push_break();
            }
            return;
        }
        if let Some(skip) = self.skip_tag {
            if t.name.eq_ignore_ascii_case(skip) {
                if !t.is_close && !t.self_closing {
                    self.skip_depth += 1;
                } else if t.is_close {
                    self.skip_depth = self.skip_depth.saturating_sub(1);
                    if self.skip_depth == 0 {
                        self.skip_tag = None;
                        self.push_break();
                    }
                }
            }
            return;
        }
        if self.pre_depth > 0 {
            if t.name.eq_ignore_ascii_case("pre") {
                if !t.is_close && !t.self_closing {
                    self.pre_depth += 1;
                } else if t.is_close {
                    self.pre_depth = self.pre_depth.saturating_sub(1);
                    if self.pre_depth == 0 {
                        self.flush_pre();
                    }
                }
            } else if !t.is_close && t.name.eq_ignore_ascii_case("br") {
                self.pre_buf.push('\n');
            }
            return;
        }
        if !t.is_close && !t.self_closing && is_any_tag(t.name, SKIP_TAGS) {
            (self.skip_tag, self.skip_depth) = (Some(t.name), 1);
            return;
        }
        self.on_content_tag(t);
    }

    fn on_content_tag(&mut self, t: &HtmlTag<'_>) {
        if t.name.eq_ignore_ascii_case("pre") && !t.is_close && !t.self_closing {
            self.flush_link();
            self.flush_heading();
            (self.pre_depth, self.pre_buf) = (1, String::new());
        } else if let Some(lvl) = heading_level(t.name) {
            if self.link.is_none() {
                if !t.is_close && !t.self_closing {
                    self.flush_heading();
                    self.heading = Some((lvl, String::new()));
                } else if t.is_close {
                    self.flush_link();
                    self.flush_heading();
                }
            }
        } else if t.name.eq_ignore_ascii_case("a") {
            self.flush_link();
            if !t.is_close && !t.self_closing {
                let resolved = extract_attr(t.attrs, "href").and_then(|h| self.resolve_href(h));
                self.link = Some((resolved, String::new()));
            }
        } else if t.name.eq_ignore_ascii_case("code") {
            let toggle = (!t.is_close && !t.self_closing && !self.in_inline_code)
                || (t.is_close && self.in_inline_code);
            if toggle {
                self.in_inline_code = !self.in_inline_code;
                self.active_buf().push('`');
            }
        } else if !t.is_close && t.name.eq_ignore_ascii_case("li") {
            if self.link.is_none() && self.heading.is_none() {
                self.out.push_str("\n- ");
            }
        } else if t.is_close && is_any_tag(t.name, &["td", "th"]) {
            self.active_buf().push_str(" | ");
        } else if (!t.is_close && t.name.eq_ignore_ascii_case("br"))
            || (t.is_close && is_any_tag(t.name, BLOCK_CLOSE_TAGS))
        {
            self.push_break();
        }
    }

    fn push_break(&mut self) {
        if self.link.is_some() || self.heading.is_some() {
            let buf = self.active_buf();
            if !buf.ends_with(' ') {
                buf.push(' ');
            }
        } else {
            self.out.push('\n');
        }
    }

    fn flush_pre(&mut self) {
        push_parts(
            &mut self.out,
            &["\n\n```\n", self.pre_buf.trim(), "\n```\n\n"],
        );
        self.pre_buf.clear();
    }

    fn flush_heading(&mut self) {
        let Some((lvl, raw)) = self.heading.take() else {
            return;
        };
        let mut body = String::with_capacity(raw.len());
        push_collapsed_ws(&mut body, &raw);
        if !body.is_empty() {
            let hashes = "######".get(..lvl.clamp(1, 6)).unwrap_or("##");
            push_parts(&mut self.out, &["\n\n", hashes, " ", &body, "\n\n"]);
        }
    }

    fn flush_link(&mut self) {
        let Some((resolved, raw)) = self.link.take() else {
            return;
        };
        let mut label = String::with_capacity(raw.len());
        push_collapsed_ws(&mut label, &raw);
        if !label.is_empty() {
            let target = self.active_buf();
            match resolved {
                Some(url) => push_parts(target, &["[", &label, "](", &url, ")"]),
                None => target.push_str(&label),
            }
        }
    }

    fn resolve_href(&self, raw_href: &str) -> Option<String> {
        let decoded = decode_html_entities(raw_href);
        let cleaned: String = decoded.chars().filter(|c| !c.is_ascii_control()).collect();
        let href = cleaned.trim();
        if href.is_empty() || href.starts_with('#') {
            return None;
        }
        let parsed = match self.base_url.as_ref() {
            Some(base) => base.join(href),
            None => crate::url_parse::Url::parse(href),
        };
        match parsed {
            Ok(u) if matches!(u.scheme(), "http" | "https") => Some(u.to_string()),
            Ok(_) | Err(_) => None,
        }
    }
}

fn push_parts(out: &mut String, parts: &[&str]) {
    for part in parts {
        out.push_str(part);
    }
}

fn push_collapsed_ws(out: &mut String, raw: &str) {
    for (idx, word) in raw.split_whitespace().enumerate() {
        if idx > 0 {
            out.push(' ');
        }
        out.push_str(word);
    }
}

fn collapse_markdown_lines(raw: &str) -> String {
    let (mut out, mut blanks, mut in_fence) = (String::with_capacity(raw.len()), 0_usize, false);
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with("```") || in_fence {
            if trimmed.starts_with("```") {
                (in_fence, blanks) = (!in_fence, 0);
            }
            if !out.is_empty() {
                out.push('\n');
            }
            out.push_str(if trimmed.starts_with("```") {
                trimmed
            } else {
                line.trim_end()
            });
        } else if trimmed.is_empty() {
            blanks += 1;
            if blanks <= 1 && !out.is_empty() {
                out.push('\n');
            }
        } else {
            blanks = 0;
            if !out.is_empty() {
                out.push('\n');
            }
            push_collapsed_ws(&mut out, trimmed);
        }
    }
    out.truncate(out.trim_end().len());
    out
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

    #[test]
    fn nested_article_and_nested_boilerplate_preserve_outer_content() {
        let filler = "Primary article body text. ".repeat(10);
        let html = format!(
            concat!(
                "<html><body>",
                "<nav>Outer nav<nav>Inner nav</nav>Trailing nav leak</nav>",
                "<article>",
                "<h1>Main Story</h1>",
                "<p>{filler}</p>",
                "<aside>Outer aside<aside>Inner aside</aside>Trailing aside leak</aside>",
                "<svg><g><svg><path d='M0 0'/></svg>Trailing svg leak</g></svg>",
                "<article><p>Embedded quote card</p></article>",
                "<p>Conclusion after nested article.</p>",
                "</article>",
                "</body></html>"
            ),
            filler = filler
        );
        let md = html_to_markdown(&html, "https://example.com/news");
        assert!(md.contains("# Main Story"), "{md}");
        assert!(md.contains("Embedded quote card"), "{md}");
        assert!(md.contains("Conclusion after nested article."), "{md}");
        assert!(!md.contains("Trailing nav leak"), "{md}");
        assert!(!md.contains("Trailing aside leak"), "{md}");
        assert!(!md.contains("Trailing svg leak"), "{md}");
    }

    #[test]
    fn pre_code_preserves_html_markup_verbatim_without_transforms() {
        let html = concat!(
            "<main>",
            "<pre><code>",
            "&lt;h1&gt;Raw Heading&lt;/h1&gt;\n",
            "&lt;a href=\"/x\"&gt;Raw Link&lt;/a&gt;\n",
            "&lt;ul&gt;&lt;li&gt;Raw Item&lt;/li&gt;&lt;/ul&gt;",
            "</code></pre>",
            "<p>Inline <code>&lt;span&gt;</code> outside pre.</p>",
            "</main>"
        );
        let md = html_to_markdown(html, "https://example.com");
        assert!(
            md.contains("```\n<h1>Raw Heading</h1>\n<a href=\"/x\">Raw Link</a>\n<ul><li>Raw Item</li></ul>\n```"),
            "{md}"
        );
        assert!(!md.contains("# Raw Heading"), "{md}");
        assert!(!md.contains("[Raw Link]"), "{md}");
        assert!(md.contains("Inline `<span>` outside pre."), "{md}");
    }

    #[test]
    fn quoted_gt_diverse_href_forms_and_malformed_tags_handled_safely() {
        let html = concat!(
            r#"<p title="a > b" data-x='1 > 0'>Intro</p>"#,
            r#"<p><a data-href="/wrong" href='/single?a=1&amp;b=2'>Single</a></p>"#,
            r#"<p><a href=https://example.org/unquoted target=_blank>Unquoted</a></p>"#,
            r#"<p><a href="javascript:alert(1)">Blocked</a></p>"#,
            r#"<table><tr><th>Col A</th><th>Col B</th></tr></table>"#,
            r#"<nav>Unclosed nav<p>Must not leak"#
        );
        let md = html_to_markdown(html, "https://example.com/base/");
        assert!(md.contains("Intro"), "{md}");
        assert!(
            md.contains("[Single](https://example.com/single?a=1&b=2)"),
            "{md}"
        );
        assert!(
            md.contains("[Unquoted](https://example.org/unquoted)"),
            "{md}"
        );
        assert!(
            md.contains("Blocked") && !md.contains("javascript:"),
            "{md}"
        );
        assert!(md.contains("Col A | Col B |"), "{md}");
        assert!(!md.contains("Must not leak"), "{md}");
    }

    #[test]
    fn large_512kib_html_processes_in_linear_time() {
        let chunk =
            r#"<div title="x > y"><p>Item <a href="/p">link</a> &amp; <code>v</code></p></div>"#;
        let repeats = (512 * 1024) / chunk.len() + 10;
        let mut html = String::with_capacity(520 * 1024);
        html.push_str("<html><body><main>");
        for _ in 0..repeats {
            html.push_str(chunk);
        }
        html.push_str("</main></body></html>");
        let started = Instant::now();
        let md = html_to_markdown(&html, "https://example.com");
        let elapsed = started.elapsed();
        assert!(md.contains("[link](https://example.com/p) & `v`"));
        assert!(elapsed.as_secs() < 2, "took {elapsed:?} on 512 KiB HTML");
    }
}
