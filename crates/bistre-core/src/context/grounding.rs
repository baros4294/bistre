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

#[cfg(test)]
use std::borrow::Cow;
#[cfg(test)]
use std::fmt;

#[cfg(test)]
use bistre_protocol::finish::de_opt_str;
use serde::Serialize;
#[cfg(test)]
use serde::de::{DeserializeSeed, IgnoredAny, MapAccess, SeqAccess, Visitor};
#[cfg(test)]
use serde::{Deserialize, Deserializer};

pub(crate) use bistre_protocol::GroundingSource;

/// At most this many sources are kept per reply.
pub(crate) const MAX_SOURCES_PER_TURN: usize = 64;
/// Format version of the stored `{"grounding": {"v": .., "sources": [..]}}` metadata.
pub(crate) const GROUNDING_META_VERSION: u64 = 1;
const MAX_TITLE_CHARS: usize = 300;
const MAX_CITED_CHARS: usize = 500;
const MAX_URL_BYTES: usize = 2048;
/// Bounds on the scan of one frame (depth and visited values).
#[cfg(test)]
const MAX_SCAN_DEPTH: usize = 12;
#[cfg(test)]
const MAX_SCAN_NODES: usize = 4096;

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
        let Ok(parsed) = crate::url_parse::Url::parse(url) else {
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
    #[cfg(test)]
    pub(crate) fn absorb_json(&mut self, payload: &str) {
        let mut budget = MAX_SCAN_NODES;
        let mut de = serde_json::Deserializer::from_str(payload);
        let seed = GroundingScanSeed {
            collector: self,
            depth: 0,
            budget: &mut budget,
        };
        let _ignored = seed.deserialize(&mut de);
    }

    pub(crate) fn into_sources(self) -> Vec<GroundingSource> {
        self.sources
    }

    pub(crate) fn push(&mut self, url: &str, title: &str, cited: Option<&str>) {
        if let Some(source) = parse_grounding_source(url, title, cited) {
            merge_sources(&mut self.sources, vec![source]);
        }
    }
}

#[cfg(test)]
struct GroundingScanSeed<'a> {
    collector: &'a mut GroundingCollector,
    depth: usize,
    budget: &'a mut usize,
}

#[cfg(test)]
impl<'de> DeserializeSeed<'de> for GroundingScanSeed<'_> {
    type Value = ();

    fn deserialize<D>(self, deserializer: D) -> Result<(), D::Error>
    where
        D: Deserializer<'de>,
    {
        if self.depth > MAX_SCAN_DEPTH || *self.budget == 0 {
            IgnoredAny::deserialize(deserializer)?;
            return Ok(());
        }
        *self.budget -= 1;
        deserializer.deserialize_any(self)
    }
}

#[cfg(test)]
#[derive(Deserialize)]
struct ScanNestedCitation<'a> {
    #[serde(borrow, default, deserialize_with = "de_opt_str")]
    url: Option<Cow<'a, str>>,
    #[serde(borrow, default, deserialize_with = "de_opt_str")]
    title: Option<Cow<'a, str>>,
}

#[cfg(test)]
#[derive(Deserialize)]
struct ScanGroundingWeb<'a> {
    #[serde(borrow, default, deserialize_with = "de_opt_str")]
    uri: Option<Cow<'a, str>>,
    #[serde(borrow, default, deserialize_with = "de_opt_str")]
    title: Option<Cow<'a, str>>,
}

#[cfg(test)]
#[derive(Deserialize)]
struct ScanGroundingChunk<'a> {
    #[serde(borrow, default)]
    web: Option<ScanGroundingWeb<'a>>,
}

