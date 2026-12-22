//! Stateful SSE stream accumulator across all Big 3 + Custom dialects.
//!
//! Captures:
//! - Incremental visible text deltas (normalized to `\n`) and thinking deltas
//! - Exact cryptographic reasoning/thinking blocks (`OpenAI` `reasoning.encrypted_content`,
//!   Anthropic `thinking.signature` + `redacted_thinking.data`, Gemini `thoughtSignature`)
//! - Provider server response / interaction IDs (for opt-in stateful chaining & usage dedup)
//! - Streaming tool/function calls across all 4 dialects (`OpenAI` `function_call`, Anthropic
//!   `tool_use`, Gemini `functionCall`, `CustomOpenAi` `delta.tool_calls`)

use std::collections::BTreeMap;

use bistre_protocol::{DiagnosticKey, ProviderDialect, UsageMetrics};
use serde_json::Value;

use super::wire_stream_blocks::{first_non_empty_str, record_first_chunk};
use crate::replay_policy::{ContinuationSegment, ReasoningBlock, StoredToolCall, TurnOriginMeta};
use crate::sse::StreamingTextBuffer;
use crate::tool_call_ids::heal_and_dedup_tool_calls_filtered;
use crate::tools::sanitize_tool_call_id;

/// Completed SSE stream payload paired with thinking trace, cryptographic reasoning blocks,
/// parsed tool calls, cancellation flag, and exact usage.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Independent stream lifecycle and usage presence flags."
)]
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct StreamOutcome {
    pub full_text: String,
    pub thinking_text: String,
    pub thinking_duration_ms: i64,
    pub reasoning_blocks: Vec<ReasoningBlock>,
    pub tool_calls: Vec<StoredToolCall>,
    pub provider_response_id: Option<String>,
    pub cancelled: bool,
    /// The stream ended without the dialect's terminal event after partial output.
    pub interrupted: bool,
    pub usage: UsageMetrics,
    /// Non-fatal notices raised while dispatching (heals, key failover), as `(key, detail)`.
    pub notices: Vec<(DiagnosticKey, String)>,
    /// Web pages the reply used (search results and citations), parsed and bounded.
    pub grounding: Vec<crate::grounding::GroundingSource>,
    /// How the reply ended; `None` when no terminal frame said.
    pub finish: Option<crate::finish::FinishKind>,
    /// The provider's own words when it ended the stream with an error, bounded.
    pub error_reason: Option<String>,
    /// Images and audio the reply carried (`media_wire`), bounded.
    pub(crate) media: Vec<crate::media_wire::GeneratedMedia>,
    /// Total request wall duration from dispatch start to stream completion (ms).
    pub elapsed_ms: i64,
    /// Active decode window from first emitted output delta to last emitted output delta (ms).
    pub decode_ms: u64,
    /// Active decode window from first visible text/tool-args delta to last visible delta (ms).
    pub visible_decode_ms: u64,
    /// Duration paused inside server-side tool execution (excluded from active decode ms).
    pub server_tool_pause_ms: u64,
    /// Number of non-empty output deltas observed (thinking, visible text, or tool call).
    pub output_chunks: u32,
    /// Number of non-empty visible text or tool-argument deltas observed.
    pub visible_chunks: u32,
    /// BPE tokens carried in the very first output delta (subtracted from `decode_tokens`).
    pub first_chunk_tokens: u32,
    /// BPE tokens carried in the very first visible delta.
    pub first_visible_chunk_tokens: u32,
    /// True when the provider delivered a terminal/final usage block (distinguishes Anthropic
    /// `message_start` `output_tokens: 1` stubs from completed `message_delta` totals).
    pub final_usage_seen: bool,
    /// True when the response arrived as a single non-streaming JSON body (not chunked SSE).
    pub plain_json_response: bool,
    /// Opaque Gemini continuation token emitted when a foreground hop hits `CONTINUATION`.
    pub continuation_token: Option<String>,
    /// Latest Gemini Interactions SSE event id (for `background: true` stream resume).
    pub last_event_id: Option<String>,
    /// Latest `OpenAI` Responses SSE sequence number (for `background: true` stream resume).
    pub last_sequence_number: Option<u64>,
    /// All applied HTTP 400 heal codes (including silent normalizations) for capability caching.
    pub applied_heals: Vec<String>,
    /// Per-hop raw pre-stitched segments for lossless stateless continuation replay.
    pub continuation_segments: Vec<ContinuationSegment>,
    /// Provenance bound directly to this outcome (populated only when output arrives).
    pub origin: Option<TurnOriginMeta>,
    /// Whether server-side state storage was enabled for the latest hop of this outcome.
    pub store_enabled: bool,
    /// True when at least one unclosed or malformed tool-call accumulator was dropped.
    pub dropped_incomplete_tool_calls: bool,
    /// True once HTTP 200 headers arrived (request accepted and billable by the provider).
    pub dispatched: bool,
    /// True when a `background: true` server job was last reported `in_progress` or `queued`.
    pub background_in_progress: bool,
}

