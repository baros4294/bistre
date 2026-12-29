//! Zero-`serde_json::Value` fast path for pure visible text-delta and thinking-delta SSE frames
//! across all 4 provider wire dialects. Any frame containing usage, tool calls, signatures, finish
//! reasons, grounding citations, errors, or media falls back cleanly (`None`) to full `Value`
//! decoding.

#[cfg(test)]
mod tests;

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

fn parse_openai_delta(payload: &str) -> Option<FastTextDelta<'_>> {
    #[derive(Deserialize)]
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
    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Inner<'a> {
        #[serde(rename = "type")]
        kind: &'a str,
        #[serde(borrow, default)]
        text: Option<Cow<'a, str>>,
        #[serde(borrow, default)]
        thinking: Option<Cow<'a, str>>,
    }
    #[derive(Deserialize)]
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
    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Content<'a> {
        #[serde(rename = "type", borrow, default)]
        _kind: Option<Cow<'a, str>>,
        #[serde(borrow, default)]
        text: Option<Cow<'a, str>>,
    }
    #[derive(Deserialize)]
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
    #[derive(Deserialize)]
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
        #[derive(Deserialize)]
        #[serde(deny_unknown_fields)]
        struct Part<'a> {
            #[serde(borrow)]
            text: Cow<'a, str>,
            #[serde(default)]
            thought: Option<bool>,
        }
        #[derive(Deserialize)]
        #[serde(deny_unknown_fields)]
        struct Content<'a> {
            #[serde(borrow)]
            parts: [Part<'a>; 1],
            #[serde(rename = "role", borrow, default)]
            _role: Option<Cow<'a, str>>,
        }
        #[derive(Deserialize)]
        #[serde(deny_unknown_fields)]
        struct Candidate<'a> {
            #[serde(borrow)]
            content: Content<'a>,
            #[serde(rename = "index", default)]
            _index: Option<u64>,
        }
        #[derive(Deserialize)]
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
    #[derive(Deserialize)]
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
    #[derive(Deserialize)]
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
    #[derive(Deserialize)]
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
