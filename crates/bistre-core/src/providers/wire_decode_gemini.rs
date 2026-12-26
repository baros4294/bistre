//! Single-pass frame decoder for Google Gemini Interactions and classic `generateContent`.

use serde_json::Value;

use super::wire_parse::{
    first_non_empty_str, is_generic_error_frame, merge_gemini_usage_block, merge_service_tier,
    opt_str, push_opt,
};
use super::wire_stream::{CallSlotKey, DecodedFrame, OpenAiToolAcc, StreamState};
use crate::replay_policy::ReasoningBlock;

const MAX_GEMINI_PARTIAL_PATH_STEPS: usize = 32;
const MAX_GEMINI_PARTIAL_ARRAY_INDEX: usize = 256;

pub(super) fn dedup_gemini_delta(
    streamed: &mut String,
    incoming: String,
    is_summary: bool,
) -> Option<String> {
    if !is_summary || streamed.is_empty() {
        streamed.push_str(&incoming);
        return Some(incoming);
    }
    incoming
        .strip_prefix(streamed.as_str())
        .filter(|s| !s.is_empty())
        .map(|s| {
            streamed.push_str(s);
            s.to_owned()
        })
}

/// Extracts readable text from a Gemini Interactions `thought.summary`, which may be an array
/// of `{"type": "text", "text": "..."}` content blocks (live schema) or a plain string.
fn extract_thought_summary(val: &Value) -> String {
    if let Some(arr) = val.as_array() {
        let mut out = String::new();
        for item in arr {
            push_opt(&mut out, item, "text");
        }
        return out;
    }
    val.as_str().unwrap_or("").to_owned()
}

fn json_arguments_to_string(val: Option<&Value>) -> String {
    match val {
        Some(Value::String(s)) if !s.trim().is_empty() => s.clone(),
        Some(v) if !v.is_null() && !v.is_string() => v.to_string(),
        _ => "{}".to_owned(),
    }
}

fn non_empty_initial_arguments(val: Option<&Value>) -> Option<String> {
    match val {
        Some(Value::Object(map)) if !map.is_empty() => Some(Value::Object(map.clone()).to_string()),
        Some(Value::String(s)) => {
            let trimmed = s.trim();
            (!trimmed.is_empty() && trimmed != "{}").then(|| s.clone())
        }
        _ => None,
    }
}

fn is_empty_args_json(raw: &str) -> bool {
    let t = raw.trim();
    t.is_empty() || t == "{}"
}

fn gemini_server_tool_kind(step_type: &str) -> Option<&'static str> {
    match step_type {
        "google_search_call" | "google_search" => Some("google_search"),
        "url_context_call" => Some("url_context"),
        "code_execution_call" => Some("code_execution"),
        _ => None,
    }
}

fn gemini_server_tool_result_kind(step_type: &str) -> Option<&'static str> {
    match step_type {
        "google_search_result" => Some("google_search"),
        "url_context_result" => Some("url_context"),
        "code_execution_result" => Some("code_execution"),
        _ => None,
    }
}

fn gemini_server_tool_key(kind: &str, frame: &Value, step: &Value) -> String {
    if let Some(id) = first_non_empty_str(step, &["id", "call_id"])
        .or_else(|| first_non_empty_str(frame, &["step_id"]))
    {
        return format!("gemini:{kind}:{id}");
    }
    if let Some(idx) = frame.get("index").and_then(Value::as_u64) {
        return format!("gemini:{kind}:idx:{idx}");
    }
    format!("gemini:{kind}:default")
}

fn extract_model_output_text(step: &Value, dst: &mut String) {
    if let Some(parts) = step.get("content").and_then(Value::as_array) {
        for p in parts {
            if opt_str(p, "type") == Some("text") {
                push_opt(dst, p, "text");
            }
        }
    } else {
        push_opt(dst, step, "text");
    }
}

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

