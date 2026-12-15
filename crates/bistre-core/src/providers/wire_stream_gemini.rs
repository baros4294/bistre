//! Google Gemini Interactions and classic `generateContent` SSE frame capture
//! (split out of `wire_stream.rs` to keep every module <= 1,000 lines).

use serde_json::Value;

use crate::replay_policy::ReasoningBlock;
use crate::wire_stream::StreamState;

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

impl StreamState {
    /// Resolves the accumulator key for a streamed Gemini Interactions function call.
    /// Prefers top-level `index` (present on both `step.start` and `step.delta`), while still
    /// matching an existing slot by `call_id` / `step_id` if a gateway omits `index` on deltas.
    fn resolve_gemini_call_key(&self, val: &Value, inner: Option<&Value>) -> String {
        let idx_key = val
            .get("index")
            .and_then(Value::as_u64)
            .map(|index| format!("step#{index}"));
        let id = inner
            .and_then(|obj| obj.get("id"))
            .or_else(|| val.get("step_id"))
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty());
        if let Some(ref key) = idx_key
            && self.gemini_calls_by_key.contains_key(key)
        {
            return key.clone();
        }
        if let Some(cid) = id {
            if self.gemini_calls_by_key.contains_key(cid) {
                return cid.to_owned();
            }
            if let Some((existing_key, _)) = self
                .gemini_calls_by_key
                .iter()
                .find(|(_, acc)| acc.call_id == cid)
            {
                return existing_key.clone();
            }
        }
        idx_key
            .or_else(|| id.map(ToOwned::to_owned))
            .unwrap_or_else(|| "step#0".to_owned())
    }

    pub(crate) fn capture_gemini(&mut self, val: &Value) {
        if let Some(ev_id) = val
            .get("event_id")
            .or_else(|| val.get("id"))
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty() && val.get("event_type").is_some())
        {
            self.out.last_event_id = Some(ev_id.to_owned());
        }
        if let Some(token) = crate::long_decode::extract_gemini_continuation_token(val) {
            self.out.continuation_token = Some(token);
        }
        if let Some(id) = val
            .pointer("/interaction/id")
            .or_else(|| val.get("interaction_id"))
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
        {
            self.out.provider_response_id = Some(id.to_owned());
        }
        let event_type = val.get("event_type").and_then(Value::as_str).unwrap_or("");
        match event_type {
            "step.start" | "content.start" => self.capture_gemini_step_start(val),
            "step.stop" | "content.stop" => self.resume_server_tool(),
            "step.delta" | "content.delta" => self.capture_gemini_step_delta(val),
            _ => {}
        }
        if let Some(outputs) = val
            .pointer("/interaction/outputs")
            .or_else(|| val.pointer("/interaction/steps"))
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

    fn capture_gemini_step_start(&mut self, val: &Value) {
        let Some(step) = val.get("step").or_else(|| val.get("content")) else {
            return;
        };
        let st = step.get("type").and_then(Value::as_str).unwrap_or("");
        match st {
            "thought" => {
                if let Some(summary) = step.get("summary") {
                    let initial = extract_gemini_thought_summary(summary);
                    if !initial.is_empty() {
                        self.gemini_thought_buf.push_str(&initial);
                    }
                }
                if let Some(sig) = step
                    .get("signature")
                    .or_else(|| step.get("thought_signature"))
                    .or_else(|| step.get("thoughtSignature"))
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                {
                    self.gemini_thought_sig = Some(sig.to_owned());
                }
            }
            "function_call" => {
                let key = self.resolve_gemini_call_key(val, Some(step));
                let entry = self.gemini_calls_by_key.entry(key).or_default();
                if let Some(cid) = step.get("id").and_then(Value::as_str) {
                    cid.clone_into(&mut entry.call_id);
                }
                if let Some(name) = step.get("name").and_then(Value::as_str) {
                    name.clone_into(&mut entry.name);
                }
                if let Some(initial_args) = non_empty_initial_arguments(step.get("arguments")) {
                    entry.arguments = initial_args;
                }
                if let Some(sig) = step
                    .get("thought_signature")
                    .or_else(|| step.get("thoughtSignature"))
                    .or_else(|| step.get("signature"))
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                {
                    entry.thought_signature = Some(sig.to_owned());
                }
                self.gemini_streamed_calls = true;
            }
            "google_search_call" | "google_search" | "url_context_call" | "code_execution_call" => {
                self.pause_server_tool();
            }
            _ => {}
        }
    }

    fn capture_gemini_step_delta(&mut self, val: &Value) {
        let Some(delta) = val.get("delta") else {
            return;
        };
        if let Some(sig) = delta
            .get("thought_signature")
            .or_else(|| delta.get("thoughtSignature"))
            .or_else(|| delta.get("signature"))
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
        {
            self.gemini_thought_sig = Some(sig.to_owned());
        }
        let d_type = delta.get("type").and_then(Value::as_str).unwrap_or("");
        match d_type {
            "thought_summary" => {
                if let Some(t) = delta
                    .pointer("/content/text")
                    .or_else(|| delta.get("text"))
                    .and_then(Value::as_str)
                {
                    self.gemini_thought_buf.push_str(t);
                }
            }
            "arguments_delta" | "arguments" => {
                let raw_arg = delta
                    .get("arguments")
                    .or_else(|| delta.get("partial_arguments"))
                    .or_else(|| delta.get("delta"));
                let key = self.resolve_gemini_call_key(val, Some(delta));
                match raw_arg {
                    Some(Value::String(chunk)) if !chunk.is_empty() => {
                        self.mark_visible_token(chunk);
                        let entry = self.gemini_calls_by_key.entry(key).or_default();
                        entry.arguments.push_str(chunk);
                        self.gemini_streamed_calls = true;
                    }
                    Some(Value::Object(obj)) if !obj.is_empty() => {
                        let serialized = Value::Object(obj.clone()).to_string();
                        self.mark_visible_token(&serialized);
                        let entry = self.gemini_calls_by_key.entry(key).or_default();
                        entry.arguments = serialized;
                        self.gemini_streamed_calls = true;
                    }
                    _ => {}
                }
            }
            "function_call" => {
                let args = json_arguments_to_string(delta.get("arguments"));
                self.mark_visible_token(&args);
                self.gemini_streamed_calls = true;
                let cid = delta
                    .get("id")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_owned();
                let name = delta
                    .get("name")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_owned();
                let sig = delta
                    .get("thought_signature")
                    .or_else(|| delta.get("thoughtSignature"))
                    .and_then(Value::as_str)
                    .map(ToOwned::to_owned)
                    .or_else(|| self.gemini_thought_sig.clone());
                let key = self.resolve_gemini_call_key(val, Some(delta));
                let prior = self.gemini_calls_by_key.remove(&key);
                let final_args = if is_empty_args_json(&args)
                    && let Some(ref acc) = prior
                    && !is_empty_args_json(&acc.arguments)
                {
                    acc.arguments.clone()
                } else {
                    args
                };
                self.push_tool_call(cid, name, final_args, sig);
            }
            _ => {}
        }
    }

    fn capture_gemini_interaction_outputs(&mut self, outputs: &[Value]) {
        for out_item in outputs {
            if out_item.get("type").and_then(Value::as_str) == Some("thought")
                && let Some(sig) = out_item
                    .get("signature")
                    .or_else(|| out_item.get("thought_signature"))
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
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
                self.gemini_thought_sig = Some(sig.to_owned());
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
                let cid = out_item
                    .get("id")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_owned();
                if cid.is_empty() && self.gemini_streamed_calls {
                    continue;
                }
                let name = out_item
                    .get("name")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_owned();
                let mut args = json_arguments_to_string(out_item.get("arguments"));
                let mut sig = out_item
                    .get("thought_signature")
                    .or_else(|| out_item.get("thoughtSignature"))
                    .and_then(Value::as_str)
                    .map(ToOwned::to_owned);
                // Reconcile against any streamed slot with the same call_id so an empty `{}` in
                // the final summary never overwrites real streamed arguments.
                if !cid.is_empty()
                    && let Some(matched_key) = self
                        .gemini_calls_by_key
                        .iter()
                        .find(|(_, acc)| acc.call_id == cid)
                        .map(|(k, _)| k.clone())
                    && let Some(acc) = self.gemini_calls_by_key.remove(&matched_key)
                {
                    if is_empty_args_json(&args) && !is_empty_args_json(&acc.arguments) {
                        args = acc.arguments;
                    }
                    if sig.is_none() {
                        sig = acc.thought_signature;
                    }
                }
                let sig = sig.or_else(|| self.gemini_thought_sig.clone());
                self.push_tool_call(cid, name, args, sig);
            }
        }
    }

    fn capture_gemini_classic_parts(&mut self, parts: &[Value]) {
        for part in parts {
            let part_sig = part
                .get("thoughtSignature")
                .or_else(|| part.get("thought_signature"))
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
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
            if let Some(ref sig) = part_sig {
                if !is_thought && !is_call && part.get("text").is_some() {
                    self.gemini_text_sig = Some(sig.clone());
                } else if is_thought {
                    self.gemini_thought_sig = Some(sig.clone());
                }
            }
            if is_thought {
                if let Some(t) = part.get("text").and_then(Value::as_str) {
                    self.gemini_thought_buf.push_str(t);
                }
                if let Some(sig) = part_sig.clone() {
                    self.out
                        .reasoning_blocks
                        .push(ReasoningBlock::GeminiThought {
                            text: core::mem::take(&mut self.gemini_thought_buf),
                            signature: Some(sig),
                        });
                }
            }
            if let Some(fc) = part.get("functionCall") {
                let args = fc
                    .get("args")
                    .map_or_else(|| "{}".to_owned(), Value::to_string);
                self.mark_visible_token(&args);
                let name = fc
                    .get("name")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_owned();
                let cid = fc
                    .get("id")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_owned();
                self.push_tool_call(cid, name, args, part_sig);
            }
        }
    }
}
