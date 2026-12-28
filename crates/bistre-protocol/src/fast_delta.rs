//! Zero-`serde_json::Value` fast path for pure visible text-delta and thinking-delta SSE frames
//! across all 4 provider wire dialects. Any frame containing usage, tool calls, signatures, finish
//! reasons, grounding citations, errors, or media falls back cleanly (`None`) to full `Value`
//! decoding.

use std::borrow::Cow;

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

fn parse_openai_delta(payload: &str) -> Option<FastTextDelta<'_>> {
    #[derive(bistre_protocol_macros::MapDeserialize)]
    #[serde(deny_unknown_fields)]
    struct Frame<'a> {
        #[serde(rename = "type")]
        kind: &'a str,
        #[serde(default)]
        sequence_number: Option<u64>,
        #[serde(borrow)]
        delta: Cow<'a, str>,
        #[serde(rename = "item_id", borrow, default)]
        _item_id: Option<Cow<'a, str>>,
        #[serde(rename = "output_index", default)]
        _output_index: Option<u64>,
        #[serde(rename = "content_index", default)]
        _content_index: Option<u64>,
        #[serde(rename = "summary_index", default)]
        _summary_index: Option<u64>,
        #[serde(rename = "obfuscation", borrow, default)]
        _obfuscation: Option<Cow<'a, str>>,
        #[serde(rename = "logprobs", default)]
        _logprobs: Option<[serde::de::IgnoredAny; 0]>,
    }
    if !(payload.contains("\"response.output_text.delta\"")
        || payload.contains("\"response.reasoning_summary_text.delta\"")
        || payload.contains("\"response.reasoning_text.delta\""))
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
    #[derive(bistre_protocol_macros::MapDeserialize)]
    #[serde(deny_unknown_fields)]
    struct Inner<'a> {
        #[serde(rename = "type")]
        kind: &'a str,
        #[serde(borrow, default)]
        text: Option<Cow<'a, str>>,
        #[serde(borrow, default)]
        thinking: Option<Cow<'a, str>>,
    }
    #[derive(bistre_protocol_macros::MapDeserialize)]
    #[serde(deny_unknown_fields)]
    struct Frame<'a> {
        #[serde(rename = "type")]
        kind: &'a str,
        #[serde(default)]
        index: Option<usize>,
        #[serde(borrow)]
        delta: Inner<'a>,
    }
    if !(payload.contains("\"text_delta\"") || payload.contains("\"thinking_delta\"")) {
        return None;
    }
    let Ok(frame) = serde_json::from_str::<Frame<'_>>(payload) else {
        return None;
    };
    if frame.kind != "content_block_delta" {
        return None;
    }
    match frame.delta.kind {
        "text_delta" if frame.delta.thinking.is_none() => Some(FastTextDelta {
            kind: FastDeltaKind::Text,
            text: frame.delta.text?,
            openai_seq: None,
            gemini_event_id: None,
            anthropic_block_index: None,
        }),
        "thinking_delta" if frame.delta.text.is_none() => Some(FastTextDelta {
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
    #[derive(bistre_protocol_macros::MapDeserialize)]
    #[serde(deny_unknown_fields)]
    struct Content<'a> {
        #[serde(rename = "type", borrow, default)]
        _kind: Option<Cow<'a, str>>,
        #[serde(borrow, default)]
        text: Option<Cow<'a, str>>,
    }
    #[derive(bistre_protocol_macros::MapDeserialize)]
    #[serde(deny_unknown_fields)]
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
    #[derive(bistre_protocol_macros::MapDeserialize)]
    #[serde(deny_unknown_fields)]
    struct Frame<'a> {
        event_type: &'a str,
        #[serde(default)]
        event_id: Option<&'a str>,
        #[serde(default)]
        id: Option<&'a str>,
        #[serde(rename = "index", default)]
        _index: Option<u64>,
        #[serde(rename = "step_id", borrow, default)]
        _step_id: Option<Cow<'a, str>>,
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
    if payload.contains("\"step.delta\"") || payload.contains("\"content.delta\"") {
        return parse_gemini_interaction_delta(payload);
    }
    if payload.contains("\"candidates\"") {
        #[derive(bistre_protocol_macros::MapDeserialize)]
        #[serde(deny_unknown_fields)]
        struct Part<'a> {
            #[serde(borrow)]
            text: Cow<'a, str>,
            #[serde(default)]
            thought: Option<bool>,
        }
        #[derive(bistre_protocol_macros::MapDeserialize)]
        #[serde(deny_unknown_fields)]
        struct Content<'a> {
            #[serde(borrow)]
            parts: [Part<'a>; 1],
            #[serde(rename = "role", borrow, default)]
            _role: Option<Cow<'a, str>>,
        }
        #[derive(bistre_protocol_macros::MapDeserialize)]
        #[serde(deny_unknown_fields)]
        struct Candidate<'a> {
            #[serde(borrow)]
            content: Content<'a>,
            #[serde(rename = "index", default)]
            _index: Option<u64>,
        }
        #[derive(bistre_protocol_macros::MapDeserialize)]
        #[serde(deny_unknown_fields)]
        struct Frame<'a> {
            #[serde(borrow)]
            candidates: [Candidate<'a>; 1],
            #[serde(rename = "modelVersion", borrow, default)]
            _model_version: Option<Cow<'a, str>>,
            #[serde(rename = "responseId", borrow, default)]
            _response_id: Option<Cow<'a, str>>,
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
    #[derive(bistre_protocol_macros::MapDeserialize)]
    #[serde(deny_unknown_fields)]
    struct Delta<'a> {
        #[serde(rename = "role", borrow, default)]
        _role: Option<Cow<'a, str>>,
        #[serde(borrow, default)]
        content: Option<Cow<'a, str>>,
        #[serde(borrow, default)]
        reasoning_content: Option<Cow<'a, str>>,
        #[serde(borrow, default)]
        reasoning: Option<Cow<'a, str>>,
        #[serde(default)]
        refusal: Option<serde::de::IgnoredAny>,
    }
    #[derive(bistre_protocol_macros::MapDeserialize)]
    #[serde(deny_unknown_fields)]
    struct Choice<'a> {
        #[serde(rename = "index", default)]
        _index: Option<u64>,
        #[serde(borrow)]
        delta: Delta<'a>,
        #[serde(default)]
        finish_reason: Option<serde::de::IgnoredAny>,
        #[serde(default)]
        native_finish_reason: Option<serde::de::IgnoredAny>,
        #[serde(default)]
        logprobs: Option<serde::de::IgnoredAny>,
    }
    #[derive(bistre_protocol_macros::MapDeserialize)]
    #[serde(deny_unknown_fields)]
    struct Frame<'a> {
        #[serde(borrow)]
        choices: [Choice<'a>; 1],
        #[serde(default)]
        usage: Option<serde::de::IgnoredAny>,
        #[serde(rename = "id", borrow, default)]
        _id: Option<Cow<'a, str>>,
        #[serde(rename = "object", borrow, default)]
        _object: Option<Cow<'a, str>>,
        #[serde(rename = "created", default)]
        _created: Option<u64>,
        #[serde(rename = "model", borrow, default)]
        _model: Option<Cow<'a, str>>,
        #[serde(rename = "system_fingerprint", borrow, default)]
        _system_fingerprint: Option<Cow<'a, str>>,
        #[serde(rename = "provider", borrow, default)]
        _provider: Option<Cow<'a, str>>,
    }
    if !(payload.contains("\"content\"")
        || payload.contains("\"reasoning_content\"")
        || payload.contains("\"reasoning\""))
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
    if choice.finish_reason.is_some()
        || choice.native_finish_reason.is_some()
        || choice.logprobs.is_some()
        || choice.delta.refusal.is_some()
    {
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

    #[test]
    fn fast_delta_rejects_injected_metadata_and_unknown_keys() {
        let cases = [
            // OpenAI Responses top-level metadata & unknown keys
            (
                ProviderDialect::OpenAi,
                r#"{"type":"response.output_text.delta","delta":"hi","service_tier":"priority"}"#,
            ),
            (
                ProviderDialect::OpenAi,
                r#"{"type":"response.output_text.delta","delta":"hi","annotations":[{"type":"url_citation","url":"https://a.example"}]}"#,
            ),
            (
                ProviderDialect::OpenAi,
                r#"{"type":"response.output_text.delta","delta":"hi","usage":{"input_tokens":1}}"#,
            ),
            (
                ProviderDialect::OpenAi,
                r#"{"type":"response.output_text.delta","delta":"hi","future_field":1}"#,
            ),
            // Anthropic top-level and nested metadata keys
            (
                ProviderDialect::Anthropic,
                r#"{"type":"content_block_delta","index":0,"speed":"fast","delta":{"type":"text_delta","text":"hi"}}"#,
            ),
            (
                ProviderDialect::Anthropic,
                r#"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"hi","citations":[{"type":"web_search_result_location"}]}}"#,
            ),
            (
                ProviderDialect::Anthropic,
                r#"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"t","signature":"sig"}}"#,
            ),
            // Gemini Interactions top-level and nested metadata keys
            (
                ProviderDialect::GoogleGemini,
                r#"{"event_type":"step.delta","interaction_id":"int_1","delta":{"type":"text","text":"hi"}}"#,
            ),
            (
                ProviderDialect::GoogleGemini,
                r#"{"event_type":"step.delta","usage_metadata":{"total_tokens":5},"delta":{"type":"text","text":"hi"}}"#,
            ),
            (
                ProviderDialect::GoogleGemini,
                r#"{"event_type":"step.delta","delta":{"type":"thought","thought":"plan","thought_signature":"sig_1"}}"#,
            ),
            (
                ProviderDialect::GoogleGemini,
                r#"{"event_type":"step.delta","delta":{"type":"text","text":"hi","annotations":[{"type":"url_citation"}]}}"#,
            ),
            // Gemini classic generateContent metadata keys
            (
                ProviderDialect::GoogleGemini,
                r#"{"candidates":[{"content":{"parts":[{"text":"hi"}]},"groundingMetadata":{"groundingChunks":[]}}]}"#,
            ),
            (
                ProviderDialect::GoogleGemini,
                r#"{"candidates":[{"content":{"parts":[{"text":"hi"}]},"grounding_metadata":{"web_search_queries":["q"]}}]}"#,
            ),
            (
                ProviderDialect::GoogleGemini,
                r#"{"candidates":[{"content":{"parts":[{"text":"hi"}]},"finishReason":"STOP"}]}"#,
            ),
            (
                ProviderDialect::GoogleGemini,
                r#"{"candidates":[{"content":{"parts":[{"text":"hi"}]}}],"usageMetadata":{"totalTokenCount":4}}"#,
            ),
            (
                ProviderDialect::GoogleGemini,
                r#"{"candidates":[{"content":{"parts":[{"text":"hi","thought_signature":"sig_2"}]}}]}"#,
            ),
            // CustomOpenAi metadata & unknown keys
            (
                ProviderDialect::CustomOpenAi,
                r#"{"choices":[{"index":0,"delta":{"content":"hi","annotations":[{"type":"url_citation"}]}}]}"#,
            ),
            (
                ProviderDialect::CustomOpenAi,
                r#"{"choices":[{"index":0,"delta":{"content":"hi"}}],"citations":["https://a.example"]}"#,
            ),
            (
                ProviderDialect::CustomOpenAi,
                r#"{"choices":[{"index":0,"delta":{"content":"hi"}}],"service_tier":"default"}"#,
            ),
            (
                ProviderDialect::CustomOpenAi,
                r#"{"choices":[{"index":0,"delta":{"content":"hi","unknown_nested":true}}]}"#,
            ),
        ];
        for (dialect, payload) in cases {
            assert!(
                try_parse_fast_text_delta(dialect, payload).is_none(),
                "expected fallback for {dialect:?}: {payload}"
            );
        }
    }

    #[test]
    fn fast_delta_allows_marker_words_in_text_and_null_custom_envelopes() {
        let marker_text = r#"grounding citation "usage" error web_search_result_location"#;
        let oa = serde_json::json!({
            "type": "response.output_text.delta",
            "sequence_number": 9,
            "item_id": "msg_1",
            "output_index": 0,
            "content_index": 0,
            "logprobs": [],
            "delta": marker_text,
        })
        .to_string();
        assert_eq!(
            try_parse_fast_text_delta(ProviderDialect::OpenAi, &oa).map(|d| d.text.into_owned()),
            Some(marker_text.to_owned())
        );

        let ant = serde_json::json!({
            "type": "content_block_delta",
            "index": 0,
            "delta": { "type": "text_delta", "text": marker_text },
        })
        .to_string();
        assert_eq!(
            try_parse_fast_text_delta(ProviderDialect::Anthropic, &ant)
                .map(|d| d.text.into_owned()),
            Some(marker_text.to_owned())
        );

        let gem_int = serde_json::json!({
            "event_type": "step.delta",
            "index": 0,
            "event_id": "ev_m",
            "delta": { "type": "text", "text": marker_text },
        })
        .to_string();
        assert_eq!(
            try_parse_fast_text_delta(ProviderDialect::GoogleGemini, &gem_int)
                .map(|d| d.text.into_owned()),
            Some(marker_text.to_owned())
        );

        let gem_classic = serde_json::json!({
            "candidates": [{ "index": 0, "content": { "role": "model", "parts": [{ "text": marker_text }] } }],
            "modelVersion": "test-chat-model",
        })
        .to_string();
        assert_eq!(
            try_parse_fast_text_delta(ProviderDialect::GoogleGemini, &gem_classic)
                .map(|d| d.text.into_owned()),
            Some(marker_text.to_owned())
        );

        let custom_null = serde_json::json!({
            "id": "chatcmpl-1",
            "object": "chat.completion.chunk",
            "created": 1_700_000_000_u64,
            "model": "test-chat-model",
            "usage": null,
            "choices": [{
                "index": 0,
                "delta": { "role": "assistant", "content": marker_text, "refusal": null },
                "finish_reason": null,
                "native_finish_reason": null,
                "logprobs": null,
            }],
        })
        .to_string();
        assert_eq!(
            try_parse_fast_text_delta(ProviderDialect::CustomOpenAi, &custom_null)
                .map(|d| d.text.into_owned()),
            Some(marker_text.to_owned())
        );

        for rejected in [
            r#"{"choices":[{"index":0,"delta":{"content":"hi","refusal":"nope"},"finish_reason":null}]}"#,
            r#"{"choices":[{"index":0,"delta":{"content":"hi"},"finish_reason":"length"}]}"#,
            r#"{"choices":[{"index":0,"delta":{"content":"hi"},"finish_reason":null}],"usage":{"prompt_tokens":1}}"#,
        ] {
            assert!(
                try_parse_fast_text_delta(ProviderDialect::CustomOpenAi, rejected).is_none(),
                "expected CustomOpenAi fallback for {rejected}"
            );
        }
    }
}
