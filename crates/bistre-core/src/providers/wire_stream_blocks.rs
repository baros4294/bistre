//! Anthropic block/tool SSE capture and classic Gemini `generateContent` part/functionCall
//! assembly (split out of `wire_stream.rs` and `wire_stream_gemini.rs`).

use serde_json::Value;

use super::wire_stream::{
    AnthropicBlockAcc, OpenAiToolAcc, StreamState, json_index, normalize_tool_args,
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

fn opt_str<'a>(val: &'a Value, key: &str) -> Option<&'a str> {
    val.get(key).and_then(Value::as_str)
}

fn push_opt(dst: &mut String, val: &Value, key: &str) {
    if let Some(s) = opt_str(val, key) {
        dst.push_str(s);
    }
}

pub(super) fn first_non_empty_str<'a>(val: &'a Value, keys: &[&str]) -> Option<&'a str> {
    keys.iter()
        .find_map(|k| opt_str(val, k).filter(|s| !s.is_empty()))
}

const MAX_TOOL_JSON_REPAIR_BYTES: usize = 256 * 1024;
const MAX_TOOL_JSON_REPAIR_DEPTH: usize = 64;

fn trim_trailing_comma(out: &mut String) {
    let trim_len = out.trim_end().len();
    if out.as_bytes().get(trim_len.saturating_sub(1)) == Some(&b',') {
        out.truncate(trim_len - 1);
    }
}

/// Deterministic, bounded syntactic repair for common gateway tool-argument glitches
/// (trailing commas before `}`/`]` and unclosed `{`/`[` delimiters outside strings).
pub(super) fn repair_tool_json_object(trimmed: &str) -> Option<String> {
    if !trimmed.starts_with('{') || trimmed.len() > MAX_TOOL_JSON_REPAIR_BYTES {
        return None;
    }
    let mut out = String::with_capacity(trimmed.len() + 8);
    let mut stack: Vec<char> = Vec::new();
    let (mut in_string, mut escaped) = (false, false);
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
            '"' => in_string = true,
            '{' | '[' => {
                if stack.len() >= MAX_TOOL_JSON_REPAIR_DEPTH {
                    return None;
                }
                stack.push(if ch == '{' { '}' } else { ']' });
            }
            '}' | ']' => {
                trim_trailing_comma(&mut out);
                if stack.pop() != Some(ch) {
                    return None;
                }
            }
            _ => {}
        }
        out.push(ch);
    }
    if in_string {
        return None;
    }
    trim_trailing_comma(&mut out);
    while let Some(close) = stack.pop() {
        out.push(close);
    }
    crate::ok_opt(serde_json::from_str::<Value>(&out))
        .filter(Value::is_object)
        .map(|_| out)
}

const MAX_GEMINI_PARTIAL_PATH_STEPS: usize = 32;
const MAX_GEMINI_PARTIAL_ARRAY_INDEX: usize = 256;

enum JsonPathStep<'a> {
    Key(&'a str),
    Index(usize),
}

enum PartialLeafValue<'a> {
    Str(&'a str),
    Val(&'a Value),
    Null,
}

fn parse_bracket_index(after_open: &str) -> Option<(usize, &str)> {
    let (idx_raw, after) = after_open.split_once(']')?;
    let idx = crate::ok_opt(idx_raw.trim().parse::<usize>())?;
    (idx < MAX_GEMINI_PARTIAL_ARRAY_INDEX).then_some((idx, after.trim()))
}

fn parse_gemini_json_path(raw: &str) -> Option<Vec<JsonPathStep<'_>>> {
    let trimmed = raw
        .trim()
        .strip_prefix('$')
        .unwrap_or_else(|| raw.trim())
        .trim_start_matches('.');
    if trimmed.is_empty() {
        return None;
    }
    let mut steps = Vec::new();
    for seg in trimmed.split('.') {
        let mut rest = seg.trim();
        if rest.is_empty() {
            continue;
        }
        if !rest.starts_with('[') {
            if let Some((head, tail)) = rest.split_once('[') {
                let key = head.trim();
                if !key.is_empty() {
                    steps.push(JsonPathStep::Key(key));
                }
                let (idx, after) = parse_bracket_index(tail)?;
                steps.push(JsonPathStep::Index(idx));
                rest = after;
            } else {
                steps.push(JsonPathStep::Key(rest));
                continue;
            }
        }
        while let Some(after_open) = rest.strip_prefix('[') {
            let (idx, after) = parse_bracket_index(after_open)?;
            steps.push(JsonPathStep::Index(idx));
            rest = after;
        }
        if !rest.is_empty() || steps.len() > MAX_GEMINI_PARTIAL_PATH_STEPS {
            return None;
        }
    }
    if steps.is_empty()
        || steps.len() > MAX_GEMINI_PARTIAL_PATH_STEPS
        || !matches!(steps.first(), Some(JsonPathStep::Key(_)))
    {
        return None;
    }
    Some(steps)
}

fn extract_partial_leaf(entry: &Value) -> Option<PartialLeafValue<'_>> {
    let field = |a, b| entry.get(a).or_else(|| entry.get(b));
    if let Some(s) = field("stringValue", "string_value").and_then(Value::as_str) {
        Some(PartialLeafValue::Str(s))
    } else if let Some(v) =
        field("numberValue", "number_value").or_else(|| field("boolValue", "bool_value"))
    {
        Some(PartialLeafValue::Val(v))
    } else if field("nullValue", "null_value").is_some() {
        Some(PartialLeafValue::Null)
    } else {
        None
    }
}

