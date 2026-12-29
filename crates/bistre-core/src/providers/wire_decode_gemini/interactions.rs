//! Gemini Interactions API streaming step, delta, and server-tool decoding (zero-DOM).

use std::borrow::Cow;

use super::super::wire_parse::{absorb_wire_annotation, is_non_empty_json_object};
use super::super::wire_stream::{CallSlotKey, DecodedFrame, OpenAiToolAcc, StreamState};
use super::GeminiFrame;
use super::items::{
    GeminiDelta, GeminiStep, extract_model_output_text, extract_thought_summary,
    is_empty_args_json, non_empty_initial_raw_arguments, raw_arguments_to_string,
};

pub(super) fn gemini_server_tool_kind(step_type: &str) -> Option<&'static str> {
    match step_type {
        "google_search_call" | "google_search" => Some("google_search"),
        "url_context_call" => Some("url_context"),
        "code_execution_call" => Some("code_execution"),
        _ => None,
    }
}

pub(super) fn gemini_server_tool_result_kind(step_type: &str) -> Option<&'static str> {
    match step_type {
        "google_search_result" => Some("google_search"),
        "url_context_result" => Some("url_context"),
        "code_execution_result" => Some("code_execution"),
        _ => None,
    }
}

pub(super) fn first_non_empty(candidates: [Option<&str>; 3]) -> Option<&str> {
    candidates.into_iter().flatten().find(|s| !s.is_empty())
}

fn gemini_server_tool_key(kind: &str, frame: &GeminiFrame<'_>, step: &GeminiStep<'_>) -> String {
    if let Some(id) = step
        .id
        .non_empty()
        .or_else(|| step.call_id.non_empty())
        .or_else(|| frame.step_id.non_empty())
    {
        return format!("gemini:{kind}:{id}");
    }
    if let Some(idx) = frame.index.get() {
        return format!("gemini:{kind}:idx:{idx}");
    }
    format!("gemini:{kind}:default")
}

