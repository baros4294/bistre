//! Single-pass zero-DOM frame decoder for Google Gemini Interactions and classic `generateContent`.

mod classic;
mod interactions;
mod items;
mod partial_args;

#[cfg(test)]
mod tests;

use std::borrow::Cow;

use bistre_protocol::finish::{
    OptCode, OptStr, OptU64, WireError, error_kind_from_parts, extract_error_message,
    finish_from_gemini_interaction_status, finish_from_gemini_reason,
};
use serde::Deserialize;

#[cfg(test)]
pub(crate) use partial_args::apply_gemini_partial_entry;

use super::wire_parse::{WireUsage, merge_gemini_usage, merge_service_tier_str};
use super::wire_stream::{DecodedFrame, StreamState, assign_opt_str};
use crate::finish::FinishKind;
use crate::replay_policy::ReasoningBlock;
use classic::GeminiCandidate;
use items::{GeminiDelta, GeminiStep};

#[derive(Default, Deserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct GeminiInteraction<'a> {
    id: OptStr<'a>,
    service_tier: OptStr<'a>,
    status: OptStr<'a>,
    usage: Option<WireUsage<'a>>,
    steps: Option<Vec<GeminiStep<'a>>>,
    outputs: Option<Vec<GeminiStep<'a>>>,
    error: Option<WireError<'a>>,
}

#[derive(Default, Deserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct GeminiFrame<'a> {
    #[serde(rename = "type")]
    kind: OptStr<'a>,
    code: OptCode<'a>,
    message: OptStr<'a>,
    event_type: OptStr<'a>,
    event_id: OptStr<'a>,
    id: OptStr<'a>,
    interaction_id: OptStr<'a>,
    step_id: OptStr<'a>,
    index: OptU64,
    service_tier: OptStr<'a>,
    status: OptStr<'a>,
    error: Option<WireError<'a>>,
    interaction: Option<GeminiInteraction<'a>>,
    #[serde(rename = "usageMetadata")]
    usage_metadata_camel: Option<WireUsage<'a>>,
    usage_metadata: Option<WireUsage<'a>>,
    usage: Option<WireUsage<'a>>,
    step: Option<GeminiStep<'a>>,
    content: Option<GeminiStep<'a>>,
    delta: Option<GeminiDelta<'a>>,
    steps: Option<Vec<GeminiStep<'a>>>,
    outputs: Option<Vec<GeminiStep<'a>>>,
    candidates: Option<Vec<GeminiCandidate<'a>>>,
}

pub(super) fn dedup_gemini_delta<'a>(
    streamed: &mut String,
    incoming: Cow<'a, str>,
    is_summary: bool,
) -> Option<Cow<'a, str>> {
    if !is_summary || streamed.is_empty() {
        streamed.push_str(&incoming);
        return Some(incoming);
    }
    incoming
        .strip_prefix(streamed.as_str())
        .filter(|s| !s.is_empty())
        .map(|s| {
            streamed.push_str(s);
            Cow::Owned(s.to_owned())
        })
}

impl StreamState {
    pub(super) fn record_gemini_event_id(&mut self, ev_id: &str) -> bool {
        if self
            .dialect
            .gemini_mut()
            .seen_event_ids
            .insert_or_duplicate(ev_id)
        {
            return true;
        }
        assign_opt_str(&mut self.out.last_event_id, ev_id);
        false
    }

