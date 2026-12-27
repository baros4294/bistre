//! Stateful SSE stream accumulator across all Big 3 + Custom dialects.
//!
//! Captures:
//! - Incremental visible text deltas (normalized to `\n`) and thinking deltas
//! - Exact cryptographic reasoning/thinking blocks (`OpenAI` `reasoning.encrypted_content`,
//!   Anthropic `thinking.signature` + `redacted_thinking.data`, Gemini `thoughtSignature`)
//! - Provider server response / interaction IDs (for opt-in stateful chaining & usage dedup)
//! - Streaming tool/function calls across all 4 dialects (`OpenAI` `function_call`, Anthropic
//!   `tool_use`, Gemini `functionCall`, `CustomOpenAi` `delta.tool_calls`)

mod dispatch;
mod finalize;
mod outcome;
mod tool_args;

use std::collections::{BTreeMap, HashSet};
use std::time::Instant;

#[cfg(test)]
use bistre_protocol::{DiagnosticKey, ProviderDialect, UsageMetrics};
#[cfg(test)]
use serde_json::Value;

pub use outcome::StreamOutcome;
pub(crate) use outcome::{
    ActiveServerTools, CallSlotKey, GeminiPartialCallAcc, OPENAI_HOSTED_TOOL_TYPES, OpenAiToolAcc,
    is_openai_hosted_tool_type,
};
pub(super) use outcome::{AnthropicBlockAcc, DecodedFrame};
pub(crate) use tool_args::{is_valid_json, is_valid_json_object, normalize_tool_args};

#[cfg(test)]
use crate::finish::FinishKind;
#[cfg(test)]
use crate::replay_policy::ReasoningBlock;
use crate::sse::StreamingTextBuffer;

/// Mutable accumulator for one streamed reply across all 4 dialects.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Independent per-dialect streaming and protocol ordering flags."
)]
#[derive(Debug, Default)]
pub struct StreamState {
    pub(crate) out: StreamOutcome,
    pub(crate) text_norm: StreamingTextBuffer,
    pub(crate) started_at: Option<Instant>,
    pub(crate) first_token_at: Option<Instant>,
    pub(crate) last_token_at: Option<Instant>,
    pub(crate) first_visible_at: Option<Instant>,
    pub(crate) last_visible_at: Option<Instant>,
    pub(crate) active_server_tools: ActiveServerTools,
    pub(crate) server_tool_observed: bool,
    pub(crate) output_chunks: u32,
    pub(crate) visible_chunks: u32,
    pub(crate) terminal: crate::finish::StreamTerminal,
    pub(super) anthropic_blocks: BTreeMap<usize, AnthropicBlockAcc>,
    pub(super) openai_calls_by_slot: BTreeMap<CallSlotKey, OpenAiToolAcc>,
    pub(super) chat_calls_by_index: BTreeMap<usize, OpenAiToolAcc>,
    pub(super) chat_wire_to_slot: BTreeMap<usize, usize>,
    pub(crate) gemini_calls_by_slot: BTreeMap<CallSlotKey, OpenAiToolAcc>,
    pub(crate) gemini_classic_partial_call: Option<GeminiPartialCallAcc>,
    pub(crate) gemini_thought_buf: String,
    pub(crate) gemini_thought_sig: Option<String>,
    pub(crate) gemini_latest_thought_sig: Option<String>,
    /// The latest signature seen on a plain text part (classic `generateContent`).
    pub(crate) gemini_text_sig: Option<String>,
    /// One per picture part of a Gemini reply, empty when it carried no signature.
    pub(crate) gemini_picture_sigs: Vec<String>,
    /// Streamed Gemini text/thinking tracked to suppress duplicate terminal summary re-emission.
    pub(super) gemini_streamed_text: String,
    pub(super) gemini_streamed_thinking: String,
    /// `OpenRouter` `reasoning_details` fragments of this reply.
    pub(super) reasoning_details: crate::reasoning_details::DetailsAssembler,
    media: crate::media_wire::MediaCollector,
    raw_tool_call_ids: HashSet<String>,
    sanitized_tool_call_ids: HashSet<String>,
    pub(super) openai_streamed_calls: bool,
    pub(crate) gemini_streamed_calls: bool,
    pub(super) anthropic_message_delta_seen: bool,
    pub(super) anthropic_message_stop_seen: bool,
    pub(super) highest_sequence_number: Option<u64>,
    pub(super) seen_gemini_event_ids: HashSet<String>,
    pub(crate) last_semantic_phase: Option<crate::providers::idle_timeout::IdlePhase>,
    pub(crate) semantic_delta_count: u64,
    pub(crate) allowed_tool_names: Option<HashSet<String>>,
    pub(in crate::providers) grounding: crate::grounding::GroundingCollector,
}

