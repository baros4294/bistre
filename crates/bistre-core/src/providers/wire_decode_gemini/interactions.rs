//! Gemini Interactions API streaming event, step, item, and server-tool decoding.

use serde_json::Value;

use super::super::wire_parse::{first_non_empty_str, opt_str, push_opt};
use super::super::wire_stream::{CallSlotKey, DecodedFrame, OpenAiToolAcc, StreamState};
use crate::replay_policy::ReasoningBlock;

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

impl StreamState {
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

    pub(super) fn promote_gemini_call_acc(&mut self, acc: OpenAiToolAcc) {
        if acc.name.trim().is_empty() {
            self.out.dropped_incomplete_tool_calls = true;
            return;
        }
        let sig = acc
            .thought_signature
            .or_else(|| self.gemini_latest_thought_sig.clone());
        self.push_validated_tool_call(&acc.call_id, acc.name, &acc.arguments, sig, false);
    }

    pub(super) fn capture_gemini_step_stop(&mut self, val: &Value) {
        self.flush_gemini_thought_block();
        let inner = val.get("step").or_else(|| val.get("content"));
        let key = self.resolve_gemini_call_key(val, inner);
        if let Some(acc) = self.gemini_calls_by_slot.remove(&key) {
            self.promote_gemini_call_acc(acc);
        }
    }

    pub(super) fn decode_gemini_step_start(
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
            self.mark_server_tool_observed();
            let removed = first_non_empty_str(step, &["call_id", "tool_call_id", "id"])
                .or_else(|| first_non_empty_str(val, &["step_id"]))
                .is_some_and(|id| self.exit_server_tool(&format!("gemini:{kind}:{id}")));
            if !removed {
                self.exit_server_tool_with_prefix(&format!("gemini:{kind}:"));
            }
        }
    }

    pub(super) fn decode_gemini_step_delta(&mut self, val: &Value, out: &mut DecodedFrame) {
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

    pub(super) fn decode_gemini_interaction_items(
        &mut self,
        items: &[Value],
        out: &mut DecodedFrame,
    ) {
        let (mut call_steps, mut result_steps): (usize, usize) = (0, 0);
        let (mut combined_text, mut combined_thought) = (String::new(), String::new());
        for item in items {
            if opt_str(item, "type").is_some_and(|t| {
                gemini_server_tool_kind(t).is_some() || gemini_server_tool_result_kind(t).is_some()
            }) {
                self.mark_server_tool_observed();
            }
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
}
