//! Google Gemini Interactions and classic `generateContent` SSE frame capture.

use bistre_protocol::ProviderDialect;
use serde_json::Value;

use super::wire_stream_blocks::first_non_empty_str;
use crate::replay_policy::ReasoningBlock;
use crate::wire_stream::{CallSlotKey, OpenAiToolAcc, StreamState};

pub(super) fn dedup_dialect_delta(
    dialect: ProviderDialect,
    streamed: &mut String,
    incoming: String,
    is_summary: bool,
) -> Option<String> {
    if dialect != ProviderDialect::GoogleGemini {
        return Some(incoming);
    }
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
pub(crate) fn extract_gemini_thought_summary(val: &Value) -> String {
    if let Some(arr) = val.as_array() {
        let mut out = String::new();
        for item in arr {
            if let Some(t) = item.get("text").and_then(Value::as_str) {
                out.push_str(t);
            }
        }
        return out;
    }
    val.as_str().unwrap_or("").to_owned()
}

/// Converts a tool-call `arguments` JSON field to a JSON string without double-encoding when a
/// gateway already serialized it as a `Value::String`.
fn json_arguments_to_string(val: Option<&Value>) -> String {
    match val {
        Some(Value::String(s)) if !s.trim().is_empty() => s.clone(),
        Some(v) if !v.is_null() && !v.is_string() => v.to_string(),
        _ => "{}".to_owned(),
    }
}

/// Returns non-empty initial arguments from `step.start`, ignoring empty `{}` placeholders so
/// subsequent `arguments_delta` chunks never concatenate onto `"{}"`.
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
        let idx_key = if let Some(v) = val.get("index").and_then(Value::as_u64)
            && let Ok(idx) = usize::try_from(v)
        {
            Some(CallSlotKey::Index(idx))
        } else {
            None
        };
        let id = inner
            .and_then(|obj| obj.get("id"))
            .or_else(|| val.get("step_id"))
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty());
        if let Some(key) = idx_key {
            return key;
        }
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

    pub(crate) fn capture_gemini(&mut self, val: &Value) {
        if let Some(id) = val
            .pointer("/interaction/id")
            .or_else(|| val.get("interaction_id"))
            .or_else(|| {
                val.get("event_type")
                    .is_none()
                    .then(|| val.get("id"))
                    .flatten()
            })
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
        {
            self.out.provider_response_id = Some(id.to_owned());
        }
        let event_type = val.get("event_type").and_then(Value::as_str).unwrap_or("");
        match event_type {
            "step.start" | "content.start" => self.capture_gemini_step_start(val),
            "step.stop" | "content.stop" => self.capture_gemini_step_stop(val),
            "step.delta" | "content.delta" => self.capture_gemini_step_delta(val),
            "interaction.completed" | "interaction.complete" | "interaction.requires_action" => {
                self.clear_server_tools();
                self.flush_gemini_thought_block();
                let pending = core::mem::take(&mut self.gemini_calls_by_slot);
                for (_, acc) in pending {
                    self.promote_gemini_call_acc(acc);
                }
            }
            _ => {}
        }
        if let Some(outputs) = val
            .pointer("/interaction/outputs")
            .or_else(|| val.pointer("/interaction/steps"))
            .or_else(|| val.get("outputs"))
            .or_else(|| val.get("steps"))
            .and_then(Value::as_array)
        {
            self.capture_gemini_interaction_outputs(outputs);
        }
        if let Some(parts) = val
            .pointer("/candidates/0/content/parts")
            .and_then(Value::as_array)
        {
            self.capture_gemini_classic_parts(parts);
        }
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

    fn capture_gemini_step_start(&mut self, val: &Value) {
        let Some(step) = val.get("step").or_else(|| val.get("content")) else {
            return;
        };
        let st = step.get("type").and_then(Value::as_str).unwrap_or("");
        match st {
            "thought" => {
                self.clear_server_tools();
                self.flush_gemini_thought_block();
                if let Some(summary) = step.get("summary") {
                    let initial = extract_gemini_thought_summary(summary);
                    if !initial.is_empty() {
                        self.gemini_thought_buf.push_str(&initial);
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
            "text" => {
                self.clear_server_tools();
            }
            "function_call" => {
                self.clear_server_tools();
                let key = self.resolve_gemini_call_key(val, Some(step));
                let entry = self.gemini_calls_by_slot.entry(key).or_default();
                if let Some(cid) = step.get("id").and_then(Value::as_str) {
                    cid.clone_into(&mut entry.call_id);
                }
                if let Some(name) = step.get("name").and_then(Value::as_str) {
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
            _ => {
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
        }
    }

    fn capture_gemini_step_delta(&mut self, val: &Value) {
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
        let d_type = delta.get("type").and_then(Value::as_str).unwrap_or("");
        match d_type {
            "thought_summary" | "thought" => {
                if let Some(t) = delta
                    .pointer("/content/text")
                    .or_else(|| delta.get("text"))
                    .or_else(|| delta.get("thought"))
                    .and_then(Value::as_str)
                {
                    self.gemini_thought_buf.push_str(t);
                }
            }
            "arguments_delta" | "arguments" => {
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
                        let entry = self.gemini_calls_by_slot.entry(key).or_default();
                        entry.arguments.push_str(chunk);
                        self.gemini_streamed_calls = true;
                    }
                    Some(Value::Object(obj)) if !obj.is_empty() => {
                        let serialized = Value::Object(obj.clone()).to_string();
                        self.mark_tool_args_token(&serialized);
                        let entry = self.gemini_calls_by_slot.entry(key).or_default();
                        entry.arguments = serialized;
                        self.gemini_streamed_calls = true;
                    }
                    _ => {}
                }
            }
            "function_call" => {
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
                            .map(|acc| acc.call_id.clone())
                            .filter(|s| !s.is_empty())
                    })
                    .unwrap_or_default();
                let name = first_non_empty_str(delta, &["name"])
                    .map(ToOwned::to_owned)
                    .or_else(|| {
                        prior
                            .as_ref()
                            .map(|acc| acc.name.clone())
                            .filter(|s| !s.trim().is_empty())
                    })
                    .unwrap_or_default();
                let sig = first_non_empty_str(delta, &["thought_signature", "thoughtSignature"])
                    .map(ToOwned::to_owned)
                    .or_else(|| prior.as_ref().and_then(|acc| acc.thought_signature.clone()))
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
            _ => {}
        }
    }

    fn capture_gemini_interaction_outputs(&mut self, outputs: &[Value]) {
        for out_item in outputs {
            if out_item.get("type").and_then(Value::as_str) == Some("thought")
                && let Some(sig) =
                    first_non_empty_str(out_item, &["signature", "thought_signature"])
            {
                let text = out_item
                    .get("summary")
                    .map(extract_gemini_thought_summary)
                    .filter(|s| !s.is_empty())
                    .or_else(|| {
                        out_item
                            .get("text")
                            .and_then(Value::as_str)
                            .map(ToOwned::to_owned)
                    })
                    .unwrap_or_default();
                self.gemini_latest_thought_sig = Some(sig.to_owned());
                if !self.out.reasoning_blocks.iter().any(|b| {
                    matches!(b, ReasoningBlock::GeminiThought { signature: Some(s), .. } if s == sig)
                }) {
                    self.out
                        .reasoning_blocks
                        .push(ReasoningBlock::GeminiThought {
                            text,
                            signature: Some(sig.to_owned()),
                        });
                }
            }
            if out_item.get("type").and_then(Value::as_str) == Some("function_call") {
                let cid = first_non_empty_str(out_item, &["id"])
                    .unwrap_or("")
                    .to_owned();
                if cid.is_empty() && self.gemini_streamed_calls {
                    continue;
                }
                let name = first_non_empty_str(out_item, &["name"])
                    .unwrap_or("")
                    .to_owned();
                let mut args = json_arguments_to_string(out_item.get("arguments"));
                let mut sig =
                    first_non_empty_str(out_item, &["thought_signature", "thoughtSignature"])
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
    }
}
