//! Pure HTML-to-Markdown conversion for `web_fetch`.

use super::MAX_WEB_FETCH_TEXT_BYTES;
use super::html_scan::{
    HtmlScanner, HtmlTag, HtmlToken, RAW_TAGS, decode_html_entities, extract_attr,
    find_focus_region, is_any_tag, push_collapsed_ws, push_decoded_entities,
};

/// Maximum raw HTML bytes scanned by boilerplate cleanup.
const MAX_HTML_PROCESS_BYTES: usize = 512 * 1024;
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

fn heading_level(tag: &str) -> Option<usize> {
    match tag.as_bytes() {
        [b'h' | b'H', d @ b'1'..=b'6'] => Some(usize::from(d - b'0')),
        _ => None,
    }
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
struct MarkdownEmitter<'a> {
    base_url: Option<bistre_protocol::url_parse::Url>,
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
        let base_url = match bistre_protocol::url_parse::Url::parse(base_url) {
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
            self.step_skip_tag(skip, t);
            return;
        }
        if self.pre_depth > 0 {
            self.step_pre_tag(t);
            return;
        }
        if !t.is_close && !t.self_closing && is_any_tag(t.name, SKIP_TAGS) {
            (self.skip_tag, self.skip_depth) = (Some(t.name), 1);
            return;
        }
        self.on_content_tag(t);
    }

    fn step_skip_tag(&mut self, skip: &str, t: &HtmlTag<'_>) {
        if !t.name.eq_ignore_ascii_case(skip) {
            return;
        }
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

    fn step_pre_tag(&mut self, t: &HtmlTag<'_>) {
        if t.name.eq_ignore_ascii_case("pre") {
            if !t.is_close && !t.self_closing {
                self.pre_depth += 1;
            } else if t.is_close {
                self.pre_depth = self.pre_depth.saturating_sub(1);
                if self.pre_depth == 0 {
                    self.flush_pre();
                }
            }
            return;
        }
        if !t.is_close && t.name.eq_ignore_ascii_case("br") {
            self.pre_buf.push('\n');
        }
    }

    fn on_content_tag(&mut self, t: &HtmlTag<'_>) {
        if t.name.eq_ignore_ascii_case("pre") && !t.is_close && !t.self_closing {
            self.flush_link();
            self.flush_heading();
            (self.pre_depth, self.pre_buf) = (1, String::new());
            return;
        }
        if let Some(lvl) = heading_level(t.name) {
            self.on_heading_tag(lvl, t);
            return;
        }
        if t.name.eq_ignore_ascii_case("a") {
            self.flush_link();
            if !t.is_close && !t.self_closing {
                let resolved = extract_attr(t.attrs, "href").and_then(|h| self.resolve_href(h));
                self.link = Some((resolved, String::new()));
            }
            return;
        }
        if t.name.eq_ignore_ascii_case("code") {
            let toggle = (!t.is_close && !t.self_closing && !self.in_inline_code)
                || (t.is_close && self.in_inline_code);
            if toggle {
                self.in_inline_code = !self.in_inline_code;
                self.active_buf().push('`');
            }
            return;
        }
        if !t.is_close && t.name.eq_ignore_ascii_case("li") {
            if self.link.is_none() && self.heading.is_none() {
                self.out.push_str("\n- ");
            }
            return;
        }
        if t.is_close && is_any_tag(t.name, &["td", "th"]) {
            self.active_buf().push_str(" | ");
            return;
        }
        if (!t.is_close && t.name.eq_ignore_ascii_case("br"))
            || (t.is_close && is_any_tag(t.name, BLOCK_CLOSE_TAGS))
        {
            self.push_break();
        }
    }

    fn on_heading_tag(&mut self, lvl: usize, t: &HtmlTag<'_>) {
        if self.link.is_some() {
            return;
        }
        if !t.is_close && !t.self_closing {
            self.flush_heading();
            self.heading = Some((lvl, String::new()));
        } else if t.is_close {
            self.flush_link();
            self.flush_heading();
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
            None => bistre_protocol::url_parse::Url::parse(href),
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
            continue;
        }
        if trimmed.is_empty() {
            blanks += 1;
            if blanks <= 1 && !out.is_empty() {
                out.push('\n');
            }
            continue;
        }
        blanks = 0;
        if !out.is_empty() {
            out.push('\n');
        }
        push_collapsed_ws(&mut out, trimmed);
    }
    out.truncate(out.trim_end().len());
    out
}
