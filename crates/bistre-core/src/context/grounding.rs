//! Web sources a reply used: parsed once at the protocol boundary into typed,
//! bounded values and stored with the reply. Wire shapes against the
//! official docs:
//! - Gemini `generateContent`: `candidates[].groundingMetadata.groundingChunks[].web.{uri,title}`;
//!   a streamed chunk carries only chunks not sent before, so they accumulate.
//! - Gemini Interactions and `OpenAI` Responses: `url_citation` annotations `{url, title}` on output
//!   text (`OpenAI`: `message.content[].annotations[]`, read from the completed items).
//! - Anthropic: `web_search_tool_result` blocks list `web_search_result {url, title}`; text
//!   blocks cite `web_search_result_location {url, title, cited_text}`. The streamed
//!   `citations_delta` form is read the same way [UNVERIFIED against a live stream].
//!
//! Sources are UI data: replay never sends them back to a model (`wire_history` reads only the
//! fields it needs from the node metadata).

use bistre_protocol::ThinDeserialize;
use serde::Serialize;

pub(crate) use bistre_protocol::GroundingSource;

/// At most this many sources are kept per reply.
pub(crate) const MAX_SOURCES_PER_TURN: usize = 64;
/// Format version of the stored `{"grounding": {"v": .., "sources": [..]}}` metadata.
pub(crate) const GROUNDING_META_VERSION: u64 = 1;
const MAX_TITLE_CHARS: usize = 300;
const MAX_CITED_CHARS: usize = 500;
const MAX_URL_BYTES: usize = 2048;

#[inline]
fn trim_fast(s: &str) -> &str {
    let bytes = s.as_bytes();
    match (bytes.first(), bytes.last()) {
        (Some(&first), Some(&last))
            if first > b' ' && first < 0x80 && last > b' ' && last < 0x80 =>
        {
            s
        }
        _ => s.trim(),
    }
}

/// Parses one source; `None` for anything but a well-formed `http(s)` URL.
pub(crate) fn parse_grounding_source(
    url: &str,
    title: &str,
    cited_text: Option<&str>,
) -> Option<GroundingSource> {
    let url = trim_fast(url);
    if url.is_empty() || url.len() > MAX_URL_BYTES {
        return None;
    }
    let normalized_url = if is_canonical_simple_http_url(url) {
        url.to_owned()
    } else {
        let Ok(parsed) = bistre_protocol::url_parse::Url::parse(url) else {
            return None;
        };
        if !matches!(parsed.scheme(), "http" | "https") || parsed.host_str().is_none() {
            return None;
        }
        parsed.into()
    };
    let title = bounded(title, MAX_TITLE_CHARS);
    let cited_text = cited_text
        .map(|t| bounded(t, MAX_CITED_CHARS))
        .filter(|t| !t.is_empty());
    Some(GroundingSource {
        url: normalized_url,
        title,
        cited_text,
    })
}

/// Fast-path check for already-canonical lowercase ASCII `http(s)://domain/path` URLs
/// that `Url::parse` would serialize identically without extra intermediate allocations.
fn is_canonical_simple_http_url(url: &str) -> bool {
    let Some(rest) = url
        .strip_prefix("https://")
        .or_else(|| url.strip_prefix("http://"))
    else {
        return false;
    };
    let Some((host, after_slash)) = rest.split_once('/') else {
        return false;
    };
    is_canonical_simple_host(host) && is_canonical_simple_tail(after_slash)
}

fn is_canonical_simple_host(host: &str) -> bool {
    if host.is_empty() {
        return false;
    }
    let mut has_non_hex_label_char = false;
    for label in host.split('.') {
        if label.is_empty()
            || label.starts_with('-')
            || label.ends_with('-')
            || label.starts_with("xn--")
        {
            return false;
        }
        for &b in label.as_bytes() {
            if matches!(b, b'g'..=b'w' | b'y'..=b'z' | b'-') {
                has_non_hex_label_char = true;
            } else if !matches!(b, b'a'..=b'f' | b'x' | b'0'..=b'9') {
                return false;
            }
        }
    }
    has_non_hex_label_char
}

