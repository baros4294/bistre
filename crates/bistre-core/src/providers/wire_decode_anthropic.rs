//! Single-pass frame decoder for Anthropic Messages SSE and plain-JSON responses.

use serde_json::Value;

use super::wire_parse::{
    is_generic_error_frame, json_index, merge_anthropic_usage_block, opt_str, push_opt,
};
use super::wire_stream::{AnthropicBlockAcc, DecodedFrame, StreamState};
use crate::replay_policy::ReasoningBlock;

fn anthropic_server_tool_key(id: Option<&str>, idx: usize) -> String {
    match id.filter(|s| !s.is_empty()) {
        Some(id) => format!("anthropic:{id}"),
        None => format!("anthropic:idx:{idx}"),
    }
}

impl StreamState {
    pub(super) fn decode_anthropic_frame(&mut self, val: &Value) -> DecodedFrame {
        let mut out = DecodedFrame::default();
        if is_generic_error_frame(val) {
            out.hard_terminal = true;
        }
        if val
            .pointer("/message/speed")
            .or_else(|| val.get("speed"))
            .and_then(Value::as_str)
            .is_some_and(|s| s.eq_ignore_ascii_case("fast"))
        {
            self.out.usage.fast_speed = true;
        }
        if let Some(u) = val.get("message").and_then(|m| m.get("usage")) {
            merge_anthropic_usage_block(u, &mut self.out.usage);
        }
        if let Some(u) = val.get("usage") {
            merge_anthropic_usage_block(u, &mut self.out.usage);
        }
        match opt_str(val, "type").unwrap_or("") {
            "message_start" => {
                if let Some(id) = val.pointer("/message/id").and_then(Value::as_str) {
                    self.out.provider_response_id = Some(id.to_owned());
                }
            }
            "content_block_start" => self.capture_anthropic_block_start(val),
            "content_block_delta" => self.decode_anthropic_block_delta(val, &mut out),
            "content_block_stop" => {
                let idx = json_index(val, 0);
                if let Some(blk) = self.anthropic_blocks.remove(&idx) {
                    self.commit_anthropic_block(blk);
                }
            }
            "message_delta" => {
                self.anthropic_message_delta_seen = true;
                if val.get("usage").is_some() {
                    self.out.final_usage_seen = true;
                }
            }
            "message_stop" => {
                self.anthropic_message_stop_seen = true;
                self.clear_server_tools();
                out.mark_hard();
            }
            "error" => out.mark_hard(),
            "message" => self.decode_anthropic_plain_message(val, &mut out),
            _ => {}
        }
        out
    }

    fn capture_anthropic_block_start(&mut self, val: &Value) {
        let idx = json_index(val, 0);
        let Some(cb) = val.get("content_block") else {
            return;
        };
        if let Some(prev) = self.anthropic_blocks.remove(&idx) {
            self.commit_anthropic_block(prev);
        }
        let cb_type = opt_str(cb, "type").unwrap_or("");
        let mut acc = AnthropicBlockAcc {
            kind: cb_type.to_owned(),
            ..AnthropicBlockAcc::default()
        };
        match cb_type {
            "thinking" => {
                push_opt(&mut acc.text, cb, "thinking");
                push_opt(&mut acc.signature, cb, "signature");
            }
            "redacted_thinking" => push_opt(&mut acc.redacted_data, cb, "data"),
            "compaction" => push_opt(&mut acc.text, cb, "content"),
            "server_tool_use" | "mcp_tool_use" => {
                self.enter_server_tool(anthropic_server_tool_key(opt_str(cb, "id"), idx));
            }
            t if t.ends_with("_tool_result") => {
                self.mark_server_tool_observed();
                if let Some(id) = opt_str(cb, "tool_use_id").filter(|s| !s.is_empty()) {
                    self.exit_server_tool(&format!("anthropic:{id}"));
                } else {
                    self.clear_server_tools();
                }
            }
            "tool_use" => {
                opt_str(cb, "id").unwrap_or("").clone_into(&mut acc.tool_id);
                opt_str(cb, "name")
                    .unwrap_or("")
                    .clone_into(&mut acc.tool_name);
                if let Some(obj) = cb.get("input").and_then(Value::as_object)
                    && !obj.is_empty()
                {
                    acc.tool_json = Value::Object(obj.clone()).to_string();
                }
            }
            _ => {}
        }
        self.anthropic_blocks.insert(idx, acc);
    }

