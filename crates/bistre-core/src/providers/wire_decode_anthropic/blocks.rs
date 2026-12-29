//! Anthropic content-block accumulator, delta application, plain-JSON decoding,
//! and reasoning/tool-call block promotion.

use std::borrow::Cow;

use super::super::wire_parse::{absorb_wire_annotation, is_non_empty_json_object};
use super::super::wire_stream::{
    AnthropicBlockAcc, DecodedFrame, ResponseFraming, StreamState, UsageCompleteness,
    assign_opt_str,
};
use super::wire::{
    AnthropicBlockContent, AnthropicContentBlock, AnthropicDelta, AnthropicDeltaKind,
    AnthropicFrame,
};
use crate::replay_policy::ReasoningBlock;

fn anthropic_server_tool_key(id: Option<&str>, idx: usize) -> String {
    match id.filter(|s| !s.is_empty()) {
        Some(id) => format!("anthropic:{id}"),
        None => format!("anthropic:idx:{idx}"),
    }
}

impl StreamState {
    pub(super) fn absorb_anthropic_block_grounding(&mut self, cb: &AnthropicContentBlock<'_>) {
        if let Some(citations) = cb.citations.as_deref() {
            for c in citations {
                absorb_wire_annotation(&mut self.grounding, c);
            }
        }
        if let Some(AnthropicBlockContent::Items(items)) = cb.content.as_ref() {
            for item in items {
                absorb_wire_annotation(&mut self.grounding, item);
            }
        }
    }

    pub(super) fn capture_anthropic_block_start(
        &mut self,
        idx: usize,
        cb: &AnthropicContentBlock<'_>,
    ) {
        if let Some(prev) = self.dialect.anthropic_mut().blocks.remove(&idx) {
            self.commit_anthropic_block(prev);
        }
        self.absorb_anthropic_block_grounding(cb);
        let acc = match cb.kind.as_deref().unwrap_or("") {
            "thinking" => AnthropicBlockAcc::Thinking {
                text: cb.thinking.as_deref().unwrap_or("").to_owned(),
                signature: cb.signature.as_deref().unwrap_or("").to_owned(),
            },
            "redacted_thinking" => AnthropicBlockAcc::RedactedThinking {
                data: cb.data.as_deref().unwrap_or("").to_owned(),
            },
            "compaction" => AnthropicBlockAcc::Compaction {
                text: match cb.content.as_ref() {
                    Some(AnthropicBlockContent::Text(c)) => c.as_ref().to_owned(),
                    _ => String::new(),
                },
            },
            "server_tool_use" | "mcp_tool_use" => {
                self.enter_server_tool(anthropic_server_tool_key(cb.id.as_deref(), idx));
                AnthropicBlockAcc::ServerToolUse
            }
            t if t.ends_with("_tool_result") => {
                self.mark_server_tool_observed();
                if let Some(id) = cb.tool_use_id.as_deref().filter(|s| !s.is_empty()) {
                    self.exit_server_tool(&format!("anthropic:{id}"));
                } else {
                    self.clear_server_tools();
                }
                AnthropicBlockAcc::Ignored
            }
            "tool_use" => AnthropicBlockAcc::ToolUse {
                id: cb.id.as_deref().unwrap_or("").to_owned(),
                name: cb.name.as_deref().unwrap_or("").to_owned(),
                input_json: cb
                    .input
                    .filter(|raw| is_non_empty_json_object(raw.get()))
                    .map_or_else(String::new, |raw| raw.get().to_owned()),
            },
            _ => AnthropicBlockAcc::Ignored,
        };
        self.dialect.anthropic_mut().blocks.insert(idx, acc);
    }

