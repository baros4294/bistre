//! Zero-`serde_json::Value` fast path for pure visible text-delta and thinking-delta SSE frames
//! across all 4 provider wire dialects. Any frame containing usage, tool calls, signatures, finish
//! reasons, grounding citations, errors, or media falls back cleanly (`None`) to full `Value`
//! decoding.

use std::borrow::Cow;

use serde::Deserialize;

use crate::ProviderDialect;

/// Whether a fast-path delta carries visible assistant text or thinking/reasoning text.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FastDeltaKind {
    Text,
    Thinking,
}

/// Parsed pure visible text-delta or thinking-delta SSE frame.
#[derive(Debug, PartialEq, Eq)]
pub struct FastTextDelta<'a> {
    pub kind: FastDeltaKind,
    pub text: Cow<'a, str>,
    pub openai_seq: Option<u64>,
    pub gemini_event_id: Option<&'a str>,
    pub anthropic_block_index: Option<usize>,
}

/// Attempts to decode `payload` as a pure visible text-delta or thinking-delta frame for `dialect`
/// without building a `serde_json::Value` tree. Returns `None` if the frame carries any metadata
/// or non-delta event that requires full `Value` processing.
#[must_use]
pub fn try_parse_fast_text_delta(
    dialect: ProviderDialect,
    payload: &str,
) -> Option<FastTextDelta<'_>> {
    match dialect {
        ProviderDialect::OpenAi => parse_openai_delta(payload),
        ProviderDialect::Anthropic => parse_anthropic_delta(payload),
        ProviderDialect::GoogleGemini => parse_gemini_delta(payload),
        ProviderDialect::CustomOpenAi => parse_custom_openai_delta(payload),
        ProviderDialect::Unknown => None,
    }
}

fn has_any_marker(payload: &str, markers: &[&str]) -> bool {
    markers.iter().any(|m| payload.contains(m))
}

fn parse_openai_delta(payload: &str) -> Option<FastTextDelta<'_>> {
    #[derive(Deserialize)]
    struct Frame<'a> {
        #[serde(rename = "type")]
        kind: &'a str,
        #[serde(default)]
        sequence_number: Option<u64>,
        #[serde(borrow)]
        delta: Cow<'a, str>,
    }
    if !(payload.contains("\"response.output_text.delta\"")
        || payload.contains("\"response.reasoning_summary_text.delta\"")
        || payload.contains("\"response.reasoning_text.delta\""))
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
    let kind = match frame.kind {
        "response.output_text.delta" => FastDeltaKind::Text,
        "response.reasoning_summary_text.delta" | "response.reasoning_text.delta" => {
            FastDeltaKind::Thinking
        }
        _ => return None,
    };
    Some(FastTextDelta {
        kind,
        text: frame.delta,
        openai_seq: frame.sequence_number,
        gemini_event_id: None,
        anthropic_block_index: None,
    })
}

fn parse_anthropic_delta(payload: &str) -> Option<FastTextDelta<'_>> {
    #[derive(Deserialize)]
    struct Inner<'a> {
        #[serde(rename = "type")]
        kind: &'a str,
        #[serde(borrow, default)]
        text: Option<Cow<'a, str>>,
        #[serde(borrow, default)]
        thinking: Option<Cow<'a, str>>,
    }
    #[derive(Deserialize)]
    struct Frame<'a> {
        #[serde(rename = "type")]
        kind: &'a str,
        #[serde(default)]
        index: Option<usize>,
        #[serde(borrow)]
        delta: Inner<'a>,
    }
    if !(payload.contains("\"text_delta\"") || payload.contains("\"thinking_delta\""))
        || has_any_marker(
            payload,
            &[
                "\"usage\"",
                "\"error\"",
                "\"citation\"",
                "\"web_search\"",
                "\"stop_reason\"",
                "\"signature\"",
            ],
        )
    {
        return None;
    }
    let Ok(frame) = serde_json::from_str::<Frame<'_>>(payload) else {
        return None;
    };
    if frame.kind != "content_block_delta" {
        return None;
    }
    match frame.delta.kind {
        "text_delta" => Some(FastTextDelta {
            kind: FastDeltaKind::Text,
            text: frame.delta.text?,
            openai_seq: None,
            gemini_event_id: None,
            anthropic_block_index: None,
        }),
        "thinking_delta" => Some(FastTextDelta {
            kind: FastDeltaKind::Thinking,
            text: frame.delta.thinking?,
            openai_seq: None,
            gemini_event_id: None,
            anthropic_block_index: Some(frame.index.unwrap_or(0)),
        }),
        _ => None,
    }
}