    pub(super) fn decode_gemini_payload<'a>(
        &mut self,
        payload: &'a str,
        is_sse_error: bool,
    ) -> Result<DecodedFrame<'a>, serde_json::Error> {
        let mut frame: GeminiFrame<'a> = serde_json::from_str(payload)?;
        let event_type_opt = frame.event_type.as_deref();
        if event_type_opt.is_some()
            && let Some(ev_id) = frame
                .event_id
                .as_deref()
                .filter(|s| !s.is_empty())
                .or_else(|| frame.id.as_deref().filter(|s| !s.is_empty()))
            && self.record_gemini_event_id(ev_id)
        {
            return Ok(DecodedFrame::duplicate());
        }
        let mut out = DecodedFrame::default();
        if frame.error.as_ref().is_some_and(WireError::is_object)
            && frame.kind.as_deref().is_none_or(|t| t == "error")
        {
            out.hard_terminal = true;
        }
        if let Some(id) = frame
            .interaction
            .as_ref()
            .and_then(|i| i.id.as_deref())
            .or(frame.interaction_id.as_deref())
            .or_else(|| {
                event_type_opt
                    .is_none()
                    .then(|| frame.id.as_deref())
                    .flatten()
            })
            .filter(|s| !s.is_empty())
        {
            assign_opt_str(&mut self.out.provider_response_id, id);
        }
        merge_service_tier_str(
            frame
                .interaction
                .as_ref()
                .and_then(|i| i.service_tier.as_deref())
                .or(frame.service_tier.as_deref()),
            &mut self.out.usage,
        );
        if let Some(u) = frame
            .usage_metadata_camel
            .as_ref()
            .or(frame.usage_metadata.as_ref())
            .or_else(|| frame.interaction.as_ref().and_then(|i| i.usage.as_ref()))
            .or(frame.usage.as_ref())
        {
            merge_gemini_usage(u, &mut self.out.usage);
        }
        if event_type_opt.is_none()
            && matches!(
                frame.status.as_deref(),
                Some("completed" | "requires_action" | "incomplete" | "failed")
            )
        {
            out.soft_terminal = true;
        }
        let event_type = event_type_opt.unwrap_or("");
        let mut drain_pending_calls = false;
        match event_type {
            "step.start" | "content.start" => {
                self.decode_gemini_step_start(&frame, event_type == "step.start", &mut out);
            }
            "step.stop" | "content.stop" => self.capture_gemini_step_stop(&frame),
            "step.delta" | "content.delta" => self.decode_gemini_step_delta(&mut frame, &mut out),
            "interaction.completed" | "interaction.complete" | "interaction.requires_action" => {
                out.mark_hard();
                self.clear_server_tools();
                self.flush_gemini_thought_block();
                drain_pending_calls = true;
            }
            "interaction.failed"
            | "interaction.incomplete"
            | "interaction.requires_continuation"
            | "error" => {
                self.clear_server_tools();
                out.mark_hard();
            }
            _ => {}
        }
        let event_type = frame.event_type.as_deref().unwrap_or("");
        self.decode_gemini_summary_and_classic(&frame, event_type, &mut out);
        if drain_pending_calls {
            let pending = core::mem::take(&mut self.dialect.gemini_mut().calls_by_slot);
            for (_, acc) in pending {
                self.promote_gemini_call_acc(acc);
            }
        }
        out.finish = classify_gemini_finish(&frame, is_sse_error);
        if matches!(out.finish, Some(FinishKind::Error { .. })) {
            out.error_message = extract_error_message(
                frame.error.as_ref(),
                frame.interaction.as_ref().and_then(|i| i.error.as_ref()),
                frame.message.as_deref(),
            )
            .map(ToOwned::to_owned);
        }
        Ok(out)
    }

    fn decode_gemini_summary_and_classic<'a>(
        &mut self,
        frame: &GeminiFrame<'a>,
        event_type: &str,
        out: &mut DecodedFrame<'a>,
    ) {
        let steps_slice = frame
            .interaction
            .as_ref()
            .and_then(|i| i.steps.as_deref().or(i.outputs.as_deref()))
            .or(frame.steps.as_deref())
            .or(frame.outputs.as_deref());
        let is_delta_ev = matches!(
            event_type,
            "step.start" | "step.delta" | "content.start" | "content.delta"
        );
        if !is_delta_ev && steps_slice.is_some() {
            out.is_gemini_summary = true;
        }
        if let Some(items) = steps_slice {
            self.decode_gemini_interaction_items(items, out);
        }
        let has_usage_meta = frame.usage_metadata_camel.is_some() || frame.usage_metadata.is_some();
        if let Some(cand) = frame.candidates.as_deref().and_then(|c| c.first()) {
            self.decode_gemini_candidate(has_usage_meta, cand, out);
        }
    }

    pub(super) fn finalize_gemini_state(&mut self) {
        self.flush_gemini_thought_block();
        let (text_sig, signatures, dropped_calls) = {
            let gem = self.dialect.gemini_mut();
            let text_sig = gem.text_sig.take();
            let signatures = core::mem::take(&mut gem.picture_sigs);
            let dropped = !gem.calls_by_slot.is_empty() || gem.classic_partial_call.is_some();
            if dropped {
                gem.calls_by_slot.clear();
                gem.classic_partial_call = None;
            }
            (text_sig, signatures, dropped)
        };
        if let Some(signature) = text_sig {
            self.out
                .reasoning_blocks
                .push(ReasoningBlock::GeminiTextSignature { signature });
        }
        if !signatures.is_empty() {
            self.out
                .reasoning_blocks
                .push(ReasoningBlock::GeminiPictureSignatures { signatures });
        }
        if dropped_calls {
            self.out.dropped_incomplete_tool_calls = true;
        }
    }

    /// Flushes any buffered Gemini thought text/signature into `reasoning_blocks` in arrival order,
    /// preserving `latest_thought_sig` for subsequent function calls in the same turn.
    pub(crate) fn flush_gemini_thought_block(&mut self) {
        let (text, signature) = {
            let gem = self.dialect.gemini_mut();
            if let Some(ref sig) = gem.thought_sig {
                gem.latest_thought_sig = Some(sig.clone());
            }
            if gem.thought_buf.is_empty() && gem.thought_sig.is_none() {
                return;
            }
            (
                core::mem::take(&mut gem.thought_buf),
                gem.thought_sig.take(),
            )
        };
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

fn classify_gemini_finish(frame: &GeminiFrame<'_>, is_sse_error: bool) -> Option<FinishKind> {
    if let Some(err) = frame.error.as_ref().filter(|e| e.is_present_error())
        && frame
            .kind
            .as_deref()
            .is_none_or(|t| matches!(t, "error" | "response.error"))
    {
        return Some(err.to_finish_kind());
    }
    if frame.kind.as_deref() == Some("response.error") {
        return Some(frame.error.as_ref().map_or_else(
            || {
                error_kind_from_parts(
                    frame.kind.as_deref(),
                    frame.code.as_deref(),
                    frame.status.as_deref(),
                )
            },
            WireError::to_finish_kind,
        ));
    }
    let finish = if let Some(reason) = frame
        .candidates
        .as_deref()
        .and_then(|c| c.first())
        .and_then(|c| c.finish_reason.as_deref())
        .and_then(finish_from_gemini_reason)
    {
        Some(reason)
    } else if frame
        .interaction
        .as_ref()
        .and_then(|i| i.status.as_deref())
        .or(frame.status.as_deref())
        .is_some_and(|s| s.eq_ignore_ascii_case("requires_continuation"))
        || frame.event_type.as_deref() == Some("interaction.requires_continuation")
    {
        Some(FinishKind::Continuation)
    } else {
        let err = frame
            .interaction
            .as_ref()
            .and_then(|i| i.error.as_ref())
            .or(frame.error.as_ref());
        match frame.event_type.as_deref() {
            Some("interaction.completed" | "interaction.complete") => {
                match frame.interaction.as_ref().and_then(|i| i.status.as_deref()) {
                    Some("requires_action") => Some(FinishKind::ToolUse),
                    Some("incomplete") => Some(FinishKind::Length),
                    _ => Some(FinishKind::Stop),
                }
            }
            Some("interaction.requires_action") => Some(FinishKind::ToolUse),
            Some("interaction.incomplete") => Some(FinishKind::Length),
            Some("interaction.failed") => {
                finish_from_gemini_interaction_status(Some("failed"), err)
            }
            None if frame.outputs.is_some() || frame.status.as_deref().is_some() => {
                finish_from_gemini_interaction_status(frame.status.as_deref(), err)
            }
            _ => None,
        }
    };
    finish.or_else(|| {
        is_sse_error.then(|| {
            frame.error.as_ref().map_or_else(
                || {
                    error_kind_from_parts(
                        frame.kind.as_deref(),
                        frame.code.as_deref(),
                        frame.status.as_deref(),
                    )
                },
                WireError::to_finish_kind,
            )
        })
    })
}
