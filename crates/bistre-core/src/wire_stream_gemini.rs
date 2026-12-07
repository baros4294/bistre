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

impl StreamState {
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
            "step.start" => self.capture_gemini_step_start(val),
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
        let Some(step) = val.get("step") else {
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
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                {
                    self.gemini_thought_sig = Some(sig.to_owned());
                }
            }
            "function_call" => {
                let key = step
                    .get("id")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                    .map_or_else(
                        || {
                            format!(
                                "step#{}",
                                val.get("index").and_then(Value::as_u64).unwrap_or(0)
                            )
                        },
                        ToOwned::to_owned,
                    );
                let entry = self.gemini_calls_by_key.entry(key).or_default();
                if let Some(cid) = step.get("id").and_then(Value::as_str) {
                    cid.clone_into(&mut entry.call_id);
                }
                if let Some(name) = step.get("name").and_then(Value::as_str) {
                    name.clone_into(&mut entry.name);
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
            "arguments_delta" => {
                if let Some(chunk) = delta
                    .get("arguments")
                    .or_else(|| delta.get("delta"))
                    .and_then(Value::as_str)
                    && !chunk.is_empty()
                {
                    self.mark_visible_token(chunk);
                    let key = delta
                        .get("id")
                        .or_else(|| val.get("step_id"))
                        .and_then(Value::as_str)
                        .filter(|s| !s.is_empty())
                        .map_or_else(
                            || {
                                format!(
                                    "step#{}",
                                    val.get("index").and_then(Value::as_u64).unwrap_or(0)
                                )
                            },
                            ToOwned::to_owned,
                        );
                    let entry = self.gemini_calls_by_key.entry(key).or_default();
                    entry.arguments.push_str(chunk);
                    self.gemini_streamed_calls = true;
                }
            }
            "function_call" => {
                let args = delta
                    .get("arguments")
                    .map_or_else(|| "{}".to_owned(), Value::to_string);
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
                self.push_tool_call(cid, name, args, sig);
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
                let args = out_item
                    .get("arguments")
                    .map_or_else(|| "{}".to_owned(), Value::to_string);
                let sig = out_item
                    .get("thought_signature")
                    .or_else(|| out_item.get("thoughtSignature"))
                    .and_then(Value::as_str)
                    .map(ToOwned::to_owned)
                    .or_else(|| self.gemini_thought_sig.clone());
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
