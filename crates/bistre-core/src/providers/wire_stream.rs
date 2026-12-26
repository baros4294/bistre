//! Stateful SSE stream accumulator across all Big 3 + Custom dialects.
//!
//! Captures:
//! - Incremental visible text deltas (normalized to `\n`) and thinking deltas
//! - Exact cryptographic reasoning/thinking blocks (`OpenAI` `reasoning.encrypted_content`,
//!   Anthropic `thinking.signature` + `redacted_thinking.data`, Gemini `thoughtSignature`)
//! - Provider server response / interaction IDs (for opt-in stateful chaining & usage dedup)
//! - Streaming tool/function calls across all 4 dialects (`OpenAI` `function_call`, Anthropic
//!   `tool_use`, Gemini `functionCall`, `CustomOpenAi` `delta.tool_calls`)

use std::collections::{BTreeSet, HashSet};
use std::time::Instant;

use bistre_protocol::{DiagnosticKey, ProviderDialect, UsageMetrics};
use serde_json::Value;

use super::wire_stream_blocks::{first_non_empty_str, record_first_chunk};
use super::wire_stream_gemini::dedup_dialect_delta;
use crate::finish::FinishKind;
use crate::replay_policy::{ContinuationSegment, ReasoningBlock, StoredToolCall, TurnOriginMeta};
use crate::sse::StreamingTextBuffer;
use crate::tool_call_ids::sanitize_tool_calls_filtered;
use crate::tools::sanitize_tool_call_id;

/// Completed SSE stream payload paired with thinking trace, cryptographic reasoning blocks,
/// parsed tool calls, cancellation flag, and exact usage.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Independent stream lifecycle and usage presence flags."
)]
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct StreamOutcome {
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
    pub finish: Option<FinishKind>,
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

#[derive(Debug)]
pub(crate) struct SortedVecMap<K, V>(Vec<(K, V)>);

impl<K, V> Default for SortedVecMap<K, V> {
    fn default() -> Self {
        Self(Vec::new())
    }
}

impl<K: Ord, V> SortedVecMap<K, V> {
    pub(crate) fn is_empty(&self) -> bool {
        self.0.is_empty()
    }

    pub(crate) fn clear(&mut self) {
        self.0.clear();
    }

    pub(crate) fn contains_key(&self, key: &K) -> bool {
        self.0.binary_search_by(|(k, _)| k.cmp(key)).is_ok()
    }

    pub(crate) fn get(&self, key: &K) -> Option<&V> {
        let Ok(idx) = self.0.binary_search_by(|(k, _)| k.cmp(key)) else {
            return None;
        };
        self.0.get(idx).map(|(_, v)| v)
    }

    pub(crate) fn insert(&mut self, key: K, value: V) -> Option<V> {
        match self.0.binary_search_by(|(k, _)| k.cmp(&key)) {
            Ok(idx) => self
                .0
                .get_mut(idx)
                .map(|(_, v)| core::mem::replace(v, value)),
            Err(idx) => {
                self.0.insert(idx, (key, value));
                None
            }
        }
    }

    pub(crate) fn remove(&mut self, key: &K) -> Option<V> {
        let Ok(idx) = self.0.binary_search_by(|(k, _)| k.cmp(key)) else {
            return None;
        };
        Some(self.0.remove(idx).1)
    }

    pub(crate) fn entry_or_default(&mut self, key: K) -> &mut V
    where
        V: Default,
    {
        let idx = match self.0.binary_search_by(|(k, _)| k.cmp(&key)) {
            Ok(idx) => idx,
            Err(idx) => {
                self.0.insert(idx, (key, V::default()));
                idx
            }
        };
        // `idx` was just found or inserted above; `split_at_mut` avoids `indexing_slicing` and `unwrap`.
        let (_, tail) = self.0.split_at_mut(idx);
        let Some((_, val)) = tail.first_mut() else {
            unreachable!("idx was just verified in bounds")
        };
        val
    }

    pub(crate) fn iter(&self) -> std::slice::Iter<'_, (K, V)> {
        self.0.iter()
    }

    pub(crate) fn keys(&self) -> impl DoubleEndedIterator<Item = &K> {
        self.0.iter().map(|(k, _)| k)
    }

    pub(crate) fn retain(&mut self, mut f: impl FnMut(&K, &mut V) -> bool) {
        self.0.retain_mut(|(k, v)| f(k, v));
    }
}

