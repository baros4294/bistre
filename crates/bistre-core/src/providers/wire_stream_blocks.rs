//! Anthropic block/tool SSE capture and classic Gemini `generateContent` part/functionCall
//! assembly (split out of `wire_stream.rs` and `wire_stream_gemini.rs`).

use serde_json::Value;

use super::wire_stream::{
    AnthropicBlockAcc, OpenAiToolAcc, StreamState, json_index, validate_and_normalize_tool_args,
};
use crate::replay_policy::ReasoningBlock;

pub(super) fn record_first_chunk(
    slot: &mut Option<std::time::Instant>,
    tokens: &mut u32,
    first_ms: &mut u64,
    started_at: Option<std::time::Instant>,
    now: std::time::Instant,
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

pub(super) fn first_non_empty_str<'a>(val: &'a Value, keys: &[&str]) -> Option<&'a str> {
    keys.iter().find_map(|k| {
        val.get(*k)
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
    })
}

const MAX_TOOL_JSON_REPAIR_BYTES: usize = 256 * 1024;
const MAX_TOOL_JSON_REPAIR_DEPTH: usize = 64;

/// Deterministic, bounded syntactic repair for common gateway tool-argument glitches
/// (trailing commas before `}`/`]` and unclosed `{`/`[` delimiters outside strings).
pub(super) fn repair_tool_json_object(trimmed: &str) -> Option<String> {
    if !trimmed.starts_with('{') || trimmed.len() > MAX_TOOL_JSON_REPAIR_BYTES {
        return None;
    }
    let mut out = String::with_capacity(trimmed.len() + 8);
    let mut stack: Vec<char> = Vec::new();
    let mut in_string = false;
    let mut escaped = false;
    for ch in trimmed.chars() {
        if in_string {
            out.push(ch);
            if escaped {
                escaped = false;
            } else if ch == '\\' {
                escaped = true;
            } else if ch == '"' {
                in_string = false;
            }
            continue;
        }
        match ch {
            '"' => {
                in_string = true;
                out.push(ch);
            }
            '{' => {
                if stack.len() >= MAX_TOOL_JSON_REPAIR_DEPTH {
                    return None;
                }
                stack.push('}');
                out.push(ch);
            }
            '[' => {
                if stack.len() >= MAX_TOOL_JSON_REPAIR_DEPTH {
                    return None;
                }
                stack.push(']');
                out.push(ch);
            }
            '}' | ']' => {
                let trim_len = out.trim_end().len();
                if out.as_bytes().get(trim_len.saturating_sub(1)) == Some(&b',') {
                    out.truncate(trim_len - 1);
                }
                if stack.pop() != Some(ch) {
                    return None;
                }
                out.push(ch);
            }
            _ => out.push(ch),
        }
    }
    if in_string {
        return None;
    }
    let trim_len = out.trim_end().len();
    if out.as_bytes().get(trim_len.saturating_sub(1)) == Some(&b',') {
        out.truncate(trim_len - 1);
    }
    while let Some(close) = stack.pop() {
        out.push(close);
    }
    match serde_json::from_str::<Value>(&out) {
        Ok(v) if v.is_object() => Some(out),
        _ => None,
    }
}

fn apply_gemini_partial_entry(obj: &mut serde_json::Map<String, Value>, entry: &Value) {
    let raw_path = first_non_empty_str(entry, &["jsonPath", "json_path"]).unwrap_or("");
    let key = raw_path
        .trim_start_matches("$.")
        .trim_start_matches('$')
        .trim();
    let segments: Vec<&str> = key
        .split('.')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .collect();
    if segments.is_empty() || segments.len() > 32 {
        return;
    }
    let Some((&leaf, parents)) = segments.split_last() else {
        return;
    };
    let mut cur = obj;
    for &seg in parents {
        let next = cur
            .entry(seg.to_owned())
            .or_insert_with(|| Value::Object(serde_json::Map::new()));
        if !next.is_object() {
            *next = Value::Object(serde_json::Map::new());
        }
        let Some(map) = next.as_object_mut() else {
            return;
        };
        cur = map;
    }
    if let Some(s) = entry
        .get("stringValue")
        .or_else(|| entry.get("string_value"))
        .and_then(Value::as_str)
    {
        let prev = cur
            .get(leaf)
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_owned();
        cur.insert(leaf.to_owned(), Value::String(format!("{prev}{s}")));
    } else if let Some(n) = entry
        .get("numberValue")
        .or_else(|| entry.get("number_value"))
    {
        cur.insert(leaf.to_owned(), n.clone());
    } else if let Some(b) = entry.get("boolValue").or_else(|| entry.get("bool_value")) {
        cur.insert(leaf.to_owned(), b.clone());
    } else if entry
        .get("nullValue")
        .or_else(|| entry.get("null_value"))
        .is_some()
    {
        cur.insert(leaf.to_owned(), Value::Null);
    }
}