/// Ordered accumulator key ensuring numeric indices sort numerically (`0 < 1 < 2 < 10`) rather
/// than lexicographically (`"#10" < "#2"`).
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) enum CallSlotKey {
    Index(usize),
    Id(String),
}

#[derive(Debug, Default)]
pub(super) struct AnthropicBlockAcc {
    pub(super) kind: String,
    pub(super) text: String,
    pub(super) signature: String,
    pub(super) redacted_data: String,
    pub(super) tool_id: String,
    pub(super) tool_name: String,
    pub(super) tool_json: String,
}

#[derive(Debug, Default)]
pub(crate) struct OpenAiToolAcc {
    pub(crate) call_id: String,
    pub(crate) name: String,
    pub(crate) arguments: String,
    pub(crate) thought_signature: Option<String>,
}

/// Mutable accumulator for one streamed reply across all 4 dialects.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Independent per-dialect streaming and protocol ordering flags."
)]
#[derive(Debug, Default)]
pub struct StreamState {
    pub(crate) out: StreamOutcome,
    pub(crate) text_norm: StreamingTextBuffer,
    pub(crate) started_at: Option<std::time::Instant>,
    pub(crate) first_token_at: Option<std::time::Instant>,
    pub(crate) last_token_at: Option<std::time::Instant>,
    pub(crate) first_visible_at: Option<std::time::Instant>,
    pub(crate) last_visible_at: Option<std::time::Instant>,
    pub(crate) server_tool_pause_started: Option<std::time::Instant>,
    pub(crate) server_tool_active: bool,
    pub(crate) output_chunks: u32,
    pub(crate) visible_chunks: u32,
    pub(crate) thinking_started: Option<std::time::Instant>,
    pub(crate) terminal: crate::finish::StreamTerminal,
    pub(super) anthropic_blocks: BTreeMap<usize, AnthropicBlockAcc>,
    openai_calls_by_slot: BTreeMap<CallSlotKey, OpenAiToolAcc>,
    chat_calls_by_index: BTreeMap<usize, OpenAiToolAcc>,
    chat_wire_to_slot: BTreeMap<usize, usize>,
    pub(crate) gemini_calls_by_slot: BTreeMap<CallSlotKey, OpenAiToolAcc>,
    pub(crate) gemini_classic_partial_call: Option<OpenAiToolAcc>,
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
    reasoning_details: crate::reasoning_details::DetailsAssembler,
    media: crate::media_wire::MediaCollector,
    raw_tool_call_ids: std::collections::HashSet<String>,
    openai_streamed_calls: bool,
    pub(crate) gemini_streamed_calls: bool,
    pub(super) anthropic_message_delta_seen: bool,
    pub(super) anthropic_message_stop_seen: bool,
    pub(crate) is_resumed_stream: bool,
    pub(super) highest_sequence_number: Option<u64>,
    pub(super) seen_gemini_event_ids: std::collections::HashSet<String>,
    pub(crate) last_semantic_phase: Option<crate::providers::idle_timeout::IdlePhase>,
    pub(crate) semantic_delta_count: u64,
    pub(crate) allowed_tool_names: Option<std::collections::HashSet<String>>,
    grounding: crate::grounding::GroundingCollector,
}

impl StreamState {
    pub(crate) fn pause_server_tool(&mut self) {
        self.server_tool_active = true;
        if self.first_token_at.is_some() && self.server_tool_pause_started.is_none() {
            self.server_tool_pause_started = Some(std::time::Instant::now());
        }
    }

    pub(crate) fn resume_server_tool(&mut self) {
        self.server_tool_active = false;
        if let Some(started) = self.server_tool_pause_started.take() {
            let ms = u64::try_from(started.elapsed().as_millis()).unwrap_or(0);
            self.out.server_tool_pause_ms = self.out.server_tool_pause_ms.saturating_add(ms);
        }
    }

    #[cfg(test)]
    pub(crate) fn mark_output_token_at(&mut self, now: std::time::Instant) {
        self.mark_output_chunk_at(now, None, false);
    }