impl StreamState {
    #[must_use]
    pub const fn outcome(&self) -> &StreamOutcome {
        &self.out
    }

    pub(crate) fn has_media(&self) -> bool {
        !self.out.media.is_empty() || self.media.has_items()
    }

    pub(crate) fn mark_server_tool_observed(&mut self) {
        self.server_tool_observed = true;
    }

    pub(crate) fn enter_server_tool(&mut self, key: impl Into<String>) {
        self.server_tool_observed = true;
        self.active_server_tools
            .enter(key.into(), self.first_token_at.is_some());
    }

    pub(crate) fn exit_server_tool(&mut self, key: &str) -> bool {
        let (removed, ms) = self.active_server_tools.exit(key);
        self.out.server_tool_pause_ms = self.out.server_tool_pause_ms.saturating_add(ms);
        removed
    }

    pub(crate) fn exit_server_tool_with_prefix(&mut self, prefix: &str) {
        let ms = self.active_server_tools.exit_first_with_prefix(prefix);
        self.out.server_tool_pause_ms = self.out.server_tool_pause_ms.saturating_add(ms);
    }

    pub(crate) fn clear_server_tools(&mut self) {
        let ms = self.active_server_tools.clear();
        self.out.server_tool_pause_ms = self.out.server_tool_pause_ms.saturating_add(ms);
    }

    #[must_use]
    pub(crate) fn has_active_server_tools(&self) -> bool {
        self.active_server_tools.is_active()
    }

    /// Returns `true` only when no user-visible output, thinking, client tool call, media,
    /// or provider-hosted server tool activity has occurred on this stream.
    #[must_use]
    pub(crate) fn can_safely_retry(&self) -> bool {
        self.out.full_text.is_empty()
            && self.out.thinking_text.is_empty()
            && self.out.tool_calls.is_empty()
            && !self.has_media()
            && !self.has_active_server_tools()
            && self.out.server_tool_pause_ms == 0
            && !self.server_tool_observed
            && self.out.usage.web_searches == 0
            && self.out.usage.code_sessions == 0
    }

    #[cfg(test)]
    pub(crate) fn mark_output_token_at(&mut self, now: Instant) {
        self.mark_output_chunk_at(now, None, false, true);
    }

    pub(crate) fn mark_output_chunk_at(
        &mut self,
        now: Instant,
        chunk_text: Option<&str>,
        is_visible: bool,
        clear_server_tools: bool,
    ) {
        self.mark_output_chunk_inner(Some(now), chunk_text, is_visible, clear_server_tools);
    }