fn merge_gemini_partial_args(target: &mut String, partial_args: &Value) {
    let mut obj = match serde_json::from_str::<serde_json::Map<String, Value>>(target) {
        Ok(m) => m,
        Err(_) => serde_json::Map::new(),
    };
    if let Some(items) = partial_args.as_array() {
        for entry in items {
            apply_gemini_partial_entry(&mut obj, entry);
        }
    } else if let Some(map) = partial_args.as_object() {
        for (k, v) in map {
            obj.insert(k.clone(), v.clone());
        }
    }
    *target = Value::Object(obj).to_string();
}

impl StreamState {
    pub(super) fn push_validated_tool_call(
        &mut self,
        call_id: String,
        name: String,
        raw_args: &str,
        thought_signature: Option<String>,
        is_summary_replay: bool,
    ) {
        if let Some(valid) = validate_and_normalize_tool_args(raw_args) {
            self.push_tool_call_ex(call_id, name, valid, thought_signature, is_summary_replay);
        } else {
            self.out.dropped_incomplete_tool_calls = true;
        }
    }

    pub(super) fn capture_anthropic(&mut self, val: &Value) {
        let kind = val.get("type").and_then(Value::as_str).unwrap_or("");
        match kind {
            "message_start" => {
                if let Some(id) = val.pointer("/message/id").and_then(Value::as_str) {
                    self.out.provider_response_id = Some(id.to_owned());
                }
            }
            "content_block_start" => self.capture_anthropic_block_start(val),
            "content_block_delta" => self.capture_anthropic_block_delta(val),
            "message_delta" => {
                self.anthropic_message_delta_seen = true;
                if val.get("usage").is_some() {
                    self.out.final_usage_seen = true;
                }
            }
            "message_stop" => {
                self.anthropic_message_stop_seen = true;
            }
            "content_block_stop" => {
                let idx = json_index(val, 0);
                if let Some(blk) = self.anthropic_blocks.remove(&idx) {
                    if blk.kind == "server_tool_use" {
                        self.resume_server_tool();
                    }
                    self.commit_anthropic_block(blk);
                }
            }
            "message" => self.capture_anthropic_plain_message(val),
            _ => {}
        }
    }

