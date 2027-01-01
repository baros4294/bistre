//! Pure bounded response parsers for `web_search` JSON and `DuckDuckGo` HTML payloads.

use bistre_protocol::ThinDeserialize;
use std::fmt;

use serde::de::{DeserializeSeed, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde_json::value::RawValue;

use super::{SEARCH_MAX_BYTES, SearchHit};
use crate::web_tools::strip_html_tags;

const MAX_HIT_TITLE_BYTES: usize = 256;
const MAX_HIT_SNIPPET_BYTES: usize = 512;
const MAX_JSON_SCAN_ITEMS: usize = 256;
const MAX_HTML_RESULT_TAGS: usize = 512;

#[derive(ThinDeserialize)]
struct RawSearchHit<'a> {
    #[thin_serde(borrow, default)]
    title: Option<&'a RawValue>,
    #[thin_serde(borrow, default)]
    url: Option<&'a RawValue>,
    #[thin_serde(borrow, default)]
    link: Option<&'a RawValue>,
    #[thin_serde(borrow, default)]
    content: Option<&'a RawValue>,
    #[thin_serde(borrow, default)]
    snippet: Option<&'a RawValue>,
    #[thin_serde(borrow, default)]
    description: Option<&'a RawValue>,
}

/// Validates a search hit URL so only public/loopback `http` or `https` URLs without embedded
/// credentials or control characters are surfaced to the model.
pub(super) fn validate_hit_url(raw: &str) -> Option<String> {
    let clean = raw.trim();
    if clean.is_empty() || clean.chars().any(char::is_control) {
        return None;
    }
    let Ok(parsed) = bistre_protocol::url_parse::Url::parse(clean) else {
        return None;
    };
    if !matches!(parsed.scheme(), "http" | "https")
        || parsed.host_str().is_none()
        || !parsed.username().is_empty()
        || parsed.password().is_some()
    {
        return None;
    }
    Some(clean.to_owned())
}

/// Collapses control characters/whitespace and truncates at a UTF-8 character boundary.
pub(super) fn sanitize_hit_text(raw: &str, max_bytes: usize) -> String {
    let mut cleaned = String::with_capacity(raw.len().min(max_bytes));
    let mut prev_space = true;
    for ch in raw.chars() {
        let normalized = if ch.is_whitespace() {
            ' '
        } else if ch.is_control() {
            continue;
        } else {
            ch
        };
        if normalized == ' ' {
            if prev_space {
                continue;
            }
            prev_space = true;
        } else {
            prev_space = false;
        }
        if cleaned.len().saturating_add(normalized.len_utf8()) > max_bytes {
            break;
        }
        cleaned.push(normalized);
    }
    if cleaned.ends_with(' ') {
        cleaned.pop();
    }
    cleaned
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
    let raw_url = raw_json_str(item.url).or_else(|| raw_json_str(item.link))?;
    let url = validate_hit_url(&raw_url)?;
    let title = sanitize_hit_text(
        raw_json_str(item.title).as_deref().unwrap_or(""),
        MAX_HIT_TITLE_BYTES,
    );
    let snippet = sanitize_hit_text(
        raw_json_str(item.content)
            .or_else(|| raw_json_str(item.snippet))
            .or_else(|| raw_json_str(item.description))
            .as_deref()
            .unwrap_or(""),
        MAX_HIT_SNIPPET_BYTES,
    );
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
        let mut scanned = 0_usize;
        while hits.len() < self.limit && scanned < MAX_JSON_SCAN_ITEMS {
            let Some(raw) = seq.next_element::<&'de RawValue>()? else {
                return Ok(hits);
            };
            scanned = scanned.saturating_add(1);
            if let Some(hit) = decode_search_hit(raw) {
                hits.push(hit);
            }
        }
        while seq.next_element::<IgnoredAny>()?.is_some() {}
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
        let Some(arr_raw) = results_raw.or(items_raw) else {
            return Ok(Vec::new());
        };
        let mut de = serde_json::Deserializer::from_str(arr_raw.get());
        match (Self { limit: self.limit }).deserialize(&mut de) {
            Ok(hits) => Ok(hits),
            Err(_) => Ok(Vec::new()),
        }
    }
}

/// Parses up to `limit` validated search hits from a bounded JSON response body.
pub(super) fn parse_json_hits(raw: &str, limit: usize) -> Vec<SearchHit> {
    if limit == 0 || raw.len() > SEARCH_MAX_BYTES {
        return Vec::new();
    }
    let mut de = serde_json::Deserializer::from_str(raw);
    let Ok(hits) = (SearchHitsSeed { limit }).deserialize(&mut de) else {
        return Vec::new();
    };
    hits
}

/// Parses up to `limit` validated search hits from a bounded `DuckDuckGo` HTML page.
pub(super) fn parse_ddg_html_hits(html: &str, limit: usize) -> Vec<SearchHit> {
    if limit == 0 {
        return Vec::new();
    }
    let bounded = html
        .get(..html.floor_char_boundary(SEARCH_MAX_BYTES))
        .unwrap_or(html);
    let mut hits = Vec::new();
    let tags = find_result_a_tags(bounded);
    for (idx, &(tag_start, tag_end)) in tags.iter().enumerate() {
        let Some(open_tag) = bounded.get(tag_start..tag_end) else {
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
        let next_start = tags.get(idx + 1).map_or(bounded.len(), |&(s, _)| s);
        let after_tag = bounded.get(tag_end + 1..next_start).unwrap_or("");
        let (raw_title, rest) = after_tag
            .split_once("</a>")
            .or_else(|| after_tag.split_once("</A>"))
            .map_or((String::new(), ""), |(inner, tail)| {
                (strip_html_tags(inner), tail)
            });
        let title = sanitize_hit_text(&raw_title, MAX_HIT_TITLE_BYTES);
        if title.is_empty() {
            continue;
        }
        let snippet = sanitize_hit_text(&extract_ddg_snippet(rest), MAX_HIT_SNIPPET_BYTES);
        hits.push(SearchHit {
            title,
            url,
            snippet,
        });
        if hits.len() >= limit {
            break;
        }
    }
    hits
}

fn find_result_a_tags(html: &str) -> Vec<(usize, usize)> {
    let mut out = Vec::new();
    let mut offset = 0;
    while out.len() < MAX_HTML_RESULT_TAGS {
        let Some(rel) = html.get(offset..).and_then(|s| s.find("result__a")) else {
            break;
        };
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
    validate_hit_url(&candidate)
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
        let mut offset = 0;
        while let Some(rel) = fragment.get(offset..).and_then(|s| s.find(&needle)) {
            let start = offset + rel;
            let boundary_ok = start == 0
                || fragment
                    .as_bytes()
                    .get(start - 1)
                    .is_some_and(u8::is_ascii_whitespace);
            let after_idx = start + needle.len();
            if boundary_ok
                && let Some(after) = fragment.get(after_idx..)
                && let Some((val, _)) = after.split_once(quote)
            {
                let trimmed = val.trim();
                if !trimmed.is_empty() {
                    return Some(trimmed.to_owned());
                }
            }
            offset = after_idx;
        }
    }
    None
}