fn parse_gemini_interaction_delta(payload: &str) -> Option<FastTextDelta<'_>> {
    #[derive(Deserialize)]
    struct Content<'a> {
        #[serde(borrow, default)]
        text: Option<Cow<'a, str>>,
    }
    #[derive(Deserialize)]
    struct Delta<'a> {
        #[serde(rename = "type")]
        kind: &'a str,
        #[serde(borrow, default)]
        text: Option<Cow<'a, str>>,
        #[serde(borrow, default)]
        thought: Option<Cow<'a, str>>,
        #[serde(borrow, default)]
        content: Option<Content<'a>>,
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
    if !matches!(frame.event_type, "step.delta" | "content.delta") {
        return None;
    }
    let ev_id = frame.event_id.or(frame.id).filter(|s| !s.is_empty());
    match frame.delta.kind {
        "text" => Some(FastTextDelta {
            kind: FastDeltaKind::Text,
            text: frame.delta.text?,
            openai_seq: None,
            gemini_event_id: ev_id,
            anthropic_block_index: None,
        }),
        "thought_summary" | "thought" => {
            let text = frame
                .delta
                .content
                .and_then(|c| c.text)
                .or(frame.delta.text)
                .or(frame.delta.thought)?;
            Some(FastTextDelta {
                kind: FastDeltaKind::Thinking,
                text,
                openai_seq: None,
                gemini_event_id: ev_id,
                anthropic_block_index: None,
            })
        }
        _ => None,
    }
}

fn parse_gemini_delta(payload: &str) -> Option<FastTextDelta<'_>> {
    if has_any_marker(
        payload,
        &[
            "\"error\"",
            "\"usage\"",
            "\"usageMetadata\"",
            "\"grounding\"",
            "\"citation\"",
            "\"functionCall\"",
            "\"thoughtSignature\"",
            "\"signature\"",
            "\"finishReason\"",
            "\"inlineData\"",
            "\"fileData\"",
            "\"interaction\"",
            "\"status\"",
        ],
    ) {
        return None;
    }
    if payload.contains("\"step.delta\"") || payload.contains("\"content.delta\"") {
        return parse_gemini_interaction_delta(payload);
    }
    if payload.contains("\"candidates\"") {
        #[derive(Deserialize)]
        struct Part<'a> {
            #[serde(borrow)]
            text: Cow<'a, str>,
            #[serde(default)]
            thought: Option<bool>,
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
        let kind = if part.thought == Some(true) {
            FastDeltaKind::Thinking
        } else {
            FastDeltaKind::Text
        };
        return Some(FastTextDelta {
            kind,
            text: part.text,
            openai_seq: None,
            gemini_event_id: None,
            anthropic_block_index: None,
        });
    }
    None
}