    pub(crate) fn mark_output_chunk_at(
        &mut self,
        now: std::time::Instant,
        chunk_text: Option<&str>,
        is_visible: bool,
    ) {
        self.resume_server_tool();
        self.semantic_delta_count = self.semantic_delta_count.saturating_add(1);
        self.last_semantic_phase = Some(if is_visible {
            crate::providers::idle_timeout::IdlePhase::InVisibleText
        } else {
            crate::providers::idle_timeout::IdlePhase::InThinking
        });
        self.output_chunks = self.output_chunks.saturating_add(1);
        record_first_chunk(
            &mut self.first_token_at,
            &mut self.out.first_chunk_tokens,
            &mut self.out.usage.first_token_ms,
            self.started_at,
            now,
            chunk_text,
        );
        self.last_token_at = Some(now);
        if is_visible {
            self.visible_chunks = self.visible_chunks.saturating_add(1);
            record_first_chunk(
                &mut self.first_visible_at,
                &mut self.out.first_visible_chunk_tokens,
                &mut self.out.usage.first_visible_ms,
                self.started_at,
                now,
                chunk_text,
            );
            self.last_visible_at = Some(now);
        }
    }

    pub(crate) fn mark_visible_token(&mut self, text: &str) {
        self.mark_output_chunk_at(std::time::Instant::now(), Some(text), true);
    }

    pub(super) fn mark_thinking_token(&mut self, text: &str) {
        self.mark_output_chunk_at(std::time::Instant::now(), Some(text), false);
    }