fn descend_partial_slot<'a>(cur: &'a mut Value, step: &JsonPathStep<'_>) -> Option<&'a mut Value> {
    match step {
        JsonPathStep::Key(k) => {
            if !cur.is_object() {
                *cur = Value::Object(serde_json::Map::new());
            }
            Some(
                cur.as_object_mut()?
                    .entry((*k).to_owned())
                    .or_insert(Value::Null),
            )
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
    let field = |a, b| entry.get(a).or_else(|| entry.get(b));
    let leaf = if let Some(s) = field("stringValue", "string_value").and_then(Value::as_str) {
        PartialLeafValue::Str(s)
    } else if let Some(v) =
        field("numberValue", "number_value").or_else(|| field("boolValue", "bool_value"))
    {
        PartialLeafValue::Val(v)
    } else if field("nullValue", "null_value").is_some() {
        PartialLeafValue::Null
    } else {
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
        PartialLeafValue::Val(v) => *slot = v.clone(),
        PartialLeafValue::Null => *slot = Value::Null,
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

impl StreamState {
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

    pub(super) fn decode_gemini_frame(&mut self, val: &Value) -> DecodedFrame {
        let event_type_opt = opt_str(val, "event_type");
        if event_type_opt.is_some()
            && let Some(ev_id) = first_non_empty_str(val, &["event_id", "id"])
            && self.record_gemini_event_id(ev_id)
        {
            return DecodedFrame::duplicate();
        }
        let mut out = DecodedFrame::default();
        if is_generic_error_frame(val) {
            out.hard_terminal = true;
        }
        if let Some(id) = val
            .pointer("/interaction/id")
            .or_else(|| val.get("interaction_id"))
            .or_else(|| event_type_opt.is_none().then(|| val.get("id")).flatten())
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
        {
            self.out.provider_response_id = Some(id.to_owned());
        }
        merge_service_tier(
            val.pointer("/interaction/service_tier")
                .or_else(|| val.get("service_tier")),
            &mut self.out.usage,
        );
        if let Some(u) = val
            .get("usageMetadata")
            .or_else(|| val.get("usage_metadata"))
            .or_else(|| val.get("interaction").and_then(|i| i.get("usage")))
            .or_else(|| val.get("usage"))
        {
            merge_gemini_usage_block(u, &mut self.out.usage);
        }
        if event_type_opt.is_none()
            && matches!(
                opt_str(val, "status"),
                Some("completed" | "requires_action" | "incomplete" | "failed")
            )
        {
            out.soft_terminal = true;
        }
        let event_type = event_type_opt.unwrap_or("");
        match event_type {
            "step.start" | "content.start" => {
                self.decode_gemini_step_start(val, event_type == "step.start", &mut out);
            }
            "step.stop" | "content.stop" => self.capture_gemini_step_stop(val),
            "step.delta" | "content.delta" => self.decode_gemini_step_delta(val, &mut out),
            "interaction.completed" | "interaction.complete" | "interaction.requires_action" => {
                out.mark_hard();
                self.clear_server_tools();
                self.flush_gemini_thought_block();
                let pending = core::mem::take(&mut self.gemini_calls_by_slot);
                for (_, acc) in pending {
                    self.promote_gemini_call_acc(acc);
                }
            }
            "interaction.failed"
            | "interaction.incomplete"
            | "interaction.requires_continuation"
            | "error" => out.mark_hard(),
            _ => {}
        }
        self.decode_gemini_summary_and_classic(val, event_type, &mut out);
        out
    }

    fn decode_gemini_summary_and_classic(
        &mut self,
        val: &Value,
        event_type: &str,
        out: &mut DecodedFrame,
    ) {
        let steps_node = val
            .pointer("/interaction/steps")
            .or_else(|| val.pointer("/interaction/outputs"))
            .or_else(|| val.get("steps"))
            .or_else(|| val.get("outputs"));
        let is_delta_ev = matches!(
            event_type,
            "step.start" | "step.delta" | "content.start" | "content.delta"
        );
        if !is_delta_ev && steps_node.is_some() {
            out.is_gemini_summary = true;
        }
        if let Some(items) = steps_node.and_then(Value::as_array) {
            self.decode_gemini_interaction_items(items, out);
        }
        if let Some(cand) = val.pointer("/candidates/0") {
            self.decode_gemini_candidate(val, cand, out);
        }
    }

    fn decode_gemini_candidate(&mut self, val: &Value, cand: &Value, out: &mut DecodedFrame) {
        if let Some(reason_val) = cand.get("finishReason").filter(|f| !f.is_null()) {
            out.soft_terminal = true;
            if reason_val.as_str().is_some_and(|r| {
                !r.is_empty()
                    && !r.eq_ignore_ascii_case("FINISH_REASON_UNSPECIFIED")
                    && !r.eq_ignore_ascii_case("CONTINUATION")
            }) && (val.get("usageMetadata").is_some() || val.get("usage_metadata").is_some())
            {
                out.hard_terminal = true;
            }
        }
        if let Some(queries) = cand
            .pointer("/groundingMetadata/webSearchQueries")
            .or_else(|| cand.pointer("/grounding_metadata/web_search_queries"))
            .and_then(Value::as_array)
        {
            let count = u64::try_from(queries.len()).unwrap_or(u64::MAX);
            self.out.usage.web_searches = self.out.usage.web_searches.max(count);
        }
        if let Some(parts) = cand.pointer("/content/parts").and_then(Value::as_array) {
            self.decode_gemini_classic_parts(parts, out);
        }
    }

    pub(super) fn finalize_gemini_state(&mut self) {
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
        if !self.gemini_calls_by_slot.is_empty() || self.gemini_classic_partial_call.is_some() {
            self.gemini_calls_by_slot.clear();
            self.gemini_classic_partial_call = None;
            self.out.dropped_incomplete_tool_calls = true;
        }
    }

    /// Flushes any buffered Gemini thought text/signature into `reasoning_blocks` in arrival order,
    /// preserving `gemini_latest_thought_sig` for subsequent function calls in the same turn.
    pub(crate) fn flush_gemini_thought_block(&mut self) {
        if let Some(ref sig) = self.gemini_thought_sig {
            self.gemini_latest_thought_sig = Some(sig.clone());
        }
        if self.gemini_thought_buf.is_empty() && self.gemini_thought_sig.is_none() {
            return;
        }
        let text = core::mem::take(&mut self.gemini_thought_buf);
        let signature = self.gemini_thought_sig.take();
        if let Some(ref sig) = signature
            && let Some(ReasoningBlock::GeminiThought {
                text: prev_text,
                signature: Some(prev_sig),
            }) = self.out.reasoning_blocks.last_mut()
            && prev_sig == sig
        {
            if prev_text.is_empty() && !text.is_empty() {
                *prev_text = text;
            }
            return;
        }
        self.out
            .reasoning_blocks
            .push(ReasoningBlock::GeminiThought { text, signature });
    }

    fn resolve_gemini_call_key(&self, val: &Value, inner: Option<&Value>) -> CallSlotKey {
        if let Some(v) = val.get("index").and_then(Value::as_u64)
            && let Ok(idx) = usize::try_from(v)
        {
            return CallSlotKey::Index(idx);
        }
        let id = inner
            .and_then(|obj| opt_str(obj, "id"))
            .or_else(|| opt_str(val, "step_id"))
            .filter(|s| !s.is_empty());
        if let Some(cid) = id {
            let slot_key = CallSlotKey::Id(cid.to_owned());
            if self.gemini_calls_by_slot.contains_key(&slot_key) {
                return slot_key;
            }
            if let Some((existing_key, _)) = self
                .gemini_calls_by_slot
                .iter()
                .find(|(_, acc)| acc.call_id == cid)
            {
                return existing_key.clone();
            }
            return slot_key;
        }
        CallSlotKey::Index(0)
    }

    fn promote_gemini_call_acc(&mut self, acc: OpenAiToolAcc) {
        if acc.name.trim().is_empty() {
            self.out.dropped_incomplete_tool_calls = true;
            return;
        }
        let sig = acc
            .thought_signature
            .or_else(|| self.gemini_latest_thought_sig.clone());
        self.push_validated_tool_call(&acc.call_id, acc.name, &acc.arguments, sig, false);
    }

    fn capture_gemini_step_stop(&mut self, val: &Value) {
        self.flush_gemini_thought_block();
        let inner = val.get("step").or_else(|| val.get("content"));
        let key = self.resolve_gemini_call_key(val, inner);
        if let Some(acc) = self.gemini_calls_by_slot.remove(&key) {
            self.promote_gemini_call_acc(acc);
        }
    }

    fn decode_gemini_step_start(
        &mut self,
        val: &Value,
        is_step_start: bool,
        out: &mut DecodedFrame,
    ) {
        let Some(step) = val.get("step").or_else(|| val.get("content")) else {
            return;
        };
        let st = opt_str(step, "type").unwrap_or("");
        match st {
            "thought" => {
                self.clear_server_tools();
                self.flush_gemini_thought_block();
                if let Some(summary) = step.get("summary") {
                    let initial = extract_thought_summary(summary);
                    if !initial.is_empty() {
                        self.gemini_thought_buf.push_str(&initial);
                        if is_step_start {
                            out.thinking = Some(initial);
                        }
                    }
                }
                if let Some(sig) = first_non_empty_str(
                    step,
                    &["signature", "thought_signature", "thoughtSignature"],
                ) {
                    self.gemini_thought_sig = Some(sig.to_owned());
                    self.gemini_latest_thought_sig = Some(sig.to_owned());
                }
            }
            "model_output" if is_step_start => {
                let mut combined = String::new();
                extract_model_output_text(step, &mut combined);
                if !combined.is_empty() {
                    out.text = Some(combined);
                }
            }
            "text" => self.clear_server_tools(),
            "function_call" => {
                self.clear_server_tools();
                let key = self.resolve_gemini_call_key(val, Some(step));
                let entry = self.gemini_calls_by_slot.entry(key).or_default();
                if let Some(cid) = opt_str(step, "id") {
                    cid.clone_into(&mut entry.call_id);
                }
                if let Some(name) = opt_str(step, "name") {
                    name.clone_into(&mut entry.name);
                }
                if let Some(initial_args) = non_empty_initial_arguments(step.get("arguments")) {
                    entry.arguments = initial_args;
                }
                if let Some(sig) = first_non_empty_str(
                    step,
                    &["thought_signature", "thoughtSignature", "signature"],
                ) {
                    entry.thought_signature = Some(sig.to_owned());
                }
                self.gemini_streamed_calls = true;
            }
            _ => self.capture_gemini_server_tool_step(st, val, step),
        }
    }

    fn capture_gemini_server_tool_step(&mut self, st: &str, val: &Value, step: &Value) {
        if let Some(kind) = gemini_server_tool_kind(st) {
            self.enter_server_tool(gemini_server_tool_key(kind, val, step));
        } else if let Some(kind) = gemini_server_tool_result_kind(st) {
            let removed = first_non_empty_str(step, &["call_id", "tool_call_id", "id"])
                .or_else(|| first_non_empty_str(val, &["step_id"]))
                .is_some_and(|id| self.exit_server_tool(&format!("gemini:{kind}:{id}")));
            if !removed {
                self.exit_server_tool_with_prefix(&format!("gemini:{kind}:"));
            }
        }
    }

    fn decode_gemini_step_delta(&mut self, val: &Value, out: &mut DecodedFrame) {
        let Some(delta) = val.get("delta") else {
            return;
        };
        if let Some(sig) = first_non_empty_str(
            delta,
            &["thought_signature", "thoughtSignature", "signature"],
        ) {
            self.gemini_thought_sig = Some(sig.to_owned());
            self.gemini_latest_thought_sig = Some(sig.to_owned());
        }
        match opt_str(delta, "type").unwrap_or("") {
            "text" => {
                out.text = opt_str(delta, "text").map(ToOwned::to_owned);
            }
            "thought_summary" | "thought" => {
                if let Some(t) = delta
                    .pointer("/content/text")
                    .or_else(|| delta.get("text"))
                    .or_else(|| delta.get("thought"))
                    .and_then(Value::as_str)
                {
                    self.gemini_thought_buf.push_str(t);
                    out.thinking = Some(t.to_owned());
                }
            }
            "arguments_delta" | "arguments" => self.capture_gemini_args_delta(val, delta),
            "function_call" => self.capture_gemini_delta_function_call(val, delta),
            _ => {}
        }
    }

    fn capture_gemini_args_delta(&mut self, val: &Value, delta: &Value) {
        let key = self.resolve_gemini_call_key(val, Some(delta));
        if !self.gemini_calls_by_slot.contains_key(&key) && self.has_active_server_tools() {
            return;
        }
        let raw_arg = delta
            .get("arguments")
            .or_else(|| delta.get("partial_arguments"))
            .or_else(|| delta.get("delta"));
        match raw_arg {
            Some(Value::String(chunk)) if !chunk.is_empty() => {
                self.mark_tool_args_token(chunk);
                self.gemini_calls_by_slot
                    .entry(key)
                    .or_default()
                    .arguments
                    .push_str(chunk);
                self.gemini_streamed_calls = true;
            }
            Some(Value::Object(obj)) if !obj.is_empty() => {
                let serialized = Value::Object(obj.clone()).to_string();
                self.mark_tool_args_token(&serialized);
                self.gemini_calls_by_slot.entry(key).or_default().arguments = serialized;
                self.gemini_streamed_calls = true;
            }
            _ => {}
        }
    }

    fn capture_gemini_delta_function_call(&mut self, val: &Value, delta: &Value) {
        self.clear_server_tools();
        let args = json_arguments_to_string(delta.get("arguments"));
        self.mark_tool_args_token(&args);
        self.gemini_streamed_calls = true;
        let key = self.resolve_gemini_call_key(val, Some(delta));
        let prior = self.gemini_calls_by_slot.remove(&key);
        let cid = first_non_empty_str(delta, &["id"])
            .map(ToOwned::to_owned)
            .or_else(|| {
                prior
                    .as_ref()
                    .map(|a| a.call_id.clone())
                    .filter(|s| !s.is_empty())
            })
            .unwrap_or_default();
        let name = first_non_empty_str(delta, &["name"])
            .map(ToOwned::to_owned)
            .or_else(|| {
                prior
                    .as_ref()
                    .map(|a| a.name.clone())
                    .filter(|s| !s.trim().is_empty())
            })
            .unwrap_or_default();
        let sig = first_non_empty_str(delta, &["thought_signature", "thoughtSignature"])
            .map(ToOwned::to_owned)
            .or_else(|| prior.as_ref().and_then(|a| a.thought_signature.clone()))
            .or_else(|| self.gemini_thought_sig.clone())
            .or_else(|| self.gemini_latest_thought_sig.clone());
        let final_args = if is_empty_args_json(&args)
            && let Some(ref acc) = prior
            && !is_empty_args_json(&acc.arguments)
        {
            acc.arguments.clone()
        } else {
            args
        };
        if name.trim().is_empty() {
            self.out.dropped_incomplete_tool_calls = true;
        } else {
            self.push_validated_tool_call(&cid, name, &final_args, sig, false);
        }
    }

    fn decode_gemini_interaction_items(&mut self, items: &[Value], out: &mut DecodedFrame) {
        let (mut call_steps, mut result_steps): (usize, usize) = (0, 0);
        let (mut combined_text, mut combined_thought) = (String::new(), String::new());
        for item in items {
            match opt_str(item, "type") {
                Some("google_search_call" | "google_search") => call_steps += 1,
                Some("google_search_result") => result_steps += 1,
                Some("text") => push_opt(&mut combined_text, item, "text"),
                Some("model_output") => extract_model_output_text(item, &mut combined_text),
                Some("thought") => {
                    let thought_text = item.get("summary").map_or_else(
                        || opt_str(item, "text").unwrap_or("").to_owned(),
                        extract_thought_summary,
                    );
                    combined_thought.push_str(&thought_text);
                    if let Some(sig) =
                        first_non_empty_str(item, &["signature", "thought_signature"])
                    {
                        self.gemini_latest_thought_sig = Some(sig.to_owned());
                        if !self.out.reasoning_blocks.iter().any(|b| {
                            matches!(b, ReasoningBlock::GeminiThought { signature: Some(s), .. } if s == sig)
                        }) {
                            self.out.reasoning_blocks.push(ReasoningBlock::GeminiThought {
                                text: thought_text,
                                signature: Some(sig.to_owned()),
                            });
                        }
                    }
                }
                Some("function_call") => self.capture_gemini_output_function_call(item),
                _ => {}
            }
        }
        let search_steps = if call_steps > 0 {
            call_steps
        } else {
            result_steps
        };
        if search_steps > 0 {
            let count = u64::try_from(search_steps).unwrap_or(u64::MAX);
            self.out.usage.web_searches = self.out.usage.web_searches.max(count);
        }
        if out.text.is_none() && !combined_text.is_empty() {
            out.text = Some(combined_text);
        }
        if out.thinking.is_none() && !combined_thought.is_empty() {
            out.thinking = Some(combined_thought);
        }
    }

    fn capture_gemini_output_function_call(&mut self, out_item: &Value) {
        let cid = first_non_empty_str(out_item, &["id"])
            .unwrap_or("")
            .to_owned();
        if cid.is_empty() && self.gemini_streamed_calls {
            return;
        }
        let name = first_non_empty_str(out_item, &["name"])
            .unwrap_or("")
            .to_owned();
        let mut args = json_arguments_to_string(out_item.get("arguments"));
        let mut sig = first_non_empty_str(out_item, &["thought_signature", "thoughtSignature"])
            .map(ToOwned::to_owned);
        if !cid.is_empty()
            && let Some(matched_key) = self
                .gemini_calls_by_slot
                .iter()
                .find(|(_, acc)| acc.call_id == cid)
                .map(|(k, _)| k.clone())
            && let Some(acc) = self.gemini_calls_by_slot.remove(&matched_key)
        {
            if is_empty_args_json(&args) && !is_empty_args_json(&acc.arguments) {
                args = acc.arguments;
            }
            if sig.is_none() {
                sig = acc.thought_signature;
            }
        }
        let sig = sig
            .or_else(|| self.gemini_thought_sig.clone())
            .or_else(|| self.gemini_latest_thought_sig.clone());
        self.push_validated_tool_call(&cid, name, &args, sig, true);
    }

    fn decode_gemini_classic_parts(&mut self, parts: &[Value], out: &mut DecodedFrame) {
        let (mut combined_text, mut combined_thought) = (String::new(), String::new());
        for part in parts {
            let part_sig = first_non_empty_str(part, &["thoughtSignature", "thought_signature"])
                .map(ToOwned::to_owned);
            let is_thought = part.get("thought").and_then(Value::as_bool) == Some(true);
            let is_call = part.get("functionCall").is_some();
            if let Some(t) = opt_str(part, "text") {
                if is_thought {
                    combined_thought.push_str(t);
                } else {
                    combined_text.push_str(t);
                }
            }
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
        if out.text.is_none() && !combined_text.is_empty() {
            out.text = Some(combined_text);
        }
        if out.thinking.is_none() && !combined_thought.is_empty() {
            out.thinking = Some(combined_thought);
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