impl<K, V> IntoIterator for SortedVecMap<K, V> {
    type Item = (K, V);
    type IntoIter = std::vec::IntoIter<(K, V)>;

    fn into_iter(self) -> Self::IntoIter {
        self.0.into_iter()
    }
}

/// `OpenAI` Responses output item types executed server-side by the provider.
pub(crate) const OPENAI_HOSTED_TOOL_TYPES: &[&str] = &[
    "web_search_call",
    "code_interpreter_call",
    "file_search_call",
    "image_generation_call",
    "mcp_call",
];

/// Returns `true` when an `OpenAI` Responses output item type represents a hosted server tool.
#[must_use]
pub(crate) fn is_openai_hosted_tool_type(item_type: &str) -> bool {
    OPENAI_HOSTED_TOOL_TYPES.contains(&item_type)
}

/// Keyed lifecycle ledger for in-flight provider-hosted server tools.
#[derive(Debug, Default)]
pub(crate) struct ActiveServerTools {
    active: BTreeSet<String>,
    pause_started: Option<Instant>,
}

impl ActiveServerTools {
    pub(crate) fn enter(&mut self, key: String, track_pause: bool) {
        self.active.insert(key);
        if track_pause && self.pause_started.is_none() {
            self.pause_started = Some(Instant::now());
        }
    }

    pub(crate) fn exit(&mut self, key: &str) -> (bool, u64) {
        let removed = self.active.remove(key);
        let ms = if self.active.is_empty() {
            self.take_pause_ms()
        } else {
            0
        };
        (removed, ms)
    }

    pub(crate) fn exit_first_with_prefix(&mut self, prefix: &str) -> u64 {
        let Some(matched) = self.active.iter().find(|k| k.starts_with(prefix)).cloned() else {
            return 0;
        };
        self.exit(&matched).1
    }

    pub(crate) fn clear(&mut self) -> u64 {
        self.active.clear();
        self.take_pause_ms()
    }

    #[must_use]
    pub(crate) fn is_active(&self) -> bool {
        !self.active.is_empty()
    }

    fn take_pause_ms(&mut self) -> u64 {
        self.pause_started
            .take()
            .map_or(0, |s| u64::try_from(s.elapsed().as_millis()).unwrap_or(0))
    }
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
    pub(crate) started_at: Option<Instant>,
    pub(crate) first_token_at: Option<Instant>,
    pub(crate) last_token_at: Option<Instant>,
    pub(crate) first_visible_at: Option<Instant>,
    pub(crate) last_visible_at: Option<Instant>,
    pub(crate) active_server_tools: ActiveServerTools,
    pub(crate) output_chunks: u32,
    pub(crate) visible_chunks: u32,
    pub(crate) terminal: crate::finish::StreamTerminal,
    pub(super) anthropic_blocks: SortedVecMap<usize, AnthropicBlockAcc>,
    openai_calls_by_slot: SortedVecMap<CallSlotKey, OpenAiToolAcc>,
    chat_calls_by_index: SortedVecMap<usize, OpenAiToolAcc>,
    chat_wire_to_slot: SortedVecMap<usize, usize>,
    pub(crate) gemini_calls_by_slot: SortedVecMap<CallSlotKey, OpenAiToolAcc>,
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
    raw_tool_call_ids: HashSet<String>,
    openai_streamed_calls: bool,
    pub(crate) gemini_streamed_calls: bool,
    pub(super) anthropic_message_delta_seen: bool,
    pub(super) anthropic_message_stop_seen: bool,
    pub(super) highest_sequence_number: Option<u64>,
    pub(super) seen_gemini_event_ids: HashSet<String>,
    pub(crate) last_semantic_phase: Option<crate::providers::idle_timeout::IdlePhase>,
    pub(crate) semantic_delta_count: u64,
    pub(crate) allowed_tool_names: Option<HashSet<String>>,
    grounding: crate::grounding::GroundingCollector,
}

impl StreamState {
    pub(crate) fn has_media(&self) -> bool {
        !self.out.media.is_empty() || self.media.has_items()
    }