fn is_canonical_simple_tail(after_slash: &str) -> bool {
    let mut prev = b'/';
    for &b in after_slash.as_bytes() {
        if !(0x21..0x7F).contains(&b)
            || matches!(b, b'\\' | b'"' | b'<' | b'>' | b'`' | b'{' | b'}' | b'%')
            || (prev == b'/' && b == b'.')
        {
            return false;
        }
        prev = b;
    }
    true
}

fn bounded(text: &str, max_chars: usize) -> String {
    let trimmed = trim_fast(text);
    if trimmed.len() <= max_chars && trimmed.bytes().all(|b| (0x20..0x7F).contains(&b)) {
        return trimmed.to_owned();
    }
    trimmed
        .chars()
        .filter(|c| !c.is_control() || *c == ' ')
        .take(max_chars)
        .collect::<String>()
        .trim()
        .to_owned()
}

/// Collects sources from streamed frames of any dialect: deduplicated by URL (a later entry
/// may add the cited text), capped at [`MAX_SOURCES_PER_TURN`].
#[derive(Debug, Default)]
pub(crate) struct GroundingCollector {
    sources: Vec<GroundingSource>,
}

impl GroundingCollector {
    pub(crate) fn into_sources(self) -> Vec<GroundingSource> {
        self.sources
    }

    pub(crate) fn push(&mut self, url: &str, title: &str, cited: Option<&str>) {
        if let Some(source) = parse_grounding_source(url, title, cited) {
            merge_sources(&mut self.sources, vec![source]);
        }
    }
}

/// Extracts structured web sources from built-in `web_fetch` and `web_search` tool executions.
pub(crate) fn extract_sources_from_tool_call(
    tool_name: &str,
    args_json: &str,
    output_text: &str,
) -> Vec<GroundingSource> {
    let mut out = Vec::new();
    match tool_name {
        "web_fetch" => {
            #[derive(ThinDeserialize)]
            struct UrlArg {
                #[thin_serde(default)]
                url: String,
            }
            let url = serde_json::from_str::<UrlArg>(args_json).map_or_default(|a| a.url);
            let mut title = String::new();
            let mut snippet = None;
            for line in output_text.lines().map(str::trim).filter(|l| !l.is_empty()) {
                if let Some(rest) = line
                    .strip_prefix("Title:")
                    .or_else(|| title.is_empty().then(|| line.strip_prefix("# ")).flatten())
                {
                    rest.trim().clone_into(&mut title);
                    continue;
                }
                if snippet.is_none() && line.len() >= 12 {
                    snippet = Some(line.chars().take(240).collect::<String>());
                    if !title.is_empty() {
                        break;
                    }
                }
            }
            out.extend(parse_grounding_source(&url, &title, snippet.as_deref()));
        }
        "web_search" => {
            for line in output_text.lines().map(str::trim) {
                // Format produced by `tool_web_search_with_endpoint`: `1. Title: https://...`
                if let Some(http_idx) = line.find("https://").or_else(|| line.find("http://"))
                    && let Some((before, from_http)) = line.split_at_checked(http_idx)
                {
                    let url_part = from_http
                        .split_whitespace()
                        .next()
                        .unwrap_or("")
                        .trim_end_matches([')', ']', ',', '.']);
                    let title_raw = before.trim().trim_end_matches([':', '-', '(', '[']).trim();
                    let title = title_raw
                        .split_once(". ")
                        .filter(|(num, _)| num.chars().all(|c| c.is_ascii_digit()))
                        .map_or(title_raw, |(_, rest)| rest)
                        .trim_matches('*')
                        .trim_matches(['[', ']']);
                    out.extend(parse_grounding_source(url_part, title, None));
                }
            }
        }
        _ => {}
    }
    out
}