impl StreamState {
    fn resolve_gemini_call_key(
        &self,
        frame: &GeminiFrame<'_>,
        inner_id: Option<&str>,
    ) -> CallSlotKey {
        if let Some(v) = frame.index.get()
            && let Ok(idx) = usize::try_from(v)
        {
            return CallSlotKey::Index(idx);
        }
        let id = inner_id
            .or(frame.step_id.as_deref())
            .filter(|s| !s.is_empty());
        if let Some(cid) = id {
            let slot_key = CallSlotKey::Id(cid.to_owned());
            if let Some(gem) = self.dialect.gemini() {
                if gem.calls_by_slot.contains_key(&slot_key) {
                    return slot_key;
                }
                if let Some((existing_key, _)) =
                    gem.calls_by_slot.iter().find(|(_, acc)| acc.call_id == cid)
                {
                    return existing_key.clone();
                }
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
            .or_else(|| self.dialect.gemini_mut().latest_thought_sig.clone());
        self.push_validated_tool_call(&acc.call_id, acc.name, &acc.arguments, sig, false);
    }

    pub(super) fn capture_gemini_step_stop(&mut self, frame: &GeminiFrame<'_>) {
        self.flush_gemini_thought_block();
        let inner_id = frame
            .step
            .as_ref()
            .or(frame.content.as_ref())
            .and_then(|s| s.id.as_deref());
        let key = self.resolve_gemini_call_key(frame, inner_id);
        if let Some(acc) = self.dialect.gemini_mut().calls_by_slot.remove(&key) {
            self.promote_gemini_call_acc(acc);
        }
    }

    pub(super) fn decode_gemini_step_start(
        &mut self,
        frame: &GeminiFrame<'_>,
        is_step_start: bool,
        out: &mut DecodedFrame<'_>,
    ) {
        let Some(step) = frame.step.as_ref().or(frame.content.as_ref()) else {
            return;
        };
        for ann in step.annotations.as_deref().unwrap_or(&[]) {
            absorb_wire_annotation(&mut self.grounding, ann);
        }
        let st = step.kind.as_deref().unwrap_or("");
        match st {
            "thought" => {
                self.clear_server_tools();
                self.flush_gemini_thought_block();
                if let Some(summary) = step.summary.as_ref() {
                    let initial = extract_thought_summary(summary);
                    if !initial.is_empty() {
                        self.dialect.gemini_mut().thought_buf.push_str(&initial);
                        if is_step_start {
                            out.thinking = Some(Cow::Owned(initial));
                        }
                    }
                }
                if let Some(sig) = first_non_empty([
                    step.signature.as_deref(),
                    step.thought_signature.as_deref(),
                    step.thought_signature_camel.as_deref(),
                ]) {
                    let gem = self.dialect.gemini_mut();
                    gem.thought_sig = Some(sig.to_owned());
                    gem.latest_thought_sig = Some(sig.to_owned());
                }
            }
            "model_output" if is_step_start => {
                let mut combined = String::new();
                extract_model_output_text(step, &mut combined);
                if !combined.is_empty() {
                    out.text = Some(Cow::Owned(combined));
                }
            }
            "text" => self.clear_server_tools(),
            "function_call" => {
                self.clear_server_tools();
                let key = self.resolve_gemini_call_key(frame, step.id.as_deref());
                let gem = self.dialect.gemini_mut();
                let entry = gem.calls_by_slot.entry(key).or_default();
                if let Some(cid) = step.id.as_deref() {
                    cid.clone_into(&mut entry.call_id);
                }
                if let Some(name) = step.name.as_deref() {
                    name.clone_into(&mut entry.name);
                }
                if let Some(initial_args) = non_empty_initial_raw_arguments(step.arguments) {
                    entry.arguments = initial_args;
                }
                if let Some(sig) = first_non_empty([
                    step.thought_signature.as_deref(),
                    step.thought_signature_camel.as_deref(),
                    step.signature.as_deref(),
                ]) {
                    entry.thought_signature = Some(sig.to_owned());
                }
                gem.streamed_calls = true;
            }
            _ => self.capture_gemini_server_tool_step(st, frame, step),
        }
    }

    fn capture_gemini_server_tool_step(
        &mut self,
        st: &str,
        frame: &GeminiFrame<'_>,
        step: &GeminiStep<'_>,
    ) {
        if let Some(kind) = gemini_server_tool_kind(st) {
            self.enter_server_tool(gemini_server_tool_key(kind, frame, step));
        } else if let Some(kind) = gemini_server_tool_result_kind(st) {
            self.mark_server_tool_observed();
            let removed = first_non_empty([
                step.call_id.as_deref(),
                step.tool_call_id.as_deref(),
                step.id.as_deref(),
            ])
            .or_else(|| frame.step_id.non_empty())
            .is_some_and(|id| self.exit_server_tool(&format!("gemini:{kind}:{id}")));
            if !removed {
                self.exit_server_tool_with_prefix(&format!("gemini:{kind}:"));
            }
        }
    }

    pub(super) fn decode_gemini_step_delta<'a>(
        &mut self,
        frame: &mut GeminiFrame<'a>,
        out: &mut DecodedFrame<'a>,
    ) {
        let Some(mut delta) = frame.delta.take() else {
            return;
        };
        for ann in delta.annotations.as_deref().unwrap_or(&[]) {
            absorb_wire_annotation(&mut self.grounding, ann);
        }
        if let Some(sig) = first_non_empty([
            delta.thought_signature.as_deref(),
            delta.thought_signature_camel.as_deref(),
            delta.signature.as_deref(),
        ]) {
            let gem = self.dialect.gemini_mut();
            gem.thought_sig = Some(sig.to_owned());
            gem.latest_thought_sig = Some(sig.to_owned());
        }
        match delta.kind.as_deref().unwrap_or("") {
            "text" => {
                out.text = delta.text.0.take();
            }
            "thought_summary" | "thought" => {
                if let Some(t) = delta
                    .content
                    .as_mut()
                    .and_then(|c| c.text.0.take())
                    .or_else(|| delta.text.0.take())
                    .or_else(|| delta.thought.0.take())
                {
                    self.dialect.gemini_mut().thought_buf.push_str(&t);
                    out.thinking = Some(t);
                }
            }
            "arguments_delta" | "arguments" => self.capture_gemini_args_delta(frame, &delta),
            "function_call" => self.capture_gemini_delta_function_call(frame, &delta),
            _ => {}
        }
    }

    fn capture_gemini_args_delta(&mut self, frame: &GeminiFrame<'_>, delta: &GeminiDelta<'_>) {
        let key = self.resolve_gemini_call_key(frame, delta.id.as_deref());
        let has_key = self
            .dialect
            .gemini()
            .is_some_and(|g| g.calls_by_slot.contains_key(&key));
        if !has_key && self.has_active_server_tools() {
            return;
        }
        let Some(raw_arg) = delta.arguments.or(delta.partial_arguments).or(delta.delta) else {
            return;
        };
        let s = raw_arg.get().trim();
        if s.starts_with('"') {
            if let Ok(chunk) = serde_json::from_str::<Cow<'_, str>>(s)
                && !chunk.is_empty()
            {
                self.mark_tool_args_token(&chunk);
                let gem = self.dialect.gemini_mut();
                gem.calls_by_slot
                    .entry(key)
                    .or_default()
                    .arguments
                    .push_str(&chunk);
                gem.streamed_calls = true;
            }
        } else if is_non_empty_json_object(s) {
            let serialized = raw_arg.get().to_owned();
            self.mark_tool_args_token(&serialized);
            let gem = self.dialect.gemini_mut();
            gem.calls_by_slot.entry(key).or_default().arguments = serialized;
            gem.streamed_calls = true;
        }
    }

    fn capture_gemini_delta_function_call(
        &mut self,
        frame: &GeminiFrame<'_>,
        delta: &GeminiDelta<'_>,
    ) {
        self.clear_server_tools();
        let args = raw_arguments_to_string(delta.arguments);
        self.mark_tool_args_token(&args);
        let key = self.resolve_gemini_call_key(frame, delta.id.as_deref());
        let (prior, thought_sig, latest_thought_sig) = {
            let gem = self.dialect.gemini_mut();
            gem.streamed_calls = true;
            (
                gem.calls_by_slot.remove(&key),
                gem.thought_sig.clone(),
                gem.latest_thought_sig.clone(),
            )
        };
        let cid = delta
            .id
            .non_empty()
            .map(ToOwned::to_owned)
            .or_else(|| {
                prior
                    .as_ref()
                    .map(|a| a.call_id.clone())
                    .filter(|s| !s.is_empty())
            })
            .unwrap_or_default();
        let name = delta
            .name
            .non_empty()
            .map(ToOwned::to_owned)
            .or_else(|| {
                prior
                    .as_ref()
                    .map(|a| a.name.clone())
                    .filter(|s| !s.trim().is_empty())
            })
            .unwrap_or_default();
        let sig = first_non_empty([
            delta.thought_signature.as_deref(),
            delta.thought_signature_camel.as_deref(),
            delta.signature.as_deref(),
        ])
        .map(ToOwned::to_owned)
        .or_else(|| prior.as_ref().and_then(|a| a.thought_signature.clone()))
        .or(thought_sig)
        .or(latest_thought_sig);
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
}