    pub(crate) fn enter_server_tool(&mut self, key: impl Into<String>) {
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

    fn mark_output_chunk_hot(
        &mut self,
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
        if need_first_token || need_first_visible {
            let now = Instant::now();
            if need_first_token {
                record_first_chunk(
                    &mut self.first_token_at,
                    &mut self.out.first_chunk_tokens,
                    &mut self.out.usage.first_token_ms,
                    self.started_at,
                    now,
                    chunk_text,
                );
            }
            if need_first_visible {
                record_first_chunk(
                    &mut self.first_visible_at,
                    &mut self.out.first_visible_chunk_tokens,
                    &mut self.out.usage.first_visible_ms,
                    self.started_at,
                    now,
                    chunk_text,
                );
            }
        }
        if is_visible {
            self.visible_chunks = self.visible_chunks.saturating_add(1);
        }
    }

    pub(crate) fn mark_visible_token(&mut self, text: &str) {
        self.mark_output_chunk_hot(Some(text), true, true);
    }

    pub(crate) fn mark_tool_args_token(&mut self, text: &str) {
        self.mark_output_chunk_hot(Some(text), true, false);
    }

    pub(super) fn mark_thinking_token(&mut self, text: &str) {
        self.mark_output_chunk_hot(Some(text), false, true);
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
            _ => false,
        }
    }

    pub fn handle_frame<F: FnMut(&str) + Send, T: FnMut(&str) + Send>(
        &mut self,
        dialect: ProviderDialect,
        frame: &crate::sse::SseFrame,
        on_delta: &mut F,
        on_thinking: &mut T,
    ) {
        self.handle_payload_with_event(
            dialect,
            frame.event.as_deref(),
            &frame.data,
            on_delta,
            on_thinking,
        );
    }

    pub fn handle_payload<F: FnMut(&str) + Send, T: FnMut(&str) + Send>(
        &mut self,
        dialect: ProviderDialect,
        payload: &str,
        on_delta: &mut F,
        on_thinking: &mut T,
    ) {
        self.handle_payload_with_event(dialect, None, payload, on_delta, on_thinking);
    }

    fn set_finish(&mut self, finish: FinishKind) {
        if !matches!(self.out.finish, Some(FinishKind::Error { .. })) {
            self.out.finish = Some(finish);
        }
    }

    fn emit_thinking_delta<T: FnMut(&str)>(&mut self, thought: &str, on_thinking: &mut T) {
        if thought.is_empty() {
            return;
        }
        self.mark_thinking_token(thought);
        self.out.thinking_text.push_str(thought);
        on_thinking(thought);
    }

    fn emit_visible_delta<F: FnMut(&str)>(&mut self, delta: &str, on_delta: &mut F) {
        if delta.is_empty() {
            return;
        }
        let norm = self.text_norm.push(delta);
        if norm.is_empty() {
            return;
        }
        self.mark_visible_token(&norm);
        self.out.full_text.push_str(&norm);
        on_delta(&norm);
    }

