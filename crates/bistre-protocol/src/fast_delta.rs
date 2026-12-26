//! Zero-`serde_json::Value` fast path for pure visible text-delta SSE frames across all 4
//! provider wire dialects. Any frame containing usage, tool calls, reasoning/thinking, finish
//! reasons, grounding citations, errors, or media falls back cleanly (`None`) to full `Value`
//! decoding.

use std::borrow::Cow;

use serde::Deserialize;

use crate::ProviderDialect;

/// Parsed pure visible text-delta SSE frame.
#[derive(Debug, PartialEq, Eq)]
pub struct FastTextDelta<'a> {
    pub text: Cow<'a, str>,
    pub openai_seq: Option<u64>,
    pub gemini_event_id: Option<&'a str>,
}

/// Attempts to decode `payload` as a pure visible text-delta frame for `dialect` without building
/// a `serde_json::Value` tree. Returns `None` if the frame carries any metadata or non-text event
/// that requires full `Value` processing.
#[must_use]
pub fn try_parse_fast_text_delta(
    dialect: ProviderDialect,
    payload: &str,
) -> Option<FastTextDelta<'_>> {
    match dialect {
        ProviderDialect::OpenAi => parse_openai_text_delta(payload),
        ProviderDialect::Anthropic => parse_anthropic_text_delta(payload),
        ProviderDialect::GoogleGemini => parse_gemini_text_delta(payload),
        ProviderDialect::CustomOpenAi => parse_custom_openai_text_delta(payload),
        ProviderDialect::Unknown => None,
    }
}

fn has_any_marker(payload: &str, markers: &[&str]) -> bool {
    markers.iter().any(|m| payload.contains(m))
}

fn parse_openai_text_delta(payload: &str) -> Option<FastTextDelta<'_>> {
    #[derive(Deserialize)]
    struct Frame<'a> {
        #[serde(rename = "type")]
        kind: &'a str,
        #[serde(default)]
        sequence_number: Option<u64>,
        #[serde(borrow)]
        delta: Cow<'a, str>,
    }
    if !payload.contains("\"response.output_text.delta\"")
        || has_any_marker(
            payload,
            &[
                "\"usage\"",
                "\"error\"",
                "\"grounding\"",
                "\"citation\"",
                "\"response\"",
                "\"id\"",
                "\"incomplete\"",
            ],
        )
    {
        return None;
    }
    let Ok(frame) = serde_json::from_str::<Frame<'_>>(payload) else {
        return None;
    };
    (frame.kind == "response.output_text.delta").then_some(FastTextDelta {
        text: frame.delta,
        openai_seq: frame.sequence_number,
        gemini_event_id: None,
    })
}

fn parse_anthropic_text_delta(payload: &str) -> Option<FastTextDelta<'_>> {
    #[derive(Deserialize)]
    struct Inner<'a> {
        #[serde(rename = "type")]
        kind: &'a str,
        #[serde(borrow)]
        text: Cow<'a, str>,
    }
    #[derive(Deserialize)]
    struct Frame<'a> {
        #[serde(rename = "type")]
        kind: &'a str,
        #[serde(borrow)]
        delta: Inner<'a>,
    }
    if !payload.contains("\"text_delta\"")
        || has_any_marker(
            payload,
            &[
                "\"usage\"",
                "\"error\"",
                "\"citation\"",
                "\"web_search\"",
                "\"stop_reason\"",
            ],
        )
    {
        return None;
    }
    let Ok(frame) = serde_json::from_str::<Frame<'_>>(payload) else {
        return None;
    };
    (frame.kind == "content_block_delta" && frame.delta.kind == "text_delta").then_some(
        FastTextDelta {
            text: frame.delta.text,
            openai_seq: None,
            gemini_event_id: None,
        },
    )
}

