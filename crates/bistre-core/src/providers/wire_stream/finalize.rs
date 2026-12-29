//! Stream finalization, pending accumulator promotion, XML tool-call healing, and incremental
//! O(1) tool-call ID deduplication.

use std::collections::HashSet;
use std::time::Instant;

use bistre_protocol::ProviderDialect;

use super::dialect::DialectAccumulator;
use super::tool_args::normalize_tool_args;
use super::{AnthropicBlockAcc, StreamDisposition, StreamState};
use crate::finish::FinishKind;
use crate::replay_policy::{ReasoningBlock, StoredToolCall};
use crate::tool_call_ids::sanitize_tool_calls_filtered;
use crate::tools::sanitize_tool_call_id;

impl StreamState {
    /// Finalizes buffered blocks at stream end, dropping unclosed in-flight tool accumulators
    /// and running self-healing dedup.
    ///
    /// Chat Completions (`CustomOpenAi` / Chat fallback) does not emit per-call completion frames
    /// (`output_item.done` / `content_block_stop`), so `chat_calls_by_index` promotes ONLY on a
    /// clean terminal finish with valid JSON arguments; cancelled or interrupted streams drop
    /// partial calls.
    pub fn finalize(&mut self, dialect: ProviderDialect) {
        self.out
            .grounding
            .extend(core::mem::take(&mut self.grounding).into_sources());
        if dialect == ProviderDialect::Anthropic
            && let DialectAccumulator::Anthropic(ref acc) = self.dialect
            && acc.message_stop_seen
            && !acc.message_delta_seen
            && !self.out.is_plain_json()
            && !self.out.is_cancelled()
            && !matches!(self.out.finish, Some(FinishKind::Error { .. }))
            && (!self.out.full_text.is_empty()
                || !self.out.thinking_text.is_empty()
                || !self.out.tool_calls.is_empty()
                || acc.has_pending_content())
        {
            self.out.disposition = StreamDisposition::Interrupted;
        }
        self.finalize_pending_blocks_and_tools();
        self.finalize_media_and_reasoning();
        self.finalize_xml_and_dedup_tools(dialect);
        self.finalize_timing_at(Instant::now());
    }

    fn finalize_pending_blocks_and_tools(&mut self) {
        let is_completed = self.out.disposition.is_completed();
        match &mut self.dialect {
            DialectAccumulator::Anthropic(acc) => {
                let pending_anth = core::mem::take(&mut acc.blocks);
                for (_, blk) in pending_anth {
                    match blk {
                        AnthropicBlockAcc::ToolUse {
                            ref name,
                            ref input_json,
                            ..
                        } => {
                            let can_finalize = is_completed
                                && !name.trim().is_empty()
                                && (!input_json.trim().is_empty()
                                    || self.terminal.is_seen()
                                    || self.out.finish == Some(FinishKind::ToolUse));
                            if can_finalize {
                                self.commit_anthropic_block(blk);
                            } else {
                                self.out.dropped_incomplete_tool_calls = true;
                            }
                        }
                        AnthropicBlockAcc::Thinking { .. }
                        | AnthropicBlockAcc::RedactedThinking { .. }
                        | AnthropicBlockAcc::Compaction { .. }
                        | AnthropicBlockAcc::ServerToolUse
                        | AnthropicBlockAcc::Ignored => self.commit_anthropic_block(blk),
                    }
                }
            }
            DialectAccumulator::Gemini(_) => {
                self.finalize_gemini_state();
            }
            DialectAccumulator::OpenAi(acc) => {
                if !acc.calls_by_slot.is_empty() {
                    acc.calls_by_slot.clear();
                    self.out.dropped_incomplete_tool_calls = true;
                }
            }
            DialectAccumulator::CustomOpenAi(acc) => {
                let chat_items = core::mem::take(&mut acc.chat_calls_by_index);
                let chat_clean = is_completed
                    && (self.out.finish == Some(FinishKind::ToolUse)
                        || self.terminal.is_seen()
                        || self.out.is_plain_json());
                for (_, item) in chat_items {
                    if chat_clean && !item.name.trim().is_empty() {
                        self.push_validated_tool_call(
                            &item.call_id,
                            item.name,
                            &item.arguments,
                            None,
                            false,
                        );
                    } else {
                        self.out.dropped_incomplete_tool_calls = true;
                    }
                }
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
        if let DialectAccumulator::CustomOpenAi(acc) = &mut self.dialect {
            let details = core::mem::take(&mut acc.reasoning_details).finish();
            if !details.is_empty() {
                self.out
                    .reasoning_blocks
                    .push(ReasoningBlock::OpenRouterDetails { details });
            }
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
        if self.out.disposition.is_completed()
            && self.out.tool_calls.is_empty()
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
        let mut seen_ids = HashSet::with_capacity(self.out.tool_calls.len());
        for (idx, call) in self.out.tool_calls.iter_mut().enumerate() {
            call.call_id = sanitize_tool_call_id(&call.call_id, &mut seen_ids, idx);
        }
        let mut seen_pairs = HashSet::with_capacity(self.out.tool_calls.len());
        self.out
            .tool_calls
            .retain(|c| seen_pairs.insert((c.call_id.clone(), c.name.clone())));
        self.sanitized_tool_call_ids = seen_ids;
    }

    pub(in crate::providers) fn push_validated_tool_call(
        &mut self,
        call_id: &str,
        name: String,
        raw_args: &str,
        thought_signature: Option<String>,
        is_summary_replay: bool,
    ) {
        if let Some(valid) = normalize_tool_args(raw_args) {
            self.push_tool_call_ex(call_id, name, valid, thought_signature, is_summary_replay);
        } else {
            self.out.dropped_incomplete_tool_calls = true;
        }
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
        let clean_id = sanitize_tool_call_id(
            call_id,
            &mut self.sanitized_tool_call_ids,
            self.out.tool_calls.len(),
        );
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
