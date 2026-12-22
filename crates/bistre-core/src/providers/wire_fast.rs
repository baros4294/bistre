//! Single-pass typed SSE delta deserialization fast path across all 4 provider dialects.
//!
//! Hot-path streaming frames (~95% of chunks) carry only incremental visible text or thinking
//! deltas without usage, tool calls, grounding citations, media blobs, finish markers, or
//! cryptographic signatures. Deserializing those directly into borrowed `Cow<'a, str>` structs
//! skips `serde_json::Value` tree allocation (`1.75 ms -> ~0.4-0.5 ms` per 500-chunk stream)
//! while falling back to the full `serde_json::Value` path for every structural frame.

use std::borrow::Cow;
use std::sync::LazyLock;

use aho_corasick::AhoCorasick;
use bistre_protocol::ProviderDialect;
use serde::Deserialize;
use serde_json::value::RawValue;

use super::wire_stream::StreamState;

/// Parsed hot-path SSE frame needing no `serde_json::Value` tree allocation.
#[derive(Default)]
pub(crate) struct FastSseDelta<'a> {
    pub(crate) text: Option<Cow<'a, str>>,
    pub(crate) thinking: Option<Cow<'a, str>>,
    pub(crate) sequence_number: Option<u64>,
    pub(crate) event_id: Option<Cow<'a, str>>,
    pub(crate) anthropic_block_index: Option<usize>,
    pub(crate) gemini_thought_append: bool,
}

/// Returns `true` when `payload` contains any marker that requires the full `Value` parser
/// (tool calls, stop reasons, errors, grounding, media, or reasoning signatures).
fn needs_full_value_parse(payload: &str) -> bool {
    const SLOW_MARKERS: [&str; 24] = [
        "\"error\"",
        "\"tool_calls\"",
        "\"function_call",
        "\"functionCall\"",
        "\"tool_use\"",
        "\"stop_reason\"",
        "\"grounding",
        "\"url_citation\"",
        "\"web_search_result",
        "\"inlineData\"",
        "\"inline_data\"",
        "\"audio\"",
        "\"images\"",
        "\"reasoning_details\"",
        "\"thoughtSignature\"",
        "\"thought_signature\"",
        "\"signature\"",
        "\"encrypted_content\"",
        "\"annotations\"",
        "\"interaction_id\"",
        "\"interaction\"",
        "\"status\"",
        "\"continuation_token\"",
        "\"continuationToken\"",
    ];
    static SLOW_MATCHER: LazyLock<Option<AhoCorasick>> =
        LazyLock::new(|| match AhoCorasick::new(SLOW_MARKERS) {
            Ok(ac) => Some(ac),
            Err(_) => None,
        });
    SLOW_MATCHER.as_ref().is_none_or(|ac| ac.is_match(payload))
}

fn is_billed_service_tier(tier: Option<&str>) -> bool {
    tier.is_some_and(|t| t.eq_ignore_ascii_case("priority") || t.eq_ignore_ascii_case("flex"))
}

fn single<T>(v: Vec<T>) -> Option<T> {
    let mut it = v.into_iter();
    let first = it.next()?;
    it.next().is_none().then_some(first)
}

/// Attempts single-pass typed deserialization for a pure text or thinking SSE delta frame.
/// Returns `None` for any structural, terminal, usage, tool, grounding, media, or unknown frame.
pub(crate) fn try_parse_fast_delta(
    dialect: ProviderDialect,
    payload: &str,
) -> Option<FastSseDelta<'_>> {
    if payload.is_empty() || needs_full_value_parse(payload) {
        return None;
    }
    match dialect {
        ProviderDialect::OpenAi => parse_openai_or_chat_fast(payload, true),
        ProviderDialect::Anthropic => parse_anthropic_fast(payload),
        ProviderDialect::CustomOpenAi => parse_openai_or_chat_fast(payload, false),
        ProviderDialect::GoogleGemini => parse_gemini_fast(payload),
    }
}

#[derive(Deserialize)]
struct OpenAiFast<'a> {
    #[serde(rename = "type", borrow)]
    kind: Option<Cow<'a, str>>,
    #[serde(borrow)]
    delta: Option<Cow<'a, str>>,
    sequence_number: Option<u64>,
    #[serde(borrow)]
    id: Option<Cow<'a, str>>,
    #[serde(borrow)]
    choices: Option<Vec<ChatFastChoice<'a>>>,
    usage: Option<&'a RawValue>,
    response: Option<&'a RawValue>,
    #[serde(borrow)]
    service_tier: Option<Cow<'a, str>>,
}

#[derive(Deserialize)]
struct ChatFastChoice<'a> {
    #[serde(borrow)]
    delta: Option<ChatFastDelta<'a>>,
    finish_reason: Option<&'a RawValue>,
}