fn parse_gemini_text_delta(payload: &str) -> Option<FastTextDelta<'_>> {
    if has_any_marker(
        payload,
        &[
            "\"error\"",
            "\"usage\"",
            "\"usageMetadata\"",
            "\"grounding\"",
            "\"citation\"",
            "\"functionCall\"",
            "\"thought\"",
            "\"thoughtSignature\"",
            "\"finishReason\"",
            "\"inlineData\"",
            "\"fileData\"",
            "\"interaction\"",
            "\"status\"",
        ],
    ) {
        return None;
    }
    if payload.contains("\"step.delta\"") {
        #[derive(Deserialize)]
        struct Delta<'a> {
            #[serde(rename = "type")]
            kind: &'a str,
            #[serde(borrow)]
            text: Cow<'a, str>,
        }
        #[derive(Deserialize)]
        struct Frame<'a> {
            event_type: &'a str,
            #[serde(default)]
            event_id: Option<&'a str>,
            #[serde(default)]
            id: Option<&'a str>,
            #[serde(borrow)]
            delta: Delta<'a>,
        }
        let Ok(frame) = serde_json::from_str::<Frame<'_>>(payload) else {
            return None;
        };
        if frame.event_type == "step.delta" && frame.delta.kind == "text" {
            let ev_id = frame.event_id.or(frame.id).filter(|s| !s.is_empty());
            return Some(FastTextDelta {
                text: frame.delta.text,
                openai_seq: None,
                gemini_event_id: ev_id,
            });
        }
        return None;
    }
    if payload.contains("\"candidates\"") {
        #[derive(Deserialize)]
        struct Part<'a> {
            #[serde(borrow)]
            text: Cow<'a, str>,
        }
        #[derive(Deserialize)]
        struct Content<'a> {
            #[serde(borrow)]
            parts: [Part<'a>; 1],
        }
        #[derive(Deserialize)]
        struct Candidate<'a> {
            #[serde(borrow)]
            content: Content<'a>,
        }
        #[derive(Deserialize)]
        struct Frame<'a> {
            #[serde(borrow)]
            candidates: [Candidate<'a>; 1],
        }
        let Ok(frame) = serde_json::from_str::<Frame<'_>>(payload) else {
            return None;
        };
        let [cand] = frame.candidates;
        let [part] = cand.content.parts;
        return Some(FastTextDelta {
            text: part.text,
            openai_seq: None,
            gemini_event_id: None,
        });
    }
    None
}

fn parse_custom_openai_text_delta(payload: &str) -> Option<FastTextDelta<'_>> {
    #[derive(Deserialize)]
    struct Delta<'a> {
        #[serde(borrow, default)]
        content: Option<Cow<'a, str>>,
    }
    #[derive(Deserialize)]
    struct Choice<'a> {
        #[serde(borrow)]
        delta: Delta<'a>,
        #[serde(default)]
        finish_reason: Option<&'a str>,
    }
    #[derive(Deserialize)]
    struct Frame<'a> {
        #[serde(borrow)]
        choices: [Choice<'a>; 1],
        #[serde(default)]
        usage: Option<serde::de::IgnoredAny>,
    }
    if !payload.contains("\"content\"")
        || has_any_marker(
            payload,
            &[
                "\"tool_calls\"",
                "\"function_call\"",
                "\"reasoning",
                "\"error\"",
                "\"audio\"",
                "\"image",
                "\"citation\"",
                "\"grounding\"",
                "\"usage\":{",
            ],
        )
    {
        return None;
    }
    let Ok(frame) = serde_json::from_str::<Frame<'_>>(payload) else {
        return None;
    };
    if frame.usage.is_some() {
        return None;
    }
    let [choice] = frame.choices;
    if choice.finish_reason.is_some() {
        return None;
    }
    let text = choice.delta.content?;
    Some(FastTextDelta {
        text,
        openai_seq: None,
        gemini_event_id: None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fast_text_delta_parses_all_four_dialects_and_bails_on_metadata() {
        let oa = r#"{"type":"response.output_text.delta","sequence_number":7,"delta":"hi"}"#;
        let parsed_oa = try_parse_fast_text_delta(ProviderDialect::OpenAi, oa);
        assert_eq!(
            parsed_oa,
            Some(FastTextDelta {
                text: Cow::Borrowed("hi"),
                openai_seq: Some(7),
                gemini_event_id: None,
            })
        );

        let ant =
            r#"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"ok"}}"#;
        assert_eq!(
            try_parse_fast_text_delta(ProviderDialect::Anthropic, ant).map(|d| d.text),
            Some(Cow::Borrowed("ok"))
        );

        let gem =
            r#"{"event_type":"step.delta","event_id":"ev_1","delta":{"type":"text","text":"gm"}}"#;
        assert_eq!(
            try_parse_fast_text_delta(ProviderDialect::GoogleGemini, gem),
            Some(FastTextDelta {
                text: Cow::Borrowed("gm"),
                openai_seq: None,
                gemini_event_id: Some("ev_1"),
            })
        );

        let gem_gen = r#"{"candidates":[{"content":{"parts":[{"text":"gc"}],"role":"model"}}]}"#;
        assert_eq!(
            try_parse_fast_text_delta(ProviderDialect::GoogleGemini, gem_gen).map(|d| d.text),
            Some(Cow::Borrowed("gc"))
        );

        let custom = r#"{"choices":[{"index":0,"delta":{"content":"cx"},"finish_reason":null}],"usage":null}"#;
        assert_eq!(
            try_parse_fast_text_delta(ProviderDialect::CustomOpenAi, custom).map(|d| d.text),
            Some(Cow::Borrowed("cx"))
        );

        let custom_done =
            r#"{"choices":[{"index":0,"delta":{"content":"cx"},"finish_reason":"stop"}]}"#;
        assert!(try_parse_fast_text_delta(ProviderDialect::CustomOpenAi, custom_done).is_none());
    }
}