/// Extracts markdown `[label](https://...)` links from a reply using the linear-time
/// `CommonMark` link scanner (zero regexes, fenced/inline code aware).
pub fn extract_markdown_link_sources(reply_text: &str) -> Vec<GroundingSource> {
    let mut out = Vec::new();
    crate::context::markdown_links::for_each_markdown_link(reply_text, |label, url| {
        if out.len() < MAX_SOURCES_PER_TURN
            && let Some(src) = parse_grounding_source(url, label, None)
        {
            if out.is_empty() {
                out.reserve(if reply_text.len() >= 512 { 32 } else { 16 });
            }
            out.push(src);
        }
    });
    out
}

/// Deduplicates and merges `extra` sources into `base`, preserving richer `title`/`cited_text`.
pub(crate) fn merge_sources(base: &mut Vec<GroundingSource>, extra: Vec<GroundingSource>) {
    for src in extra {
        if let Some(existing) = base.iter_mut().find(|s| s.url == src.url) {
            if existing.title.is_empty() && !src.title.is_empty() {
                existing.title = src.title;
            }
            if existing.cited_text.is_none() && src.cited_text.is_some() {
                existing.cited_text = src.cited_text;
            }
            continue;
        }
        if base.len() >= MAX_SOURCES_PER_TURN {
            break;
        }
        base.push(src);
    }
}

/// Binds each source lacking `cited_text` to the best matching non-blank line in `reply_text`
/// (`Line N: <excerpt>`) by URL, host, or title-word match so Studio Sources shows context.
pub(crate) fn bind_sources_to_reply_lines(sources: &mut [GroundingSource], reply_text: &str) {
    let lines: Vec<(usize, &str)> = (1..)
        .zip(reply_text.lines().map(str::trim).filter(|l| !l.is_empty()))
        .collect();
    if lines.is_empty() {
        return;
    }
    for src in sources.iter_mut() {
        if src.cited_text.is_some() {
            continue;
        }
        let host = bistre_protocol::url_parse::Url::parse(&src.url).map_or_else(
            |_| String::new(),
            |u| u.host_str().map_or_default(str::to_ascii_lowercase),
        );
        let title_words: Vec<String> = src
            .title
            .split(|c: char| !c.is_alphanumeric())
            .filter(|w| w.len() >= 4)
            .map(str::to_ascii_lowercase)
            .take(4)
            .collect();
        let matched = lines
            .iter()
            .find(|(_, l)| l.contains(&src.url))
            .or_else(|| {
                (!host.is_empty()).then(|| {
                    lines
                        .iter()
                        .find(|(_, l)| l.to_ascii_lowercase().contains(&host))
                })?
            })
            .or_else(|| {
                (!title_words.is_empty()).then(|| {
                    lines.iter().find(|(_, l)| {
                        let lower = l.to_ascii_lowercase();
                        title_words.iter().any(|w| lower.contains(w))
                    })
                })?
            });
        if let Some((line_no, text)) = matched {
            let excerpt: String = text.chars().take(180).collect();
            src.cited_text = Some(bounded(
                &format!("Line {line_no}: {excerpt}"),
                MAX_CITED_CHARS,
            ));
        }
    }
}

/// Typed borrowed form of stored grounding metadata: `{"v": 1, "sources": [...]}`.
#[derive(Debug, Clone, Copy, Serialize)]
pub(crate) struct GroundingMeta<'a> {
    v: u64,
    sources: &'a [GroundingSource],
}

/// The stored form: `{"v": 1, "sources": [...]}`.
#[must_use]
pub(crate) fn grounding_meta(sources: &[GroundingSource]) -> GroundingMeta<'_> {
    GroundingMeta {
        v: GROUNDING_META_VERSION,
        sources,
    }
}

#[cfg(test)]
#[path = "grounding_tests.rs"]
mod tests;