#[derive(Deserialize)]
struct ChatFastDelta<'a> {
    #[serde(borrow)]
    content: Option<Cow<'a, str>>,
    #[serde(borrow)]
    reasoning_content: Option<Cow<'a, str>>,
    #[serde(borrow)]
    reasoning: Option<Cow<'a, str>>,
}

fn decode_fast<'a, T: Deserialize<'a>>(payload: &'a str) -> Option<T> {
    // Speculative zero-copy fast path: `None` falls back to the full `serde_json::Value` parser.
    match serde_json::from_str(payload) {
        Ok(val) => Some(val),
        Err(_) => None,
    }
}

fn parse_openai_or_chat_fast(payload: &str, allow_responses: bool) -> Option<FastSseDelta<'_>> {
    let frame: OpenAiFast<'_> = decode_fast(payload)?;
    if frame.usage.is_some() || is_billed_service_tier(frame.service_tier.as_deref()) {
        return None;
    }
    if allow_responses && let Some(kind) = frame.kind.as_deref() {
        // Preserve provider_response_id and nested response metadata capture on full path.
        if frame.id.as_deref().is_some_and(|s| !s.is_empty()) || frame.response.is_some() {
            return None;
        }
        return match kind {
            "response.output_text.delta" => Some(FastSseDelta {
                text: frame.delta,
                sequence_number: frame.sequence_number,
                ..Default::default()
            }),
            "response.reasoning_summary_text.delta" | "response.reasoning_text.delta" => {
                Some(FastSseDelta {
                    thinking: frame.delta,
                    sequence_number: frame.sequence_number,
                    ..Default::default()
                })
            }
            _ => None,
        };
    }
    // Plain-JSON chat completions carry `"message"` rather than `"delta"`; route those to full path.
    if payload.contains("\"message\"") {
        return None;
    }
    let choice = single(frame.choices?)?;
    if choice.finish_reason.is_some() {
        return None;
    }
    let delta = choice.delta?;
    let thinking = delta
        .reasoning_content
        .filter(|s| !s.is_empty())
        .or_else(|| delta.reasoning.filter(|s| !s.is_empty()));
    let text = delta.content.filter(|s| !s.is_empty());
    if text.is_none() && thinking.is_none() {
        return None;
    }
    Some(FastSseDelta {
        text,
        thinking,
        ..Default::default()
    })
}

#[derive(Deserialize)]
struct AnthropicFast<'a> {
    #[serde(rename = "type", borrow)]
    kind: Option<Cow<'a, str>>,
    index: Option<usize>,
    #[serde(borrow)]
    delta: Option<AnthropicFastDelta<'a>>,
    usage: Option<&'a RawValue>,
    message: Option<&'a RawValue>,
}

#[derive(Deserialize)]
struct AnthropicFastDelta<'a> {
    #[serde(rename = "type", borrow)]
    kind: Option<Cow<'a, str>>,
    #[serde(borrow)]
    text: Option<Cow<'a, str>>,
    #[serde(borrow)]
    thinking: Option<Cow<'a, str>>,
}

fn parse_anthropic_fast(payload: &str) -> Option<FastSseDelta<'_>> {
    let frame: AnthropicFast<'_> = decode_fast(payload)?;
    if frame.kind.as_deref() != Some("content_block_delta")
        || frame.usage.is_some()
        || frame.message.is_some()
    {
        return None;
    }
    let delta = frame.delta?;
    match delta.kind.as_deref() {
        Some("text_delta") => Some(FastSseDelta {
            text: delta.text,
            ..Default::default()
        }),
        Some("thinking_delta") => Some(FastSseDelta {
            thinking: delta.thinking,
            anthropic_block_index: Some(frame.index.unwrap_or(0)),
            ..Default::default()
        }),
        _ => None,
    }
}

#[derive(Deserialize)]
struct GeminiFast<'a> {
    #[serde(borrow)]
    event_type: Option<Cow<'a, str>>,
    #[serde(borrow)]
    event_id: Option<Cow<'a, str>>,
    #[serde(borrow)]
    id: Option<Cow<'a, str>>,
    #[serde(borrow)]
    delta: Option<GeminiFastDelta<'a>>,
    #[serde(borrow)]
    candidates: Option<Vec<GeminiFastCandidate<'a>>>,
    usage: Option<&'a RawValue>,
    #[serde(alias = "usageMetadata")]
    usage_metadata: Option<&'a RawValue>,
    #[serde(borrow)]
    service_tier: Option<Cow<'a, str>>,
}

#[derive(Deserialize)]
struct GeminiFastDelta<'a> {
    #[serde(rename = "type", borrow)]
    kind: Option<Cow<'a, str>>,
    #[serde(borrow)]
    text: Option<Cow<'a, str>>,
    #[serde(borrow)]
    thought: Option<Cow<'a, str>>,
}

