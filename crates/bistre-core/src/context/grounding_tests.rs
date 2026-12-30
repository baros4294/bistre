//! Unit tests and JSON frame scanner harness for `context::grounding`.

use bistre_protocol::ThinDeserialize;
use std::borrow::Cow;
use std::fmt;

use bistre_protocol::finish::de_opt_str;
use serde::de::{DeserializeSeed, IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde::{Deserialize, Deserializer};

use super::*;

const MAX_SCAN_DEPTH: usize = 12;
const MAX_SCAN_NODES: usize = 4096;

struct GroundingScanSeed<'a> {
    collector: &'a mut GroundingCollector,
    depth: usize,
    budget: &'a mut usize,
}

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

#[derive(ThinDeserialize)]
struct ScanNestedCitation<'a> {
    #[thin_serde(borrow, default, deserialize_with = "de_opt_str")]
    url: Option<Cow<'a, str>>,
    #[thin_serde(borrow, default, deserialize_with = "de_opt_str")]
    title: Option<Cow<'a, str>>,
}

#[derive(ThinDeserialize)]
struct ScanGroundingWeb<'a> {
    #[thin_serde(borrow, default, deserialize_with = "de_opt_str")]
    uri: Option<Cow<'a, str>>,
    #[thin_serde(borrow, default, deserialize_with = "de_opt_str")]
    title: Option<Cow<'a, str>>,
}

#[derive(ThinDeserialize)]
struct ScanGroundingChunk<'a> {
    #[thin_serde(borrow, default)]
    web: Option<ScanGroundingWeb<'a>>,
}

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

fn absorb_json(collector: &mut GroundingCollector, payload: &str) {
    let mut budget = MAX_SCAN_NODES;
    let mut de = serde_json::Deserializer::from_str(payload);
    let seed = GroundingScanSeed {
        collector,
        depth: 0,
        budget: &mut budget,
    };
    let _ignored = seed.deserialize(&mut de);
}

fn parse_grounding_meta(provider_meta_json: Option<&str>) -> Vec<GroundingSource> {
    crate::engine::engine_grounding::parse_grounding_node_meta_with_hook(provider_meta_json, || {})
        .grounding
}

fn collect(frames: &[&str]) -> Vec<GroundingSource> {
    let mut c = GroundingCollector::default();
    for f in frames {
        absorb_json(&mut c, f);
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
        .map(|i| format!(r#"{{"type":"url_citation","url":"https://s{i}.example/","title":"t"}}"#))
        .collect::<Vec<_>>()
        .join(",");
    let got = collect(&[&format!("[{many}]")]);
    assert_eq!(got.len(), MAX_SOURCES_PER_TURN);
    let s = parse_grounding_source("https://x.example/", &"t".repeat(1000), None);
    assert_eq!(s.map(|s| s.title().chars().count()), Some(300));
}

#[test]
fn stored_sources_round_trip_and_other_versions_read_as_none() {
    let sources = collect(&[r#"{"type":"url_citation","url":"https://a.example/","title":"A"}"#]);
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
                if matches!(parsed.scheme(), "http" | "https") && parsed.host_str().is_some() =>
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
