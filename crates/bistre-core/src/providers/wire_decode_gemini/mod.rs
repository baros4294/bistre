//! Single-pass frame decoder for Google Gemini Interactions and classic `generateContent`.

mod classic;
mod interactions;
mod partial_args;

#[cfg(test)]
mod tests;

use serde_json::Value;

#[cfg(test)]
pub(crate) use partial_args::apply_gemini_partial_entry;

use super::wire_parse::{
    first_non_empty_str, is_generic_error_frame, merge_gemini_usage_block, merge_service_tier,
    opt_str,
};
use super::wire_stream::{DecodedFrame, StreamState};
use crate::replay_policy::ReasoningBlock;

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
        let mut drain_pending_calls = false;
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
                drain_pending_calls = true;
            }
            "interaction.failed"
            | "interaction.incomplete"
            | "interaction.requires_continuation"
            | "error" => out.mark_hard(),
            _ => {}
        }
        self.decode_gemini_summary_and_classic(val, event_type, &mut out);
        if drain_pending_calls {
            let pending = core::mem::take(&mut self.gemini_calls_by_slot);
            for (_, acc) in pending {
                self.promote_gemini_call_acc(acc);
            }
        }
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
}