    fn mark_output_chunk_inner(
        &mut self,
        explicit_now: Option<Instant>,
        chunk_text: Option<&str>,
        is_visible: bool,
        clear_server_tools: bool,
    ) {
        if clear_server_tools {
            self.clear_server_tools();
        }
        self.semantic_delta_count = self.semantic_delta_count.saturating_add(1);
        self.last_semantic_phase = Some(if is_visible {
            crate::providers::idle_timeout::IdlePhase::InVisibleText
        } else {
            crate::providers::idle_timeout::IdlePhase::InThinking
        });
        self.output_chunks = self.output_chunks.saturating_add(1);
        let need_first_token = self.first_token_at.is_none();
        let need_first_visible = is_visible && self.first_visible_at.is_none();
        let now =
            explicit_now.or_else(|| (need_first_token || need_first_visible).then(Instant::now));
        if let Some(t) = now {
            if need_first_token {
                record_first_chunk(
                    &mut self.first_token_at,
                    &mut self.out.first_chunk_tokens,
                    &mut self.out.usage.first_token_ms,
                    self.started_at,
                    t,
                    chunk_text,
                );
            }
            if need_first_visible {
                record_first_chunk(
                    &mut self.first_visible_at,
                    &mut self.out.first_visible_chunk_tokens,
                    &mut self.out.usage.first_visible_ms,
                    self.started_at,
                    t,
                    chunk_text,
                );
            }
        }
        if let Some(t) = explicit_now {
            self.last_token_at = Some(t);
            if is_visible {
                self.last_visible_at = Some(t);
            }
        }
        if is_visible {
            self.visible_chunks = self.visible_chunks.saturating_add(1);
        }
    }

    pub(crate) fn mark_visible_token(&mut self, text: &str) {
        self.mark_output_chunk_inner(None, Some(text), true, true);
    }

    pub(crate) fn mark_tool_args_token(&mut self, text: &str) {
        self.mark_output_chunk_inner(None, Some(text), true, false);
    }

    fn mark_thinking_token(&mut self, text: &str) {
        self.mark_output_chunk_inner(None, Some(text), false, true);
    }

    pub(crate) fn finalize_timing_at(&mut self, end: Instant) {
        self.clear_server_tools();
        self.out.output_chunks = self.output_chunks;
        self.out.visible_chunks = self.visible_chunks;
        let span_ms = |a: Instant, b: Instant| {
            u64::try_from(b.saturating_duration_since(a).as_millis()).unwrap_or(u64::MAX)
        };
        if self.out.plain_json_response {
            (
                self.out.usage.first_token_ms,
                self.out.usage.first_visible_ms,
            ) = (0, 0);
            (self.out.decode_ms, self.out.visible_decode_ms) = (0, 0);
        } else {
            if let Some(a) = self.first_token_at {
                let b = self
                    .last_token_at
                    .or_else(|| (self.output_chunks > 1).then_some(end));
                if let Some(b) = b {
                    self.out.decode_ms = span_ms(a, b);
                }
            }
            if let Some(a) = self.first_visible_at {
                let b = self
                    .last_visible_at
                    .or_else(|| (self.visible_chunks > 1).then_some(end));
                if let Some(b) = b {
                    self.out.visible_decode_ms = span_ms(a, b);
                }
            }
        }
        if let Some(t0) = self.started_at {
            let min_wall = self
                .out
                .usage
                .first_token_ms
                .saturating_add(self.out.decode_ms);
            self.out.elapsed_ms = i64::try_from(span_ms(t0, end).max(min_wall)).unwrap_or(i64::MAX);
        }
    }

    pub(super) fn record_openai_seq(&mut self, seq: u64) -> bool {
        if self.highest_sequence_number.is_some_and(|hi| seq <= hi) {
            return true;
        }
        self.highest_sequence_number = Some(seq);
        self.out.last_sequence_number = Some(seq);
        false
    }
}

fn record_first_chunk(
    slot: &mut Option<Instant>,
    tokens: &mut u32,
    first_ms: &mut u64,
    started_at: Option<Instant>,
    now: Instant,
    chunk_text: Option<&str>,
) {
    if slot.is_some() {
        return;
    }
    *slot = Some(now);
    if let Some(txt) = chunk_text {
        *tokens = u32::try_from(crate::tokenizer::count_tokens(txt).max(1)).unwrap_or(u32::MAX);
    }
    if *first_ms == 0
        && let Some(t0) = started_at
    {
        *first_ms =
            u64::try_from(now.saturating_duration_since(t0).as_millis()).unwrap_or(u64::MAX);
    }
}

#[cfg(test)]
#[path = "../wire_stream_tests.rs"]
mod tests;