#[derive(Deserialize)]
struct GeminiFastCandidate<'a> {
    #[serde(borrow)]
    content: Option<GeminiFastContent<'a>>,
    #[serde(rename = "finishReason", alias = "finish_reason")]
    finish_reason: Option<&'a RawValue>,
}

#[derive(Deserialize)]
struct GeminiFastContent<'a> {
    #[serde(borrow)]
    parts: Option<Vec<GeminiFastPart<'a>>>,
}

#[derive(Deserialize)]
struct GeminiFastPart<'a> {
    #[serde(borrow)]
    text: Option<Cow<'a, str>>,
    thought: Option<bool>,
}

fn parse_gemini_fast(payload: &str) -> Option<FastSseDelta<'_>> {
    let frame: GeminiFast<'_> = decode_fast(payload)?;
    if frame.usage.is_some()
        || frame.usage_metadata.is_some()
        || is_billed_service_tier(frame.service_tier.as_deref())
    {
        return None;
    }
    if let Some(ev) = frame.event_type.as_deref() {
        if !matches!(ev, "step.delta" | "content.delta") {
            return None;
        }
        let event_id = frame
            .event_id
            .filter(|s| !s.is_empty())
            .or_else(|| frame.id.filter(|s| !s.is_empty()));
        let delta = frame.delta?;
        return match delta.kind.as_deref() {
            Some("text") => Some(FastSseDelta {
                text: Some(delta.text?),
                event_id,
                ..Default::default()
            }),
            Some("thought") => Some(FastSseDelta {
                thinking: Some(delta.thought.or(delta.text)?),
                event_id,
                gemini_thought_append: true,
                ..Default::default()
            }),
            _ => None,
        };
    }
    let candidate = single(frame.candidates?)?;
    if candidate.finish_reason.is_some() {
        return None;
    }
    let part = single(candidate.content?.parts?)?;
    let txt = part.text?;
    if part.thought == Some(true) {
        Some(FastSseDelta {
            thinking: Some(txt),
            gemini_thought_append: true,
            ..Default::default()
        })
    } else {
        Some(FastSseDelta {
            text: Some(txt),
            ..Default::default()
        })
    }
}

impl StreamState {
    pub(super) fn emit_thinking_delta<T: FnMut(&str) + Send>(
        &mut self,
        thought: &str,
        on_thinking: &mut T,
    ) {
        self.mark_thinking_token(thought);
        let start = *self
            .thinking_started
            .get_or_insert_with(std::time::Instant::now);
        self.out.thinking_duration_ms = i64::try_from(start.elapsed().as_millis()).unwrap_or(0);
        self.out.thinking_text.push_str(thought);
        on_thinking(thought);
    }

    pub(super) fn emit_visible_delta<F: FnMut(&str) + Send>(
        &mut self,
        delta: &str,
        on_delta: &mut F,
    ) {
        let clean = self.text_norm.push(delta);
        if !clean.is_empty() {
            self.mark_visible_token(&clean);
            self.out.full_text.push_str(&clean);
            on_delta(&clean);
        }
    }

    /// Applies a pure text/thinking SSE delta via typed borrowed deserialization, returning
    /// `true` when handled so `handle_payload` skips `serde_json::Value` allocation.
    pub(super) fn try_handle_fast_delta<F, T>(
        &mut self,
        dialect: ProviderDialect,
        payload: &str,
        on_delta: &mut F,
        on_thinking: &mut T,
    ) -> bool
    where
        F: FnMut(&str) + Send,
        T: FnMut(&str) + Send,
    {
        let Some(fast) = try_parse_fast_delta(dialect, payload) else {
            return false;
        };
        if dialect == ProviderDialect::OpenAi
            && let Some(seq) = fast.sequence_number
            && self.record_openai_seq(seq)
        {
            return true;
        }
        if dialect == ProviderDialect::GoogleGemini
            && let Some(eid) = fast.event_id
            && !eid.is_empty()
            && self.record_gemini_event_id(eid.as_ref())
        {
            return true;
        }
        if let Some(thought) = fast.thinking
            && !thought.is_empty()
        {
            if let Some(idx) = fast.anthropic_block_index {
                let blk = self.anthropic_blocks.entry(idx).or_default();
                if blk.kind.is_empty() {
                    "thinking".clone_into(&mut blk.kind);
                }
                blk.text.push_str(&thought);
            }
            if fast.gemini_thought_append {
                self.gemini_thought_buf.push_str(&thought);
            }
            if dialect == ProviderDialect::GoogleGemini {
                self.gemini_streamed_thinking.push_str(&thought);
            }
            self.emit_thinking_delta(&thought, on_thinking);
        }
        if let Some(delta) = fast.text {
            if dialect == ProviderDialect::GoogleGemini {
                self.gemini_streamed_text.push_str(&delta);
            }
            self.emit_visible_delta(&delta, on_delta);
        }
        true
    }
}