    pub(crate) fn finalize_timing_at(&mut self, end: std::time::Instant) {
        self.resume_server_tool();
        self.out.output_chunks = self.output_chunks;
        self.out.visible_chunks = self.visible_chunks;
        if self.out.plain_json_response {
            self.out.usage.first_token_ms = 0;
            self.out.usage.first_visible_ms = 0;
            self.out.decode_ms = 0;
            self.out.visible_decode_ms = 0;
        } else {
            if let (Some(first), Some(last)) = (self.first_token_at, self.last_token_at) {
                self.out.decode_ms =
                    u64::try_from(last.saturating_duration_since(first).as_millis())
                        .unwrap_or(u64::MAX);
            }
            if let (Some(first), Some(last)) = (self.first_visible_at, self.last_visible_at) {
                self.out.visible_decode_ms =
                    u64::try_from(last.saturating_duration_since(first).as_millis())
                        .unwrap_or(u64::MAX);
            }
        }
        if let Some(t0) = self.started_at {
            let wall_ms =
                u64::try_from(end.saturating_duration_since(t0).as_millis()).unwrap_or(u64::MAX);
            let min_wall = self
                .out
                .usage
                .first_token_ms
                .saturating_add(self.out.decode_ms);
            self.out.elapsed_ms = i64::try_from(wall_ms.max(min_wall)).unwrap_or(i64::MAX);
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

    pub(super) fn record_gemini_event_id(&mut self, ev_id: &str) -> bool {
        if self.seen_gemini_event_ids.contains(ev_id) {
            return true;
        }
        if self.seen_gemini_event_ids.len() < 8_192 {
            self.seen_gemini_event_ids.insert(ev_id.to_owned());
        }
        self.out.last_event_id = Some(ev_id.to_owned());
        false
    }

    fn is_duplicate_stream_event(&mut self, dialect: ProviderDialect, val: &Value) -> bool {
        match dialect {
            ProviderDialect::OpenAi => val
                .get("sequence_number")
                .and_then(Value::as_u64)
                .is_some_and(|seq| self.record_openai_seq(seq)),
            ProviderDialect::GoogleGemini => val
                .get("event_type")
                .and_then(|_| val.get("event_id").or_else(|| val.get("id")))
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .is_some_and(|ev_id| self.record_gemini_event_id(ev_id)),
            ProviderDialect::Anthropic | ProviderDialect::CustomOpenAi => false,
        }
    }

    pub fn handle_frame<F, T>(
        &mut self,
        dialect: ProviderDialect,
        frame: &crate::sse::SseFrame,
        on_delta: &mut F,
        on_thinking: &mut T,
    ) where
        F: FnMut(&str) + Send,
        T: FnMut(&str) + Send,
    {
        self.handle_payload_with_event(
            dialect,
            frame.event.as_deref(),
            &frame.data,
            on_delta,
            on_thinking,
        );
    }

    pub fn handle_payload<F, T>(
        &mut self,
        dialect: ProviderDialect,
        payload: &str,
        on_delta: &mut F,
        on_thinking: &mut T,
    ) where
        F: FnMut(&str) + Send,
        T: FnMut(&str) + Send,
    {
        self.handle_payload_with_event(dialect, None, payload, on_delta, on_thinking);
    }

    fn handle_payload_with_event<F, T>(
        &mut self,
        dialect: ProviderDialect,
        sse_event: Option<&str>,
        payload: &str,
        on_delta: &mut F,
        on_thinking: &mut T,
    ) where
        F: FnMut(&str) + Send,
        T: FnMut(&str) + Send,
    {
        if payload.trim() == "[DONE]" {
            self.terminal.mark_hard();
            return;
        }
        let is_sse_error = sse_event.is_some_and(|e| e.eq_ignore_ascii_case("error"));
        if !is_sse_error
            && !self.is_resumed_stream
            && self.try_handle_fast_delta(dialect, payload, on_delta, on_thinking)
        {
            return;
        }
        // Each structural/terminal frame is parsed once; every reader below works on this value.
        let Ok(val) = serde_json::from_str::<Value>(payload) else {
            if is_sse_error {
                let clean = crate::finish::sanitize_reason(payload);
                self.out.error_reason = (!clean.is_empty()).then_some(clean);
                self.terminal.mark_soft();
                if !matches!(
                    self.out.finish,
                    Some(crate::finish::FinishKind::Error { .. })
                ) {
                    self.out.finish = Some(crate::finish::error_from_raw_text(payload));
                }
            }
            return;
        };
        if self.is_duplicate_stream_event(dialect, &val) {
            return;
        }
        if crate::wire_parse::is_terminal_frame(dialect, &val) {
            self.terminal.mark_soft();
        }
        if crate::wire_parse::is_hard_terminal_frame(dialect, &val) {
            self.terminal.mark_hard();
        }
        crate::wire_parse::merge_usage_of_frame(dialect, &val, &mut self.out.usage);
        self.capture_structured_frame(dialect, &val);
        self.grounding.absorb_frame(&val);
        if let Some(finish) = crate::finish::finish_of_frame_with_event(dialect, sse_event, &val) {
            if matches!(finish, crate::finish::FinishKind::Error { .. }) {
                self.out.error_reason = crate::finish::provider_reason(payload);
                self.terminal.mark_soft();
            }
            if !matches!(
                self.out.finish,
                Some(crate::finish::FinishKind::Error { .. })
            ) {
                self.out.finish = Some(finish);
            }
        }
        let is_gem_summary = dialect == ProviderDialect::GoogleGemini
            && crate::wire_parse::is_gemini_interaction_summary_frame(&val);
        if let Some(thought) = crate::wire_parse::thinking_delta_of_frame(dialect, &val)
            && !thought.is_empty()
        {
            let emit_thought = if dialect == ProviderDialect::GoogleGemini {
                dedup_gemini_summary(&mut self.gemini_streamed_thinking, thought, is_gem_summary)
            } else {
                Some(thought)
            };
            if let Some(t) = emit_thought {
                self.emit_thinking_delta(&t, on_thinking);
            }
        }
        // A spoken reply's transcript is its text.
        let spoken = self.media.absorb(dialect, &val);
        let text_delta = crate::wire_parse::delta_of_frame(dialect, &val).and_then(|d| {
            if dialect == ProviderDialect::GoogleGemini {
                dedup_gemini_summary(&mut self.gemini_streamed_text, d, is_gem_summary)
            } else {
                Some(d)
            }
        });
        for delta in [text_delta, spoken].into_iter().flatten() {
            self.emit_visible_delta(&delta, on_delta);
        }
    }

    /// Finalizes buffered blocks at stream end, dropping unclosed in-flight tool accumulators
    /// and running self-healing dedup.
    ///
    /// Chat Completions (`CustomOpenAi` / Chat fallback) does not emit per-call completion frames
    /// (`output_item.done` / `content_block_stop`), so `chat_calls_by_index` promotes ONLY on a
    /// clean terminal finish with valid JSON arguments; interrupted streams drop partial calls.
    pub fn finalize(&mut self, dialect: ProviderDialect) {
        self.out
            .grounding
            .extend(core::mem::take(&mut self.grounding).into_sources());
        if dialect == ProviderDialect::Anthropic
            && self.anthropic_message_stop_seen
            && !self.anthropic_message_delta_seen
            && !self.out.plain_json_response
            && !self.out.cancelled
            && !matches!(
                self.out.finish,
                Some(crate::finish::FinishKind::Error { .. })
            )
            && (!self.out.full_text.is_empty()
                || !self.out.thinking_text.is_empty()
                || !self.out.tool_calls.is_empty())
        {
            self.out.interrupted = true;
        }
        self.finalize_pending_blocks_and_tools();
        self.finalize_media_and_reasoning();
        self.finalize_xml_and_dedup_tools(dialect);
        self.finalize_timing_at(std::time::Instant::now());
    }

    fn finalize_pending_blocks_and_tools(&mut self) {
        let pending_anth = core::mem::take(&mut self.anthropic_blocks);
        for (_, blk) in pending_anth {
            if blk.kind == "server_tool_use" {
                self.resume_server_tool();
            }
            if blk.kind == "tool_use" {
                let can_finalize = !self.out.interrupted
                    && !blk.tool_name.trim().is_empty()
                    && (!blk.tool_json.trim().is_empty()
                        || self.terminal.is_seen()
                        || self.out.finish == Some(crate::finish::FinishKind::ToolUse));
                if can_finalize {
                    self.commit_anthropic_block(blk);
                } else {
                    self.out.dropped_incomplete_tool_calls = true;
                }
            } else {
                self.commit_anthropic_block(blk);
            }
        }
        self.flush_gemini_thought_block();
        if let Some(signature) = self.gemini_text_sig.take() {
            self.out
                .reasoning_blocks
                .push(ReasoningBlock::GeminiTextSignature { signature });
        }
        let signatures = core::mem::take(&mut self.gemini_picture_sigs);
        if !signatures.is_empty() {
            self.out
                .reasoning_blocks
                .push(ReasoningBlock::GeminiPictureSignatures { signatures });
        }
        if !self.openai_calls_by_slot.is_empty() {
            self.openai_calls_by_slot.clear();
            self.out.dropped_incomplete_tool_calls = true;
        }
        if !self.gemini_calls_by_slot.is_empty() || self.gemini_classic_partial_call.is_some() {
            self.gemini_calls_by_slot.clear();
            self.gemini_classic_partial_call = None;
            self.out.dropped_incomplete_tool_calls = true;
        }
        let chat_items = core::mem::take(&mut self.chat_calls_by_index);
        let chat_clean = !self.out.interrupted
            && (self.out.finish == Some(crate::finish::FinishKind::ToolUse)
                || self.terminal.is_seen()
                || self.out.plain_json_response);
        for (_, acc) in chat_items {
            if chat_clean && !acc.name.trim().is_empty() {
                self.push_validated_tool_call(acc.call_id, acc.name, &acc.arguments, None, false);
            } else {
                self.out.dropped_incomplete_tool_calls = true;
            }
        }
    }

    fn finalize_media_and_reasoning(&mut self) {
        let media = core::mem::take(&mut self.media);
        if media.dropped {
            tracing::warn!(
                max_items = crate::media_wire::MAX_MEDIA_ITEMS,
                max_bytes = crate::media_wire::MAX_MEDIA_BYTES,
                "reply media over the bound left out"
            );
        }
        self.out.media.extend(media.finish());
        let details = core::mem::take(&mut self.reasoning_details).finish();
        if !details.is_empty() {
            self.out
                .reasoning_blocks
                .push(ReasoningBlock::OpenRouterDetails { details });
        }
        if self.out.reasoning_blocks.is_empty() && !self.out.thinking_text.trim().is_empty() {
            self.out
                .reasoning_blocks
                .push(ReasoningBlock::PlainReasoning {
                    text: self.out.thinking_text.clone(),
                });
        }
    }

    fn finalize_xml_and_dedup_tools(&mut self, dialect: ProviderDialect) {
        if self.out.tool_calls.is_empty()
            && dialect == ProviderDialect::CustomOpenAi
            && (self.out.full_text.contains("<tool_call>")
                || self.out.full_text.contains("<function_call>"))
        {
            let (healed, cleaned_text) = heal_and_dedup_tool_calls_filtered(
                Vec::new(),
                &self.out.full_text,
                self.allowed_tool_names.as_ref(),
            );
            if !healed.is_empty() {
                self.out.full_text = cleaned_text;
                for call in healed {
                    self.out.tool_calls.push(StoredToolCall {
                        call_id: call.id,
                        name: call.name,
                        arguments_json: call.arguments.to_string(),
                        thought_signature: None,
                    });
                }
            }
        }
        let mut seen_ids = std::collections::HashSet::new();
        for (idx, call) in self.out.tool_calls.iter_mut().enumerate() {
            call.call_id = sanitize_tool_call_id(&call.call_id, &mut seen_ids, idx);
        }
        let mut seen_pairs = std::collections::HashSet::new();
        self.out
            .tool_calls
            .retain(|c| seen_pairs.insert((c.call_id.clone(), c.name.clone())));
    }

    fn capture_structured_frame(&mut self, dialect: ProviderDialect, val: &Value) {
        match dialect {
            ProviderDialect::OpenAi => self.capture_openai(val),
            ProviderDialect::Anthropic => self.capture_anthropic(val),
            ProviderDialect::GoogleGemini => self.capture_gemini(val),
            ProviderDialect::CustomOpenAi => self.capture_chat_tool_deltas(val),
        }
    }

    fn capture_openai(&mut self, val: &Value) {
        let kind = val.get("type").and_then(Value::as_str).unwrap_or("");
        if let Some(status) = val
            .pointer("/response/status")
            .or_else(|| val.get("status"))
            .and_then(Value::as_str)
        {
            self.out.background_in_progress = matches!(status, "in_progress" | "queued");
        }
        // Accept any non-empty Responses id (not only `resp_`), supporting xAI and compatible gateways.
        if let Some(id) = val
            .pointer("/response/id")
            .or_else(|| {
                val.get("id").filter(|_| {
                    val.get("object").and_then(Value::as_str) == Some("response")
                        || kind.starts_with("response.")
                })
            })
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
        {
            self.out.provider_response_id = Some(id.to_owned());
        }
        match kind {
            "response.output_item.added" => {
                if let Some(item) = val.get("item") {
                    match item.get("type").and_then(Value::as_str) {
                        Some("function_call") => {
                            let key = openai_call_key(val, Some(item));
                            let entry = self.openai_calls_by_slot.entry(key).or_default();
                            if let Some(cid) = item.get("call_id").and_then(Value::as_str) {
                                cid.clone_into(&mut entry.call_id);
                            }
                            if let Some(name) = item.get("name").and_then(Value::as_str) {
                                name.clone_into(&mut entry.name);
                            }
                            if let Some(args) = item.get("arguments").and_then(Value::as_str)
                                && !args.is_empty()
                            {
                                args.clone_into(&mut entry.arguments);
                            }
                        }
                        Some("web_search_call" | "code_interpreter_call") => {
                            self.pause_server_tool();
                        }
                        _ => {}
                    }
                }
            }
            "response.function_call_arguments.delta" => {
                let key = openai_call_key(val, None);
                if let Some(delta) = val.get("delta").and_then(Value::as_str) {
                    if !delta.is_empty() {
                        self.mark_visible_token(delta);
                    }
                    self.openai_calls_by_slot
                        .entry(key)
                        .or_default()
                        .arguments
                        .push_str(delta);
                }
            }
            "response.function_call_arguments.done" => {
                let key = openai_call_key(val, None);
                if let Some(args) = val.get("arguments").and_then(Value::as_str)
                    && !args.is_empty()
                {
                    args.clone_into(
                        &mut self.openai_calls_by_slot.entry(key).or_default().arguments,
                    );
                }
            }
            "response.output_item.done" => {
                if let Some(item) = val.get("item") {
                    if matches!(
                        item.get("type").and_then(Value::as_str),
                        Some("web_search_call" | "code_interpreter_call")
                    ) {
                        self.resume_server_tool();
                    }
                    let removed =
                        if item.get("type").and_then(Value::as_str) == Some("function_call") {
                            self.openai_streamed_calls = true;
                            self.openai_calls_by_slot
                                .remove(&openai_call_key(val, Some(item)))
                        } else {
                            None
                        };
                    self.capture_openai_output_item(item, removed.as_ref(), false);
                }
            }
            "response.completed" => {
                self.out.final_usage_seen = true;
                self.out.background_in_progress = false;
                if let Some(outputs) = val.pointer("/response/output").and_then(Value::as_array) {
                    for item in outputs {
                        self.capture_openai_output_item(item, None, true);
                    }
                }
                let pending = core::mem::take(&mut self.openai_calls_by_slot);
                for (_, acc) in pending {
                    if acc.name.trim().is_empty() {
                        self.out.dropped_incomplete_tool_calls = true;
                    } else if let Some(valid) = validate_and_normalize_tool_args(&acc.arguments) {
                        self.push_tool_call_ex(acc.call_id, acc.name, valid, None, false);
                    } else if serde_json::from_str::<Value>(acc.arguments.trim()).is_ok() {
                        self.out.dropped_incomplete_tool_calls = true;
                    } else {
                        self.push_tool_call_ex(acc.call_id, acc.name, acc.arguments, None, false);
                    }
                }
            }
            _ => {
                if let Some(outputs) = val.get("output").and_then(Value::as_array) {
                    self.out.plain_json_response = true;
                    self.out.final_usage_seen = true;
                    for item in outputs {
                        self.capture_openai_output_item(item, None, false);
                    }
                }
                self.capture_chat_tool_deltas(val);
            }
        }
    }

    fn capture_openai_reasoning_item(&mut self, item: &Value) {
        let Some(enc) = item
            .get("encrypted_content")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
        else {
            return;
        };
        let id = item.get("id").and_then(Value::as_str).unwrap_or("");
        if self.out.reasoning_blocks.iter().any(|b| {
            matches!(b, ReasoningBlock::OpenAiReasoning { id: existing, encrypted_content, .. }
                if (!id.is_empty() && existing == id) || encrypted_content == enc)
        }) {
            return;
        }
        let summary = item
            .get("summary")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        self.out
            .reasoning_blocks
            .push(ReasoningBlock::OpenAiReasoning {
                id: id.to_owned(),
                summary,
                encrypted_content: enc.to_owned(),
            });
    }

    fn capture_openai_output_item(
        &mut self,
        item: &Value,
        streamed_acc: Option<&OpenAiToolAcc>,
        from_completed: bool,
    ) {
        match item.get("type").and_then(Value::as_str) {
            Some("reasoning") => self.capture_openai_reasoning_item(item),
            Some("function_call") => {
                if let Some(status) = item.get("status").and_then(Value::as_str)
                    && status != "completed"
                {
                    self.out.dropped_incomplete_tool_calls = true;
                    return;
                }
                let call_id = first_non_empty_str(item, &["call_id", "id"])
                    .or_else(|| {
                        streamed_acc
                            .map(|a| a.call_id.as_str())
                            .filter(|s| !s.is_empty())
                    })
                    .unwrap_or_default()
                    .to_owned();
                if from_completed && call_id.is_empty() && self.openai_streamed_calls {
                    return;
                }
                let name = first_non_empty_str(item, &["name"])
                    .or_else(|| {
                        streamed_acc
                            .map(|a| a.name.as_str())
                            .filter(|s| !s.is_empty())
                    })
                    .unwrap_or_default()
                    .to_owned();
                let raw_arguments = item
                    .get("arguments")
                    .and_then(Value::as_str)
                    .filter(|s| !s.trim().is_empty())
                    .or_else(|| {
                        streamed_acc
                            .map(|a| a.arguments.as_str())
                            .filter(|s| !s.trim().is_empty())
                    })
                    .unwrap_or_default();
                if !call_id.is_empty() {
                    self.openai_calls_by_slot
                        .retain(|_, acc| acc.call_id != call_id);
                }
                if name.trim().is_empty() {
                    self.out.dropped_incomplete_tool_calls = true;
                    return;
                }
                self.push_validated_tool_call(call_id, name, raw_arguments, None, from_completed);
            }
            _ => {}
        }
    }

    fn capture_chat_tool_deltas(&mut self, val: &Value) {
        if val.get("usage").is_some() {
            self.out.final_usage_seen = true;
        }
        let Some(choice) = val.pointer("/choices/0") else {
            return;
        };
        if choice.get("message").is_some() && choice.get("delta").is_none() {
            self.out.plain_json_response = true;
        }
        if let Some(details) = choice
            .pointer("/delta/reasoning_details")
            .or_else(|| choice.pointer("/message/reasoning_details"))
            .and_then(Value::as_array)
        {
            for fragment in details {
                self.reasoning_details.push(fragment);
            }
        }
        if let Some(calls) = choice
            .pointer("/delta/tool_calls")
            .or_else(|| choice.pointer("/message/tool_calls"))
            .and_then(Value::as_array)
        {
            for (fallback_idx, call) in calls.iter().enumerate() {
                if let Some(args) = call.pointer("/function/arguments").and_then(Value::as_str)
                    && !args.is_empty()
                {
                    self.mark_visible_token(args);
                } else if call
                    .pointer("/function/name")
                    .and_then(Value::as_str)
                    .is_some()
                {
                    self.mark_output_chunk_at(std::time::Instant::now(), None, true);
                }
                let wire_idx = json_index(call, fallback_idx);
                let incoming_id = call
                    .get("id")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty());
                let incoming_name = call
                    .pointer("/function/name")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty());
                let slot = self.resolve_chat_tool_slot(wire_idx, incoming_id, incoming_name);
                let entry = self.chat_calls_by_index.entry(slot).or_default();
                if let Some(id) = incoming_id {
                    id.clone_into(&mut entry.call_id);
                }
                if let Some(name) = incoming_name {
                    if entry.name.is_empty() {
                        name.clone_into(&mut entry.name);
                    } else if name != entry.name {
                        entry.name.push_str(name);
                    }
                }
                if let Some(args) = call.pointer("/function/arguments").and_then(Value::as_str) {
                    entry.arguments.push_str(args);
                }
            }
        }
    }