    fn capture_anthropic_block_start(&mut self, val: &Value) {
        let idx = json_index(val, 0);
        let Some(cb) = val.get("content_block") else {
            return;
        };
        if let Some(prev) = self.anthropic_blocks.remove(&idx) {
            if prev.kind == "server_tool_use" {
                self.resume_server_tool();
            }
            self.commit_anthropic_block(prev);
        }
        let cb_type = cb.get("type").and_then(Value::as_str).unwrap_or("");
        let mut acc = AnthropicBlockAcc {
            kind: cb_type.to_owned(),
            ..AnthropicBlockAcc::default()
        };
        match cb_type {
            "thinking" => {
                if let Some(t) = cb.get("thinking").and_then(Value::as_str) {
                    acc.text.push_str(t);
                }
                if let Some(s) = cb.get("signature").and_then(Value::as_str) {
                    acc.signature.push_str(s);
                }
            }
            "redacted_thinking" => {
                if let Some(d) = cb.get("data").and_then(Value::as_str) {
                    d.clone_into(&mut acc.redacted_data);
                }
            }
            "compaction" => {
                if let Some(c) = cb.get("content").and_then(Value::as_str) {
                    acc.text.push_str(c);
                }
            }
            "server_tool_use" => self.pause_server_tool(),
            "tool_use" => {
                cb.get("id")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .clone_into(&mut acc.tool_id);
                cb.get("name")
                    .and_then(Value::as_str)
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

    fn capture_anthropic_block_delta(&mut self, val: &Value) {
        let idx = json_index(val, 0);
        let Some(delta) = val.get("delta") else {
            return;
        };
        let d_type = delta.get("type").and_then(Value::as_str).unwrap_or("");
        let mut saw_tool_delta = false;
        let entry = self.anthropic_blocks.entry(idx).or_default();
        match d_type {
            "thinking_delta" => {
                if let Some(t) = delta.get("thinking").and_then(Value::as_str) {
                    entry.text.push_str(t);
                }
            }
            "signature_delta" => {
                if let Some(s) = delta.get("signature").and_then(Value::as_str) {
                    entry.signature.push_str(s);
                }
            }
            "input_json_delta" => {
                if let Some(j) = delta.get("partial_json").and_then(Value::as_str) {
                    if !j.is_empty() {
                        saw_tool_delta = true;
                    }
                    entry.tool_json.push_str(j);
                }
            }
            "compaction_delta" => {
                if let Some(c) = delta.get("content").and_then(Value::as_str) {
                    entry.text.push_str(c);
                }
            }
            _ => {}
        }
        if saw_tool_delta && let Some(j) = delta.get("partial_json").and_then(Value::as_str) {
            self.mark_visible_token(j);
        }
    }

    fn capture_anthropic_plain_message(&mut self, val: &Value) {
        self.out.plain_json_response = true;
        self.out.final_usage_seen = true;
        if let Some(id) = val.get("id").and_then(Value::as_str) {
            self.out.provider_response_id = Some(id.to_owned());
        }
        let Some(blocks) = val.get("content").and_then(Value::as_array) else {
            return;
        };
        for b in blocks {
            match b.get("type").and_then(Value::as_str) {
                Some("thinking") => {
                    if let Some(signature) = first_non_empty_str(b, &["signature"]) {
                        let thinking = first_non_empty_str(b, &["thinking"])
                            .unwrap_or("")
                            .to_owned();
                        self.out
                            .reasoning_blocks
                            .push(ReasoningBlock::AnthropicThinking {
                                thinking,
                                signature: signature.to_owned(),
                            });
                    }
                }
                Some("redacted_thinking") => {
                    if let Some(data) = first_non_empty_str(b, &["data"]) {
                        self.out
                            .reasoning_blocks
                            .push(ReasoningBlock::AnthropicRedactedThinking {
                                data: data.to_owned(),
                            });
                    }
                }
                Some("compaction") => {
                    if let Some(content) = first_non_empty_str(b, &["content"]) {
                        self.out
                            .reasoning_blocks
                            .push(ReasoningBlock::AnthropicCompaction {
                                content: content.to_owned(),
                            });
                    }
                }
                Some("tool_use") => {
                    let cid = first_non_empty_str(b, &["id"]).unwrap_or("").to_owned();
                    let name = first_non_empty_str(b, &["name"]).unwrap_or("").to_owned();
                    let args = b
                        .get("input")
                        .map_or_else(|| "{}".to_owned(), Value::to_string);
                    self.push_validated_tool_call(cid, name, &args, None, false);
                }
                _ => {}
            }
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
                    blk.tool_id,
                    blk.tool_name,
                    &blk.tool_json,
                    None,
                    false,
                );
            }
            _ => {}
        }
    }

    pub(super) fn capture_gemini_classic_parts(&mut self, parts: &[Value]) {
        for part in parts {
            let part_sig = first_non_empty_str(part, &["thoughtSignature", "thought_signature"])
                .map(ToOwned::to_owned);
            let is_thought = part.get("thought").and_then(Value::as_bool) == Some(true);
            let is_call = part.get("functionCall").is_some();
            if !is_thought
                && part.get("inlineData").is_some()
                && self.gemini_picture_sigs.len() < crate::media_wire::MAX_MEDIA_ITEMS
            {
                self.gemini_picture_sigs
                    .push(part_sig.clone().unwrap_or_default());
            }
            if let Some(ref sig) = part_sig
                && !is_thought
                && !is_call
                && part.get("text").is_some()
            {
                self.gemini_text_sig = Some(sig.clone());
            }
            if is_thought {
                if self.gemini_thought_sig.is_some() && part_sig.is_some() {
                    self.flush_gemini_thought_block();
                }
                if let Some(t) = part.get("text").and_then(Value::as_str) {
                    self.gemini_thought_buf.push_str(t);
                }
                if let Some(sig) = part_sig.clone() {
                    self.gemini_thought_sig = Some(sig.clone());
                    self.gemini_latest_thought_sig = Some(sig);
                    self.flush_gemini_thought_block();
                }
            }
            if let Some(fc) = part.get("functionCall") {
                self.capture_gemini_classic_function_call(fc, part_sig);
            }
        }
    }

    fn capture_gemini_classic_function_call(&mut self, fc: &Value, part_sig: Option<String>) {
        let will_continue = fc.get("willContinue").and_then(Value::as_bool) == Some(true);
        let partial_args = fc.get("partialArgs");
        if will_continue || partial_args.is_some() || self.gemini_classic_partial_call.is_some() {
            let acc = self
                .gemini_classic_partial_call
                .get_or_insert_with(OpenAiToolAcc::default);
            if let Some(name) = first_non_empty_str(fc, &["name"]) {
                name.clone_into(&mut acc.name);
            }
            if let Some(cid) = first_non_empty_str(fc, &["id"]) {
                cid.clone_into(&mut acc.call_id);
            }
            if part_sig.is_some() {
                acc.thought_signature = part_sig;
            }
            if let Some(pa) = partial_args {
                merge_gemini_partial_args(&mut acc.arguments, pa);
            } else if let Some(args) = fc.get("args") {
                acc.arguments = args.to_string();
            }
            let delta_preview = acc.arguments.clone();
            if !delta_preview.is_empty() {
                self.mark_visible_token(&delta_preview);
            }
            if !will_continue && let Some(done) = self.gemini_classic_partial_call.take() {
                let sig = done
                    .thought_signature
                    .or_else(|| self.gemini_latest_thought_sig.clone());
                self.push_validated_tool_call(done.call_id, done.name, &done.arguments, sig, false);
            }
            return;
        }
        let args = fc
            .get("args")
            .map_or_else(|| "{}".to_owned(), Value::to_string);
        self.mark_visible_token(&args);
        let name = first_non_empty_str(fc, &["name"]).unwrap_or("").to_owned();
        let cid = first_non_empty_str(fc, &["id"]).unwrap_or("").to_owned();
        let sig = part_sig.or_else(|| self.gemini_latest_thought_sig.clone());
        self.push_validated_tool_call(cid, name, &args, sig, false);
    }
}