    fn decode_anthropic_block_delta(&mut self, val: &Value, out: &mut DecodedFrame) {
        let Some(delta) = val.get("delta") else {
            return;
        };
        let d_type = opt_str(delta, "type").unwrap_or("");
        if d_type == "text_delta" {
            out.text = opt_str(delta, "text").map(ToOwned::to_owned);
            return;
        }
        let idx = json_index(val, 0);
        let mut saw_tool_delta = false;
        let entry = self.anthropic_blocks.entry(idx).or_default();
        match d_type {
            "thinking_delta" => {
                if let Some(t) = opt_str(delta, "thinking") {
                    entry.text.push_str(t);
                    out.thinking = Some(t.to_owned());
                }
            }
            "signature_delta" => push_opt(&mut entry.signature, delta, "signature"),
            "input_json_delta" => {
                if let Some(j) = opt_str(delta, "partial_json") {
                    saw_tool_delta = !j.is_empty()
                        && !matches!(entry.kind.as_str(), "server_tool_use" | "mcp_tool_use");
                    entry.tool_json.push_str(j);
                }
            }
            "compaction_delta" => push_opt(&mut entry.text, delta, "content"),
            _ => {}
        }
        if saw_tool_delta && let Some(j) = opt_str(delta, "partial_json") {
            self.mark_tool_args_token(j);
        }
    }

    fn decode_anthropic_plain_message(&mut self, val: &Value, out: &mut DecodedFrame) {
        if val.get("stop_reason").is_some_and(|s| !s.is_null()) {
            out.soft_terminal = true;
        }
        self.out.plain_json_response = true;
        self.out.final_usage_seen = true;
        if let Some(id) = opt_str(val, "id") {
            self.out.provider_response_id = Some(id.to_owned());
        }
        let Some(blocks) = val.get("content").and_then(Value::as_array) else {
            return;
        };
        let mut plain_text = String::new();
        let mut plain_thinking = String::new();
        for b in blocks {
            let kind = opt_str(b, "type").unwrap_or("");
            if matches!(kind, "server_tool_use" | "mcp_tool_use") || kind.ends_with("_tool_result")
            {
                self.mark_server_tool_observed();
            }
            if kind == "text" {
                push_opt(&mut plain_text, b, "text");
                continue;
            }
            if kind == "thinking" {
                push_opt(&mut plain_thinking, b, "thinking");
            }
            let text_key = if kind == "compaction" {
                "content"
            } else {
                "thinking"
            };
            let blk = AnthropicBlockAcc {
                kind: kind.to_owned(),
                text: opt_str(b, text_key).unwrap_or("").to_owned(),
                signature: opt_str(b, "signature").unwrap_or("").to_owned(),
                redacted_data: opt_str(b, "data").unwrap_or("").to_owned(),
                tool_id: opt_str(b, "id").unwrap_or("").to_owned(),
                tool_name: opt_str(b, "name").unwrap_or("").to_owned(),
                tool_json: b
                    .get("input")
                    .map_or_else(|| "{}".to_owned(), Value::to_string),
            };
            self.commit_anthropic_block(blk);
        }
        if !plain_text.is_empty() {
            out.text = Some(plain_text);
        }
        if !plain_thinking.is_empty() {
            out.thinking = Some(plain_thinking);
        }
    }

    pub(super) fn commit_anthropic_block(&mut self, blk: AnthropicBlockAcc) {
        match blk.kind.as_str() {
            "thinking" if !blk.signature.is_empty() => {
                self.out
                    .reasoning_blocks
                    .push(ReasoningBlock::AnthropicThinking {
                        thinking: blk.text,
                        signature: blk.signature,
                    });
            }
            "redacted_thinking" if !blk.redacted_data.is_empty() => {
                self.out
                    .reasoning_blocks
                    .push(ReasoningBlock::AnthropicRedactedThinking {
                        data: blk.redacted_data,
                    });
            }
            "compaction" if !blk.text.is_empty() => {
                self.out
                    .reasoning_blocks
                    .push(ReasoningBlock::AnthropicCompaction { content: blk.text });
            }
            "tool_use" if !blk.tool_name.is_empty() => {
                self.push_validated_tool_call(
                    &blk.tool_id,
                    blk.tool_name,
                    &blk.tool_json,
                    None,
                    false,
                );
            }
            _ => {}
        }
    }
}