    fn resolve_chat_tool_slot(
        &mut self,
        wire_idx: usize,
        incoming_id: Option<&str>,
        incoming_name: Option<&str>,
    ) -> usize {
        if let Some(&slot) = self.chat_wire_to_slot.get(&wire_idx) {
            let starts_new = self.chat_calls_by_index.get(&slot).is_some_and(|entry| {
                if let Some(id) = incoming_id {
                    !entry.call_id.is_empty() && entry.call_id != id
                } else {
                    incoming_name.is_some()
                        && !entry.name.is_empty()
                        && serde_json::from_str::<Value>(entry.arguments.trim())
                            .is_ok_and(|v| v.is_object())
                }
            });
            if !starts_new {
                return slot;
            }
            let next = self
                .chat_calls_by_index
                .keys()
                .next_back()
                .map_or(0, |k| k.saturating_add(1));
            self.chat_wire_to_slot.insert(wire_idx, next);
            return next;
        }
        let slot = if self.chat_calls_by_index.contains_key(&wire_idx) {
            self.chat_calls_by_index
                .keys()
                .next_back()
                .map_or(0, |k| k.saturating_add(1))
        } else {
            wire_idx
        };
        self.chat_wire_to_slot.insert(wire_idx, slot);
        slot
    }

    #[doc(hidden)]
    #[must_use]
    pub fn full_text(&self) -> &str {
        &self.out.full_text
    }

