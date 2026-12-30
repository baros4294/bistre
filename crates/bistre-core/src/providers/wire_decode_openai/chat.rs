//! Single-pass zero-DOM frame decoder for Chat Completions (`CustomOpenAi` and Chat fallback).

use bistre_protocol::ThinDeserialize;
use std::borrow::Cow;
use std::time::Instant;

use bistre_protocol::finish::{
    OptCode, OptStr, OptU64, WireError, error_kind_from_parts, extract_error_message,
    finish_from_chat_reason,
};
use serde_json::value::RawValue;

use super::super::wire_parse::{
    WireAnnotation, WireUsage, absorb_wire_annotation, merge_openai_usage, opt_usize_index,
};
use super::super::wire_stream::{
    DecodedFrame, ResponseFraming, StreamState, UsageCompleteness, is_valid_json_object,
};
use crate::finish::FinishKind;

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
pub(super) struct ChatChoice<'a> {
    pub(super) finish_reason: OptStr<'a>,
    delta: Option<ChatMessage<'a>>,
    message: Option<ChatMessage<'a>>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct ChatMessage<'a> {
    content: OptStr<'a>,
    reasoning_content: OptStr<'a>,
    reasoning: OptStr<'a>,
    reasoning_details: Option<Vec<&'a RawValue>>,
    tool_calls: Option<Vec<ChatToolCall<'a>>>,
    annotations: Option<Vec<WireAnnotation<'a>>>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct ChatToolCall<'a> {
    index: OptU64,
    id: OptStr<'a>,
    function: Option<ChatToolFn<'a>>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct ChatToolFn<'a> {
    name: OptStr<'a>,
    arguments: OptStr<'a>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct ChatFrame<'a> {
    #[thin_serde(rename = "type")]
    kind: OptStr<'a>,
    code: OptCode<'a>,
    status: OptStr<'a>,
    message: OptStr<'a>,
    error: Option<WireError<'a>>,
    usage: Option<WireUsage<'a>>,
    choices: Option<Vec<ChatChoice<'a>>>,
}

impl StreamState {
    pub(in crate::providers) fn decode_chat_payload<'a>(
        &mut self,
        payload: &'a str,
        is_sse_error: bool,
    ) -> Result<DecodedFrame<'a>, serde_json::Error> {
        let mut frame: ChatFrame<'a> = serde_json::from_str(payload)?;
        let mut out = DecodedFrame::default();
        let kind_opt = frame.kind.as_deref();
        if frame.error.as_ref().is_some_and(WireError::is_object)
            && kind_opt.is_none_or(|t| t == "error")
        {
            out.hard_terminal = true;
        }
        if let Some(u) = frame.usage.as_ref() {
            merge_openai_usage(u, &mut self.out.usage);
        }
        self.decode_chat_choice(
            frame.usage.is_some(),
            frame.choices.as_deref_mut(),
            &mut out,
        );
        out.finish = classify_chat_finish(&frame, is_sse_error);
        if matches!(out.finish, Some(FinishKind::Error { .. })) {
            out.error_message =
                extract_error_message(frame.error.as_ref(), None, frame.message.as_deref())
                    .map(ToOwned::to_owned);
        }
        Ok(out)
    }

    pub(super) fn decode_chat_choice<'a>(
        &mut self,
        has_usage: bool,
        choices: Option<&mut [ChatChoice<'a>]>,
        out: &mut DecodedFrame<'a>,
    ) {
        if has_usage {
            self.out.usage_completeness = UsageCompleteness::Final;
        }
        let Some(choice) = choices.and_then(|c| c.first_mut()) else {
            return;
        };
        if choice.finish_reason.as_deref().is_some() {
            out.soft_terminal = true;
        }
        let has_delta = choice.delta.is_some();
        if choice.message.is_some() && !has_delta {
            self.out.response_framing = ResponseFraming::PlainJson;
        }
        if let Some(content) = choice
            .delta
            .as_mut()
            .and_then(|d| d.content.0.take())
            .or_else(|| choice.message.as_mut().and_then(|m| m.content.0.take()))
        {
            out.text = Some(content);
        }
        let Some(holder) = choice.delta.as_mut().or(choice.message.as_mut()) else {
            return;
        };
        if let Some(anns) = holder.annotations.as_deref() {
            for ann in anns {
                absorb_wire_annotation(&mut self.grounding, ann);
            }
        }
        let plain_reasoning = holder
            .reasoning_content
            .0
            .take()
            .or_else(|| holder.reasoning.0.take());
        let need_detail_thinking = out.thinking.is_none() && plain_reasoning.is_none();
        let mut detail_thinking = String::new();
        if let Some(list) = holder.reasoning_details.as_deref() {
            let acc = self.dialect.custom_openai_mut();
            for raw in list {
                acc.reasoning_details
                    .push_raw(raw, need_detail_thinking.then_some(&mut detail_thinking));
            }
        }
        if out.thinking.is_none() {
            let text = plain_reasoning.unwrap_or(Cow::Owned(detail_thinking));
            if !text.is_empty() && !crate::reasoning_details::is_placeholder(&text) {
                out.thinking = Some(text);
            }
        }
        if let Some(calls) = holder.tool_calls.as_deref() {
            self.capture_chat_tool_calls(calls);
        }
    }

    fn capture_chat_tool_calls(&mut self, calls: &[ChatToolCall<'_>]) {
        for (fallback_idx, call) in calls.iter().enumerate() {
            let raw_name = call.function.as_ref().and_then(|f| f.name.as_deref());
            let raw_args = call.function.as_ref().and_then(|f| f.arguments.as_deref());
            if let Some(args) = raw_args.filter(|s| !s.is_empty()) {
                self.mark_tool_args_token(args);
            } else if raw_name.is_some() {
                self.mark_output_chunk_at(Instant::now(), None, true, false);
            }
            let wire_idx = opt_usize_index(call.index.get(), fallback_idx);
            let incoming_id = call.id.as_deref().filter(|s| !s.is_empty());
            let incoming_name = raw_name.filter(|s| !s.is_empty());
            let slot = self.resolve_chat_tool_slot(wire_idx, incoming_id, incoming_name);
            let entry = self
                .dialect
                .custom_openai_mut()
                .chat_calls_by_index
                .entry(slot)
                .or_default();
            if let Some(id) = incoming_id {
                id.clone_into(&mut entry.call_id);
            }
            if let Some(name) = incoming_name {
                if entry.name.is_empty() {
                    name.clone_into(&mut entry.name);
                } else if name != entry.name {
                    entry.name.push_str(name);
                }
            }
            if let Some(args) = raw_args {
                entry.arguments.push_str(args);
            }
        }
    }

    fn resolve_chat_tool_slot(
        &mut self,
        wire_idx: usize,
        incoming_id: Option<&str>,
        incoming_name: Option<&str>,
    ) -> usize {
        let acc = self.dialect.custom_openai_mut();
        let next_free = acc
            .chat_calls_by_index
            .keys()
            .next_back()
            .map_or(0, |k| k.saturating_add(1));
        let slot = match acc.chat_wire_to_slot.get(&wire_idx).copied() {
            Some(slot)
                if !acc.chat_calls_by_index.get(&slot).is_some_and(|e| {
                    incoming_id.map_or_else(
                        || {
                            incoming_name.is_some()
                                && !e.name.is_empty()
                                && is_valid_json_object(e.arguments.trim())
                        },
                        |id| !e.call_id.is_empty() && e.call_id != id,
                    )
                }) =>
            {
                return slot;
            }
            Some(_) => next_free,
            None if acc.chat_calls_by_index.contains_key(&wire_idx) => next_free,
            None => wire_idx,
        };
        acc.chat_wire_to_slot.insert(wire_idx, slot);
        slot
    }
}

fn classify_chat_finish(frame: &ChatFrame<'_>, is_sse_error: bool) -> Option<FinishKind> {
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
    frame
        .choices
        .as_deref()
        .and_then(|c| c.first())
        .and_then(|c| c.finish_reason.as_deref())
        .and_then(finish_from_chat_reason)
        .or_else(|| {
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