fn parse_custom_openai_delta(payload: &str) -> Option<FastTextDelta<'_>> {
    #[derive(Deserialize)]
    struct Delta<'a> {
        #[serde(borrow, default)]
        content: Option<Cow<'a, str>>,
        #[serde(borrow, default)]
        reasoning_content: Option<Cow<'a, str>>,
        #[serde(borrow, default)]
        reasoning: Option<Cow<'a, str>>,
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
    if !(payload.contains("\"content\"")
        || payload.contains("\"reasoning_content\"")
        || payload.contains("\"reasoning\""))
        || has_any_marker(
            payload,
            &[
                "\"tool_calls\"",
                "\"function_call\"",
                "\"reasoning_details\"",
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
    let visible = choice.delta.content.filter(|s| !s.is_empty());
    let thinking = choice
        .delta
        .reasoning_content
        .or(choice.delta.reasoning)
        .filter(|s| !s.is_empty());
    match (visible, thinking) {
        (Some(text), None) => Some(FastTextDelta {
            kind: FastDeltaKind::Text,
            text,
            openai_seq: None,
            gemini_event_id: None,
            anthropic_block_index: None,
        }),
        (None, Some(text)) => Some(FastTextDelta {
            kind: FastDeltaKind::Thinking,
            text,
            openai_seq: None,
            gemini_event_id: None,
            anthropic_block_index: None,
        }),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fast_text_delta_parses_all_four_dialects_and_bails_on_metadata() {
        let oa = r#"{"type":"response.output_text.delta","sequence_number":7,"delta":"hi"}"#;
        assert_eq!(
            try_parse_fast_text_delta(ProviderDialect::OpenAi, oa),
            Some(FastTextDelta {
                kind: FastDeltaKind::Text,
                text: Cow::Borrowed("hi"),
                openai_seq: Some(7),
                gemini_event_id: None,
                anthropic_block_index: None,
            })
        );

        let ant =
            r#"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"ok"}}"#;
        assert_eq!(
            try_parse_fast_text_delta(ProviderDialect::Anthropic, ant).map(|d| (d.kind, d.text)),
            Some((FastDeltaKind::Text, Cow::Borrowed("ok")))
        );

        let gem =
            r#"{"event_type":"step.delta","event_id":"ev_1","delta":{"type":"text","text":"gm"}}"#;
        assert_eq!(
            try_parse_fast_text_delta(ProviderDialect::GoogleGemini, gem),
            Some(FastTextDelta {
                kind: FastDeltaKind::Text,
                text: Cow::Borrowed("gm"),
                openai_seq: None,
                gemini_event_id: Some("ev_1"),
                anthropic_block_index: None,
            })
        );

        let gem_gen = r#"{"candidates":[{"content":{"parts":[{"text":"gc"}],"role":"model"}}]}"#;
        assert_eq!(
            try_parse_fast_text_delta(ProviderDialect::GoogleGemini, gem_gen)
                .map(|d| (d.kind, d.text)),
            Some((FastDeltaKind::Text, Cow::Borrowed("gc")))
        );

        let custom = r#"{"choices":[{"index":0,"delta":{"content":"cx"},"finish_reason":null}],"usage":null}"#;
        assert_eq!(
            try_parse_fast_text_delta(ProviderDialect::CustomOpenAi, custom)
                .map(|d| (d.kind, d.text)),
            Some((FastDeltaKind::Text, Cow::Borrowed("cx")))
        );

        let custom_done =
            r#"{"choices":[{"index":0,"delta":{"content":"cx"},"finish_reason":"stop"}]}"#;
        assert!(try_parse_fast_text_delta(ProviderDialect::CustomOpenAi, custom_done).is_none());
    }

    #[test]
    fn fast_thinking_delta_parses_all_four_dialects_and_bails_on_signatures() {
        let oa = r#"{"type":"response.reasoning_summary_text.delta","sequence_number":3,"delta":"step 1"}"#;
        assert_eq!(
            try_parse_fast_text_delta(ProviderDialect::OpenAi, oa),
            Some(FastTextDelta {
                kind: FastDeltaKind::Thinking,
                text: Cow::Borrowed("step 1"),
                openai_seq: Some(3),
                gemini_event_id: None,
                anthropic_block_index: None,
            })
        );

        let ant = r#"{"type":"content_block_delta","index":2,"delta":{"type":"thinking_delta","thinking":"plan A"}}"#;
        assert_eq!(
            try_parse_fast_text_delta(ProviderDialect::Anthropic, ant),
            Some(FastTextDelta {
                kind: FastDeltaKind::Thinking,
                text: Cow::Borrowed("plan A"),
                openai_seq: None,
                gemini_event_id: None,
                anthropic_block_index: Some(2),
            })
        );

        let gem = r#"{"event_type":"step.delta","event_id":"ev_t","delta":{"type":"thought_summary","content":{"type":"text","text":"Fetching."}}}"#;
        assert_eq!(
            try_parse_fast_text_delta(ProviderDialect::GoogleGemini, gem),
            Some(FastTextDelta {
                kind: FastDeltaKind::Thinking,
                text: Cow::Borrowed("Fetching."),
                openai_seq: None,
                gemini_event_id: Some("ev_t"),
                anthropic_block_index: None,
            })
        );

        let gem_gen = r#"{"candidates":[{"content":{"parts":[{"text":"hmm","thought":true}]}}]}"#;
        assert_eq!(
            try_parse_fast_text_delta(ProviderDialect::GoogleGemini, gem_gen)
                .map(|d| (d.kind, d.text)),
            Some((FastDeltaKind::Thinking, Cow::Borrowed("hmm")))
        );

        let gem_sig = r#"{"candidates":[{"content":{"parts":[{"text":"hmm","thought":true,"thoughtSignature":"sig123"}]}}]}"#;
        assert!(try_parse_fast_text_delta(ProviderDialect::GoogleGemini, gem_sig).is_none());

        let custom = r#"{"choices":[{"index":0,"delta":{"content":null,"reasoning_content":"chain"},"finish_reason":null}]}"#;
        assert_eq!(
            try_parse_fast_text_delta(ProviderDialect::CustomOpenAi, custom)
                .map(|d| (d.kind, d.text)),
            Some((FastDeltaKind::Thinking, Cow::Borrowed("chain")))
        );

        let custom_both =
            r#"{"choices":[{"index":0,"delta":{"content":"hi","reasoning_content":"chain"}}]}"#;
        assert!(try_parse_fast_text_delta(ProviderDialect::CustomOpenAi, custom_both).is_none());
    }
}