    #[doc(hidden)]
    #[must_use]
    pub fn thinking_text(&self) -> &str {
        &self.out.thinking_text
    }

    #[doc(hidden)]
    #[must_use]
    pub fn tool_calls(&self) -> &[StoredToolCall] {
        &self.out.tool_calls
    }

    #[doc(hidden)]
    #[must_use]
    pub fn reasoning_blocks(&self) -> &[ReasoningBlock] {
        &self.out.reasoning_blocks
    }

    #[doc(hidden)]
    #[must_use]
    pub const fn is_terminal(&self) -> bool {
        self.terminal.is_seen()
    }

    #[doc(hidden)]
    #[must_use]
    pub const fn dropped_incomplete_tool_calls(&self) -> bool {
        self.out.dropped_incomplete_tool_calls
    }

    #[doc(hidden)]
    #[must_use]
    pub fn finish_error(&self) -> Option<(bool, &str)> {
        match &self.out.finish {
            Some(crate::finish::FinishKind::Error { retryable, code }) => {
                Some((*retryable, code.as_str()))
            }
            _ => None,
        }
    }

    /// Promotes a verified completed tool call into `self.out.tool_calls`.
    /// When `is_summary_replay` is `true` (e.g. `response.completed` / `interaction.completed`),
    /// an already-seen `call_id` is deduplicated; when `false` (distinct parallel streamed slots),
    /// colliding IDs synthesize a unique call ID rather than silently dropping the parallel call.
    #[expect(
        clippy::needless_pass_by_value,
        reason = "All callers already own call_id Strings extracted from SSE JSON frames."
    )]
    pub(crate) fn push_tool_call_ex(
        &mut self,
        call_id: String,
        name: String,
        arguments_json: String,
        thought_signature: Option<String>,
        is_summary_replay: bool,
    ) {
        if name.trim().is_empty() {
            return;
        }
        if !call_id.is_empty() {
            let inserted = self.raw_tool_call_ids.insert(call_id.clone());
            if !inserted && is_summary_replay {
                return;
            }
        }
        let idx = self.out.tool_calls.len();
        let mut seen: std::collections::HashSet<String> = self
            .out
            .tool_calls
            .iter()
            .map(|c| c.call_id.clone())
            .collect();
        let clean_id = sanitize_tool_call_id(&call_id, &mut seen, idx);
        let args = if arguments_json.trim().is_empty() {
            "{}".to_owned()
        } else {
            arguments_json
        };
        self.out.tool_calls.push(StoredToolCall {
            call_id: clean_id,
            name,
            arguments_json: args,
            thought_signature,
        });
    }
}