    fn handle_payload_with_event<F: FnMut(&str) + Send, T: FnMut(&str) + Send>(
        &mut self,
        dialect: ProviderDialect,
        sse_event: Option<&str>,
        payload: &str,
        on_delta: &mut F,
        on_thinking: &mut T,
    ) {
        if payload.trim() == "[DONE]" {
            self.terminal.mark_hard();
            return;
        }
        let is_sse_error = sse_event.is_some_and(|e| e.eq_ignore_ascii_case("error"));
        if !is_sse_error
            && let Some(fast) = bistre_protocol::try_parse_fast_text_delta(dialect, payload)
        {
            if let Some(seq) = fast.openai_seq
                && self.record_openai_seq(seq)
            {
                return;
            }
            if let Some(ev_id) = fast.gemini_event_id
                && !ev_id.is_empty()
                && self.record_gemini_event_id(ev_id)
            {
                return;
            }
            match fast.kind {
                bistre_protocol::FastDeltaKind::Text => {
                    if dialect == ProviderDialect::GoogleGemini {
                        self.gemini_streamed_text.push_str(&fast.text);
                    }
                    self.emit_visible_delta(&fast.text, on_delta);
                }
                bistre_protocol::FastDeltaKind::Thinking => {
                    if dialect == ProviderDialect::CustomOpenAi
                        && crate::reasoning_details::is_placeholder(&fast.text)
                    {
                        return;
                    }
                    if let Some(idx) = fast.anthropic_block_index {
                        self.anthropic_blocks
                            .entry_or_default(idx)
                            .text
                            .push_str(&fast.text);
                    }
                    if dialect == ProviderDialect::GoogleGemini {
                        self.gemini_thought_buf.push_str(&fast.text);
                        self.gemini_streamed_thinking.push_str(&fast.text);
                    }
                    self.emit_thinking_delta(&fast.text, on_thinking);
                }
            }
            return;
        }
        let Ok(val) = serde_json::from_str::<Value>(payload) else {
            if is_sse_error {
                let redacted = crate::diag_log::redact_secrets(payload);
                let clean = crate::finish::sanitize_reason(&redacted);
                self.out.error_reason = (!clean.is_empty()).then_some(clean);
                self.terminal.mark_soft();
                self.set_finish(crate::finish::error_from_raw_text(&redacted));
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
        if payload.contains("grounding")
            || payload.contains("citation")
            || payload.contains("web_search")
        {
            self.grounding.absorb_frame(&val);
        }
        if let Some(finish) = crate::finish::finish_of_frame_with_event(dialect, sse_event, &val) {
            if matches!(finish, FinishKind::Error { .. }) {
                self.out.error_reason = crate::finish::provider_reason(payload)
                    .map(|r| crate::finish::sanitize_reason(&crate::diag_log::redact_secrets(&r)))
                    .filter(|r| !r.is_empty());
                self.terminal.mark_soft();
            }
            self.set_finish(finish);
        }
        let is_gem_summary = dialect == ProviderDialect::GoogleGemini
            && crate::wire_parse::is_gemini_interaction_summary_frame(&val);
        if let Some(thought) = crate::wire_parse::thinking_delta_of_frame(dialect, &val)
            .filter(|t| !t.is_empty())
            .and_then(|t| {
                dedup_dialect_delta(
                    dialect,
                    &mut self.gemini_streamed_thinking,
                    t,
                    is_gem_summary,
                )
            })
        {
            self.emit_thinking_delta(&thought, on_thinking);
        }
        let spoken = self.media.absorb(dialect, &val);
        let text_delta = crate::wire_parse::delta_of_frame(dialect, &val).and_then(|d| {
            dedup_dialect_delta(dialect, &mut self.gemini_streamed_text, d, is_gem_summary)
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
            && !matches!(self.out.finish, Some(FinishKind::Error { .. }))
            && (!self.out.full_text.is_empty()
                || !self.out.thinking_text.is_empty()
                || !self.out.tool_calls.is_empty())
        {
            self.out.interrupted = true;
        }
        self.finalize_pending_blocks_and_tools();
        self.finalize_media_and_reasoning();
        self.finalize_xml_and_dedup_tools(dialect);
        self.finalize_timing_at(Instant::now());
    }

    fn finalize_pending_blocks_and_tools(&mut self) {
        let pending_anth = core::mem::take(&mut self.anthropic_blocks);
        for (_, blk) in pending_anth {
            if blk.kind == "tool_use" {
                let can_finalize = !self.out.interrupted
                    && !blk.tool_name.trim().is_empty()
                    && (!blk.tool_json.trim().is_empty()
                        || self.terminal.is_seen()
                        || self.out.finish == Some(FinishKind::ToolUse));
                if can_finalize {
                    self.commit_anthropic_block(blk);
                } else {
                    self.out.dropped_incomplete_tool_calls = true;
                }
            } else {
                self.finish_anthropic_block(blk);
            }
        }
        self.finalize_gemini_state();
        if !self.openai_calls_by_slot.is_empty() {
            self.openai_calls_by_slot.clear();
            self.out.dropped_incomplete_tool_calls = true;
        }
        let chat_items = core::mem::take(&mut self.chat_calls_by_index);
        let chat_clean = !self.out.interrupted
            && (self.out.finish == Some(FinishKind::ToolUse)
                || self.terminal.is_seen()
                || self.out.plain_json_response);
        for (_, acc) in chat_items {
            if chat_clean && !acc.name.trim().is_empty() {
                self.push_validated_tool_call(&acc.call_id, acc.name, &acc.arguments, None, false);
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
            let (healed, cleaned_text) = sanitize_tool_calls_filtered(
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
        let mut seen_ids = HashSet::new();
        for (idx, call) in self.out.tool_calls.iter_mut().enumerate() {
            call.call_id = sanitize_tool_call_id(&call.call_id, &mut seen_ids, idx);
        }
        let mut seen_pairs = HashSet::new();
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
            ProviderDialect::Unknown => {}
        }
    }

    fn capture_openai(&mut self, val: &Value) {
        let kind = val.get("type").and_then(Value::as_str).unwrap_or("");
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
                            let entry = self.openai_calls_by_slot.entry_or_default(key);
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
                        Some(t) if is_openai_hosted_tool_type(t) => {
                            self.enter_server_tool(openai_server_tool_key(val, item));
                        }
                        _ => {}
                    }
                }
            }
            "response.function_call_arguments.delta" => {
                let key = openai_call_key(val, None);
                if let Some(delta) = val.get("delta").and_then(Value::as_str) {
                    if !delta.is_empty() {
                        self.mark_tool_args_token(delta);
                    }
                    self.openai_calls_by_slot
                        .entry_or_default(key)
                        .arguments
                        .push_str(delta);
                }
            }
            "response.function_call_arguments.done" => {
                let key = openai_call_key(val, None);
                if let Some(args) = val.get("arguments").and_then(Value::as_str)
                    && !args.is_empty()
                {
                    args.clone_into(&mut self.openai_calls_by_slot.entry_or_default(key).arguments);
                }
            }
            "response.output_item.done" => {
                if let Some(item) = val.get("item") {
                    let removed = match item.get("type").and_then(Value::as_str) {
                        Some(t) if is_openai_hosted_tool_type(t) => {
                            self.exit_server_tool(&openai_server_tool_key(val, item));
                            None
                        }
                        Some("function_call") => {
                            self.openai_streamed_calls = true;
                            self.openai_calls_by_slot
                                .remove(&openai_call_key(val, Some(item)))
                        }
                        _ => None,
                    };
                    self.capture_openai_output_item(item, removed.as_ref(), false);
                }
            }
            "response.completed" => {
                self.clear_server_tools();
                self.out.final_usage_seen = true;
                if let Some(outputs) = val.pointer("/response/output").and_then(Value::as_array) {
                    for item in outputs {
                        self.capture_openai_output_item(item, None, true);
                    }
                }
                let pending = core::mem::take(&mut self.openai_calls_by_slot);
                for (_, acc) in pending {
                    if acc.name.trim().is_empty() {
                        self.out.dropped_incomplete_tool_calls = true;
                    } else if let Some(valid) = normalize_tool_args(&acc.arguments) {
                        self.push_tool_call_ex(&acc.call_id, acc.name, valid, None, false);
                    } else if serde_json::from_str::<Value>(acc.arguments.trim()).is_ok() {
                        self.out.dropped_incomplete_tool_calls = true;
                    } else {
                        // Preserve unparseable arguments on a completed turn so tool_batch
                        // rejects the call fail-closed with a model-visible JSON error.
                        self.push_tool_call_ex(&acc.call_id, acc.name, acc.arguments, None, false);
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
                if item
                    .get("status")
                    .and_then(Value::as_str)
                    .is_some_and(|s| s != "completed")
                {
                    self.out.dropped_incomplete_tool_calls = true;
                    return;
                }
                let pick = |keys: &[&str], acc_fn: fn(&OpenAiToolAcc) -> &str| {
                    first_non_empty_str(item, keys)
                        .or_else(|| streamed_acc.map(acc_fn).filter(|s| !s.trim().is_empty()))
                        .unwrap_or_default()
                };
                let call_id = pick(&["call_id", "id"], |a| &a.call_id).to_owned();
                if from_completed && call_id.is_empty() && self.openai_streamed_calls {
                    return;
                }
                let name = pick(&["name"], |a| &a.name).to_owned();
                let raw_arguments = pick(&["arguments"], |a| &a.arguments);
                if !call_id.is_empty() {
                    self.openai_calls_by_slot
                        .retain(|_, acc| acc.call_id != call_id);
                }
                if name.trim().is_empty() {
                    self.out.dropped_incomplete_tool_calls = true;
                    return;
                }
                self.push_validated_tool_call(&call_id, name, raw_arguments, None, from_completed);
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
                let raw_name = call.pointer("/function/name").and_then(Value::as_str);
                let raw_args = call.pointer("/function/arguments").and_then(Value::as_str);
                if let Some(args) = raw_args.filter(|s| !s.is_empty()) {
                    self.mark_tool_args_token(args);
                } else if raw_name.is_some() {
                    self.mark_output_chunk_at(Instant::now(), None, true, false);
                }
                let wire_idx = json_index(call, fallback_idx);
                let incoming_id = call
                    .get("id")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty());
                let incoming_name = raw_name.filter(|s| !s.is_empty());
                let slot = self.resolve_chat_tool_slot(wire_idx, incoming_id, incoming_name);
                let entry = self.chat_calls_by_index.entry_or_default(slot);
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
                if let Some(args) = raw_args {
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
        let next_free = self
            .chat_calls_by_index
            .keys()
            .next_back()
            .map_or(0, |k| k.saturating_add(1));
        let slot = match self.chat_wire_to_slot.get(&wire_idx).copied() {
            Some(slot)
                if !self.chat_calls_by_index.get(&slot).is_some_and(|e| {
                    incoming_id.map_or_else(
                        || {
                            incoming_name.is_some()
                                && !e.name.is_empty()
                                && serde_json::from_str::<Value>(e.arguments.trim())
                                    .is_ok_and(|v| v.is_object())
                        },
                        |id| !e.call_id.is_empty() && e.call_id != id,
                    )
                }) =>
            {
                return slot;
            }
            Some(_) => next_free,
            None if self.chat_calls_by_index.contains_key(&wire_idx) => next_free,
            None => wire_idx,
        };
        self.chat_wire_to_slot.insert(wire_idx, slot);
        slot
    }

    /// Promotes a verified completed tool call into `self.out.tool_calls`.
    /// When `is_summary_replay` is `true` (e.g. `response.completed` / `interaction.completed`),
    /// an already-seen `call_id` is deduplicated; when `false` (distinct parallel streamed slots),
    /// colliding IDs synthesize a unique call ID rather than silently dropping the parallel call.
    pub(crate) fn push_tool_call_ex(
        &mut self,
        call_id: &str,
        name: String,
        arguments_json: String,
        thought_signature: Option<String>,
        is_summary_replay: bool,
    ) {
        if name.trim().is_empty() {
            return;
        }
        if !call_id.is_empty()
            && !self.raw_tool_call_ids.insert(call_id.to_owned())
            && is_summary_replay
        {
            return;
        }
        let mut seen: HashSet<String> = self
            .out
            .tool_calls
            .iter()
            .map(|c| c.call_id.clone())
            .collect();
        let clean_id = sanitize_tool_call_id(call_id, &mut seen, self.out.tool_calls.len());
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

pub(crate) fn normalize_tool_args(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Some("{}".to_owned());
    }
    if let Ok(val) = serde_json::from_str::<Value>(trimmed) {
        return val.is_object().then(|| raw.to_owned());
    }
    super::wire_stream_blocks::repair_tool_json_object(trimmed)
}

pub(super) fn json_index(val: &Value, default: usize) -> usize {
    val.get("index")
        .and_then(Value::as_u64)
        .and_then(|v| crate::ok_opt(usize::try_from(v)))
        .unwrap_or(default)
}

fn openai_server_tool_key(frame: &Value, item: &Value) -> String {
    if let Some(id) = first_non_empty_str(item, &["id", "call_id"])
        .or_else(|| first_non_empty_str(frame, &["item_id"]))
    {
        return format!("openai:{id}");
    }
    if let Some(idx) = frame.get("output_index").and_then(Value::as_u64) {
        return format!("openai:idx:{idx}");
    }
    "openai:default".to_owned()
}

/// Ordered accumulator key of a streamed Responses function call: numeric `output_index` first,
/// else item/call ID, so parallel slots sort numerically (`0 < 1 < 2 < 10`).
fn openai_call_key(frame: &Value, item: Option<&Value>) -> CallSlotKey {
    if let Some(idx) = frame
        .get("output_index")
        .and_then(Value::as_u64)
        .and_then(|v| crate::ok_opt(usize::try_from(v)))
    {
        return CallSlotKey::Index(idx);
    }
    CallSlotKey::Id(
        item.and_then(|it| it.get("id").or_else(|| it.get("call_id")))
            .or_else(|| frame.get("item_id"))
            .and_then(Value::as_str)
            .unwrap_or("#?")
            .to_owned(),
    )
}

#[cfg(test)]
#[path = "wire_stream_tests.rs"]
mod tests;