    pub(super) fn decode_anthropic_block_delta<'a>(
        &mut self,
        idx: usize,
        delta: &mut AnthropicDelta<'a>,
        out: &mut DecodedFrame<'a>,
    ) {
        if let Some(c) = delta.citation.as_ref() {
            absorb_wire_annotation(&mut self.grounding, c);
        }
        if let Some(cs) = delta.citations.as_deref() {
            for c in cs {
                absorb_wire_annotation(&mut self.grounding, c);
            }
        }
        match AnthropicDeltaKind::parse(delta.kind.as_deref().unwrap_or("")) {
            AnthropicDeltaKind::Text => {
                out.text = delta.text.0.take();
            }
            AnthropicDeltaKind::Thinking => {
                if let Some(t) = delta.thinking.0.take() {
                    self.dialect.anthropic_mut().append_thinking_delta(idx, &t);
                    out.thinking = Some(t);
                }
            }
            AnthropicDeltaKind::Signature => {
                if let Some(s) = delta.signature.as_deref() {
                    self.dialect.anthropic_mut().append_signature_delta(idx, s);
                }
            }
            AnthropicDeltaKind::InputJson => {
                if let Some(j) = delta.partial_json.as_deref()
                    && self.dialect.anthropic_mut().append_tool_input_delta(idx, j)
                {
                    self.mark_tool_args_token(j);
                }
            }
            AnthropicDeltaKind::Compaction => {
                if let Some(c) = delta.content.as_deref() {
                    self.dialect.anthropic_mut().append_compaction_delta(idx, c);
                }
            }
            AnthropicDeltaKind::Other => {}
        }
    }

    pub(super) fn decode_anthropic_plain_message(
        &mut self,
        frame: &AnthropicFrame<'_>,
        out: &mut DecodedFrame<'_>,
    ) {
        if frame.stop_reason.as_deref().is_some() {
            out.soft_terminal = true;
        }
        self.out.response_framing = ResponseFraming::PlainJson;
        self.out.usage_completeness = UsageCompleteness::Final;
        if let Some(id) = frame.id.as_deref() {
            assign_opt_str(&mut self.out.provider_response_id, id);
        }
        let Some(blocks) = frame.content.as_deref() else {
            return;
        };
        let mut plain_text = String::new();
        let mut plain_thinking = String::new();
        for b in blocks {
            self.absorb_anthropic_block_grounding(b);
            let kind = b.kind.as_deref().unwrap_or("");
            if matches!(kind, "server_tool_use" | "mcp_tool_use") || kind.ends_with("_tool_result")
            {
                self.mark_server_tool_observed();
            }
            match kind {
                "text" => {
                    if let Some(t) = b.text.as_deref() {
                        plain_text.push_str(t);
                    }
                }
                "thinking" => {
                    if let Some(t) = b.thinking.as_deref() {
                        plain_thinking.push_str(t);
                    }
                    if let Some(sig) = b.signature.as_deref().filter(|s| !s.is_empty()) {
                        self.commit_anthropic_block(AnthropicBlockAcc::Thinking {
                            text: b.thinking.as_deref().unwrap_or("").to_owned(),
                            signature: sig.to_owned(),
                        });
                    }
                }
                "redacted_thinking" => {
                    if let Some(data) = b.data.as_deref().filter(|d| !d.is_empty()) {
                        self.commit_anthropic_block(AnthropicBlockAcc::RedactedThinking {
                            data: data.to_owned(),
                        });
                    }
                }
                "compaction" => {
                    if let Some(AnthropicBlockContent::Text(c)) = b.content.as_ref()
                        && !c.is_empty()
                    {
                        self.commit_anthropic_block(AnthropicBlockAcc::Compaction {
                            text: c.as_ref().to_owned(),
                        });
                    }
                }
                "tool_use" => {
                    if let Some(name) = b.name.as_deref().filter(|n| !n.is_empty()) {
                        self.commit_anthropic_block(AnthropicBlockAcc::ToolUse {
                            id: b.id.as_deref().unwrap_or("").to_owned(),
                            name: name.to_owned(),
                            input_json: b
                                .input
                                .map_or_else(|| "{}".to_owned(), |r| r.get().to_owned()),
                        });
                    }
                }
                _ => {}
            }
        }
        if !plain_text.is_empty() {
            out.text = Some(Cow::Owned(plain_text));
        }
        if !plain_thinking.is_empty() {
            out.thinking = Some(Cow::Owned(plain_thinking));
        }
    }

    pub(in crate::providers) fn commit_anthropic_block(&mut self, blk: AnthropicBlockAcc) {
        match blk {
            AnthropicBlockAcc::Thinking { text, signature } => {
                if !signature.is_empty() {
                    self.out
                        .reasoning_blocks
                        .push(ReasoningBlock::AnthropicThinking {
                            thinking: text,
                            signature,
                        });
                }
            }
            AnthropicBlockAcc::RedactedThinking { data } => {
                if !data.is_empty() {
                    self.out
                        .reasoning_blocks
                        .push(ReasoningBlock::AnthropicRedactedThinking { data });
                }
            }
            AnthropicBlockAcc::Compaction { text } => {
                if !text.is_empty() {
                    self.out
                        .reasoning_blocks
                        .push(ReasoningBlock::AnthropicCompaction { content: text });
                }
            }
            AnthropicBlockAcc::ToolUse {
                id,
                name,
                input_json,
            } => {
                if !name.is_empty() {
                    self.push_validated_tool_call(&id, name, &input_json, None, false);
                }
            }
            AnthropicBlockAcc::ServerToolUse | AnthropicBlockAcc::Ignored => {}
        }
    }
}