pub(crate) fn validate_and_normalize_tool_args(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Some("{}".to_owned());
    }
    if let Ok(val) = serde_json::from_str::<Value>(trimmed) {
        return val.is_object().then(|| raw.to_owned());
    }
    super::wire_stream_blocks::repair_tool_json_object(trimmed)
}

fn dedup_gemini_summary(
    streamed: &mut String,
    incoming: String,
    is_summary: bool,
) -> Option<String> {
    if !is_summary || streamed.is_empty() {
        streamed.push_str(&incoming);
        return Some(incoming);
    }
    if let Some(suffix) = incoming.strip_prefix(streamed.as_str()) {
        if suffix.is_empty() {
            return None;
        }
        streamed.push_str(suffix);
        return Some(suffix.to_owned());
    }
    None
}

pub(super) fn json_index(val: &Value, default: usize) -> usize {
    if let Some(v) = val.get("index").and_then(Value::as_u64)
        && let Ok(i) = usize::try_from(v)
    {
        i
    } else {
        default
    }
}

/// Ordered accumulator key of a streamed Responses function call: numeric `output_index` first,
/// else item/call ID, so parallel slots sort numerically (`0 < 1 < 2 < 10`).
fn openai_call_key(frame: &Value, item: Option<&Value>) -> CallSlotKey {
    if let Some(index) = frame.get("output_index").and_then(Value::as_u64)
        && let Ok(idx) = usize::try_from(index)
    {
        return CallSlotKey::Index(idx);
    }
    let id = item
        .and_then(|it| it.get("id").or_else(|| it.get("call_id")))
        .or_else(|| frame.get("item_id"))
        .and_then(Value::as_str)
        .unwrap_or("#?")
        .to_owned();
    CallSlotKey::Id(id)
}

#[cfg(test)]
#[path = "wire_stream_tests.rs"]
mod tests;