#[cfg(test)]
impl<'de> Visitor<'de> for GroundingScanSeed<'_> {
    type Value = ();

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("any JSON value")
    }

    fn visit_bool<E>(self, _v: bool) -> Result<(), E> {
        Ok(())
    }

    fn visit_i64<E>(self, _v: i64) -> Result<(), E> {
        Ok(())
    }

    fn visit_u64<E>(self, _v: u64) -> Result<(), E> {
        Ok(())
    }

    fn visit_f64<E>(self, _v: f64) -> Result<(), E> {
        Ok(())
    }

    fn visit_str<E>(self, _v: &str) -> Result<(), E> {
        Ok(())
    }

    fn visit_unit<E>(self) -> Result<(), E> {
        Ok(())
    }

    fn visit_none<E>(self) -> Result<(), E> {
        Ok(())
    }

    fn visit_seq<A>(self, mut seq: A) -> Result<(), A::Error>
    where
        A: SeqAccess<'de>,
    {
        while seq
            .next_element_seed(GroundingScanSeed {
                collector: self.collector,
                depth: self.depth + 1,
                budget: self.budget,
            })?
            .is_some()
        {}
        Ok(())
    }

    fn visit_map<A>(self, mut map: A) -> Result<(), A::Error>
    where
        A: MapAccess<'de>,
    {
        let mut kind: Option<Cow<'de, str>> = None;
        let mut url: Option<Cow<'de, str>> = None;
        let mut title: Option<Cow<'de, str>> = None;
        let mut cited_text: Option<Cow<'de, str>> = None;
        let mut nested: Option<ScanNestedCitation<'de>> = None;
        while let Some(key) = map.next_key::<Cow<'de, str>>()? {
            match key.as_ref() {
                "type" => kind = map.next_value::<Option<Cow<'de, str>>>()?,
                "url" => url = map.next_value::<Option<Cow<'de, str>>>()?,
                "title" => title = map.next_value::<Option<Cow<'de, str>>>()?,
                "cited_text" => cited_text = map.next_value::<Option<Cow<'de, str>>>()?,
                "url_citation" => nested = map.next_value::<Option<ScanNestedCitation<'de>>>()?,
                "groundingChunks" => {
                    if let Some(chunks) =
                        map.next_value::<Option<Vec<ScanGroundingChunk<'de>>>>()?
                    {
                        for chunk in chunks {
                            if let Some(web) = chunk.web {
                                self.collector.push(
                                    web.uri.as_deref().unwrap_or(""),
                                    web.title.as_deref().unwrap_or(""),
                                    None,
                                );
                            }
                        }
                    }
                }
                _ => {
                    map.next_value_seed(GroundingScanSeed {
                        collector: self.collector,
                        depth: self.depth + 1,
                        budget: self.budget,
                    })?;
                }
            }
        }
        if matches!(
            kind.as_deref(),
            Some("url_citation" | "web_search_result" | "web_search_result_location")
        ) {
            let final_url = nested
                .as_ref()
                .and_then(|n| n.url.as_deref())
                .or(url.as_deref())
                .unwrap_or("");
            let final_title = nested
                .as_ref()
                .and_then(|n| n.title.as_deref())
                .or(title.as_deref())
                .unwrap_or("");
            self.collector
                .push(final_url, final_title, cited_text.as_deref());
        }
        Ok(())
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
            #[derive(serde::Deserialize)]
            struct UrlArg {
                #[serde(default)]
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
        let host = crate::url_parse::Url::parse(&src.url).map_or_else(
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

/// Reads the sources stored with a node; another format version reads as none.
#[cfg(test)]
pub(crate) fn parse_grounding_meta(provider_meta_json: Option<&str>) -> Vec<GroundingSource> {
    crate::engine::engine_grounding::parse_grounding_node_meta_with_hook(provider_meta_json, || {})
        .grounding
}

#[cfg(test)]
mod tests {
    use super::*;

    fn collect(frames: &[&str]) -> Vec<GroundingSource> {
        let mut c = GroundingCollector::default();
        for f in frames {
            c.absorb_json(f);
        }
        c.into_sources()
    }

    #[test]
    fn gemini_grounding_chunks_accumulate_across_stream_frames() {
        let got = collect(&[
            r#"{"candidates":[{"groundingMetadata":{"groundingChunks":[{"web":{"uri":"https://a.example/x","title":"A"}}]}}]}"#,
            r#"{"candidates":[{"groundingMetadata":{"groundingChunks":[{"web":{"uri":"https://b.example/","title":"B"}}]}}]}"#,
        ]);
        let urls: Vec<&str> = got.iter().map(GroundingSource::url).collect();
        assert_eq!(urls, ["https://a.example/x", "https://b.example/"]);
    }

    #[test]
    fn openai_url_citations_in_a_completed_message() {
        let got = collect(&[
            r#"{"type":"response.output_item.done","item":{"type":"message","content":[{"type":"output_text","text":"t","annotations":[{"type":"url_citation","start_index":0,"end_index":1,"url":"https://news.example/a","title":"News"}]}]}}"#,
            r#"{"type":"response.completed","response":{"output":[{"type":"message","content":[{"type":"output_text","annotations":[{"type":"url_citation","url":"https://news.example/a","title":"News"}]}]}]}}"#,
        ]);
        assert_eq!(got.len(), 1, "response.completed repeat is deduplicated");
        assert_eq!(got.first().map(GroundingSource::title), Some("News"));
    }

    #[test]
    fn anthropic_results_and_citations_merge_by_url() {
        let got = collect(&[
            r#"{"type":"content_block_start","index":1,"content_block":{"type":"web_search_tool_result","tool_use_id":"srvtoolu_1","content":[{"type":"web_search_result","url":"https://en.wikipedia.org/wiki/Claude_Shannon","title":"Claude Shannon - Wikipedia","encrypted_content":"x","page_age":"April 30, 2025"}]}}"#,
            r#"{"type":"content_block_delta","index":2,"delta":{"type":"citations_delta","citation":{"type":"web_search_result_location","url":"https://en.wikipedia.org/wiki/Claude_Shannon","title":"Claude Shannon - Wikipedia","encrypted_index":"y","cited_text":"Claude Elwood Shannon (April 30, 1916 \u2013 February 24, 2001)"}}}"#,
        ]);
        assert_eq!(got.len(), 1);
        assert_eq!(
            got.first().and_then(GroundingSource::cited_text),
            Some("Claude Elwood Shannon (April 30, 1916 \u{2013} February 24, 2001)")
        );
    }

    #[test]
    fn only_web_urls_are_kept_and_the_list_is_capped() {
        assert!(parse_grounding_source("javascript:alert(1)", "x", None).is_none());
        assert!(parse_grounding_source("file:///C:/secret.txt", "x", None).is_none());
        assert!(parse_grounding_source("https://", "x", None).is_none());
        let many: String = (0..100)
            .map(|i| {
                format!(r#"{{"type":"url_citation","url":"https://s{i}.example/","title":"t"}}"#)
            })
            .collect::<Vec<_>>()
            .join(",");
        let got = collect(&[&format!("[{many}]")]);
        assert_eq!(got.len(), MAX_SOURCES_PER_TURN);
        let s = parse_grounding_source("https://x.example/", &"t".repeat(1000), None);
        assert_eq!(s.map(|s| s.title().chars().count()), Some(300));
    }

    #[test]
    fn stored_sources_round_trip_and_other_versions_read_as_none() {
        let sources =
            collect(&[r#"{"type":"url_citation","url":"https://a.example/","title":"A"}"#]);
        let meta = serde_json::json!({ "grounding": grounding_meta(&sources) }).to_string();
        assert_eq!(parse_grounding_meta(Some(&meta)), sources);
        let v2 = r#"{"grounding":{"v":2,"sources":[{"url":"https://a.example/","title":"A"}]}}"#;
        assert_eq!(parse_grounding_meta(Some(v2)), Vec::new());
    }

    #[test]
    fn canonical_fast_path_rejects_edge_cases_and_matches_url_parse() {
        let edge_cases = [
            "https://example.com/a/../b",
            "https://example.com/./a",
            "https://example.com/.",
            "https://example.com/a\\b",
            "https://example.com/\"quote\"",
            "https://example.com/<tag>",
            "https://example.com/`tick`",
            "https://example.com/{brace}",
            "https://example.com/a%20b",
            "https://example.com/caf\u{00e9}",
            "https://---/a",
            "https://-a.example/a",
            "https://a-.example/a",
            "https://a..b/a",
            "https://.a/a",
            "https://a./a",
            "https://xn--bcher-kva.example/a",
            "https://0x7f000001/a",
            "https://127.0.0.1/a",
        ];
        for raw in edge_cases {
            assert!(
                !is_canonical_simple_http_url(raw),
                "fast path should reject edge case: {raw}"
            );
            let actual = parse_grounding_source(raw, "t", None).map(|s| s.url().to_owned());
            let expected = match crate::url_parse::Url::parse(raw) {
                Ok(parsed)
                    if matches!(parsed.scheme(), "http" | "https")
                        && parsed.host_str().is_some() =>
                {
                    Some(String::from(parsed))
                }
                _ => None,
            };
            assert_eq!(actual, expected, "mismatch vs Url::parse for {raw}");
        }
        assert!(is_canonical_simple_http_url(
            "https://docs.example.org/guide/v1?lang=en#intro"
        ));
    }
}