fn descend_partial_slot<'a>(cur: &'a mut Value, step: &JsonPathStep<'_>) -> Option<&'a mut Value> {
    match step {
        JsonPathStep::Key(k) => {
            if !cur.is_object() {
                *cur = Value::Object(serde_json::Map::new());
            }
            let map = cur.as_object_mut()?;
            Some(map.entry((*k).to_owned()).or_insert(Value::Null))
        }
        JsonPathStep::Index(idx) => {
            if !cur.is_array() {
                *cur = Value::Array(Vec::new());
            }
            let arr = cur.as_array_mut()?;
            if arr.len() <= *idx {
                arr.resize(*idx + 1, Value::Null);
            }
            arr.get_mut(*idx)
        }
    }
}

pub(crate) fn apply_gemini_partial_entry(obj: &mut serde_json::Map<String, Value>, entry: &Value) {
    let Some(leaf) = extract_partial_leaf(entry) else {
        return;
    };
    let raw = first_non_empty_str(entry, &["jsonPath", "json_path"]).unwrap_or("");
    let Some(steps) = parse_gemini_json_path(raw) else {
        return;
    };
    let Some((JsonPathStep::Key(root_key), rest)) = steps.split_first() else {
        return;
    };
    let mut slot = obj.entry((*root_key).to_owned()).or_insert(Value::Null);
    for step in rest {
        let Some(next) = descend_partial_slot(slot, step) else {
            return;
        };
        slot = next;
    }
    match leaf {
        PartialLeafValue::Str(s) => {
            let prev = slot.as_str().unwrap_or("");
            *slot = Value::String(format!("{prev}{s}"));
        }
        PartialLeafValue::Val(v) => {
            *slot = v.clone();
        }
        PartialLeafValue::Null => {
            *slot = Value::Null;
        }
    }
}

fn merge_gemini_partial_args(target: &mut String, partial_args: &Value) {
    let mut obj = crate::ok_opt(serde_json::from_str::<serde_json::Map<String, Value>>(
        target,
    ))
    .unwrap_or_default();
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

fn anthropic_server_tool_key(id: Option<&str>, idx: usize) -> String {
    match id.filter(|s| !s.is_empty()) {
        Some(id) => format!("anthropic:{id}"),
        None => format!("anthropic:idx:{idx}"),
    }
}

impl StreamState {
    pub(super) fn push_validated_tool_call(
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
                self.clear_server_tools();
            }
            "content_block_stop" => {
                let idx = json_index(val, 0);
                if let Some(blk) = self.anthropic_blocks.remove(&idx) {
                    self.finish_anthropic_block(blk);
                }
            }
            "message" => self.capture_anthropic_plain_message(val),
            _ => {}
        }
    }

    pub(super) fn finish_anthropic_block(&mut self, blk: AnthropicBlockAcc) {
        self.commit_anthropic_block(blk);
    }

    fn capture_anthropic_block_start(&mut self, val: &Value) {
        let idx = json_index(val, 0);
        let Some(cb) = val.get("content_block") else {
            return;
        };
        if let Some(prev) = self.anthropic_blocks.remove(&idx) {
            self.finish_anthropic_block(prev);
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
            "server_tool_use" => {
                self.enter_server_tool(anthropic_server_tool_key(opt_str(cb, "id"), idx));
            }
            t if t.ends_with("_tool_result") => {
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

    fn capture_anthropic_block_delta(&mut self, val: &Value) {
        let idx = json_index(val, 0);
        let Some(delta) = val.get("delta") else {
            return;
        };
        let d_type = opt_str(delta, "type").unwrap_or("");
        let mut saw_tool_delta = false;
        let entry = self.anthropic_blocks.entry(idx).or_default();
        match d_type {
            "thinking_delta" => push_opt(&mut entry.text, delta, "thinking"),
            "signature_delta" => push_opt(&mut entry.signature, delta, "signature"),
            "input_json_delta" => {
                if let Some(j) = opt_str(delta, "partial_json") {
                    saw_tool_delta = !j.is_empty() && entry.kind != "server_tool_use";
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

    fn capture_anthropic_plain_message(&mut self, val: &Value) {
        self.out.plain_json_response = true;
        self.out.final_usage_seen = true;
        if let Some(id) = opt_str(val, "id") {
            self.out.provider_response_id = Some(id.to_owned());
        }
        let Some(blocks) = val.get("content").and_then(Value::as_array) else {
            return;
        };
        for b in blocks {
            let kind = opt_str(b, "type").unwrap_or("").to_owned();
            let blk = AnthropicBlockAcc {
                kind: kind.clone(),
                text: opt_str(
                    b,
                    if kind == "compaction" {
                        "content"
                    } else {
                        "thinking"
                    },
                )
                .unwrap_or("")
                .to_owned(),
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
                push_opt(&mut self.gemini_thought_buf, part, "text");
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
        self.clear_server_tools();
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
                self.mark_tool_args_token(&delta_preview);
            }
            if !will_continue && let Some(d) = self.gemini_classic_partial_call.take() {
                let sig = d
                    .thought_signature
                    .or_else(|| self.gemini_latest_thought_sig.clone());
                self.push_validated_tool_call(&d.call_id, d.name, &d.arguments, sig, false);
            }
            return;
        }
        let args = fc
            .get("args")
            .map_or_else(|| "{}".to_owned(), Value::to_string);
        self.mark_tool_args_token(&args);
        let name = first_non_empty_str(fc, &["name"]).unwrap_or("").to_owned();
        let cid = first_non_empty_str(fc, &["id"]).unwrap_or("").to_owned();
        let sig = part_sig.or_else(|| self.gemini_latest_thought_sig.clone());
        self.push_validated_tool_call(&cid, name, &args, sig, false);
    }
}
