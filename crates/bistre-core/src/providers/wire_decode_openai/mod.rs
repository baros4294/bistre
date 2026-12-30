//! Single-pass zero-DOM frame decoder for `OpenAI` Responses, Chat Completions, and `CustomOpenAi`.

mod chat;
mod outputs;

use bistre_protocol::ThinDeserialize;
use bistre_protocol::finish::{
    OptCode, OptStr, OptU64, WireError, error_kind_from_parts, extract_error_message,
    finish_from_chat_reason, finish_from_openai_incomplete_reason,
};
use serde_json::value::RawValue;

use super::wire_parse::{
    WireAnnotation, WireUsage, absorb_wire_annotation, merge_openai_usage, merge_service_tier_str,
};
use super::wire_stream::{
    CallSlotKey, DecodedFrame, OPENAI_HOSTED_TOOL_TYPES, ResponseFraming, StreamState,
    UsageCompleteness, assign_opt_str, is_openai_hosted_tool_type,
};
use crate::finish::FinishKind;
use chat::ChatChoice;
use outputs::{PaidCallCounter, count_openai_paid_calls};

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
pub(super) struct OpenAiContentPart<'a> {
    #[thin_serde(rename = "type")]
    pub(super) kind: OptStr<'a>,
    pub(super) text: OptStr<'a>,
    pub(super) annotations: Option<Vec<WireAnnotation<'a>>>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
pub(super) struct OpenAiOutputItem<'a> {
    #[thin_serde(rename = "type")]
    pub(super) kind: OptStr<'a>,
    pub(super) id: OptStr<'a>,
    pub(super) call_id: OptStr<'a>,
    pub(super) name: OptStr<'a>,
    pub(super) arguments: OptStr<'a>,
    pub(super) status: OptStr<'a>,
    pub(super) container_id: OptStr<'a>,
    pub(super) encrypted_content: OptStr<'a>,
    pub(super) content: Option<Vec<OpenAiContentPart<'a>>>,
    pub(super) summary: Option<Vec<&'a RawValue>>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct OpenAiIncompleteDetails<'a> {
    reason: OptStr<'a>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct OpenAiResponseObj<'a> {
    id: OptStr<'a>,
    service_tier: OptStr<'a>,
    usage: Option<WireUsage<'a>>,
    output: Option<Vec<OpenAiOutputItem<'a>>>,
    incomplete_details: Option<OpenAiIncompleteDetails<'a>>,
    error: Option<WireError<'a>>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct OpenAiFrame<'a> {
    #[thin_serde(rename = "type")]
    kind: OptStr<'a>,
    object: OptStr<'a>,
    id: OptStr<'a>,
    item_id: OptStr<'a>,
    code: OptCode<'a>,
    status: OptStr<'a>,
    message: OptStr<'a>,
    service_tier: OptStr<'a>,
    sequence_number: OptU64,
    output_index: OptU64,
    delta: OptStr<'a>,
    arguments: OptStr<'a>,
    item: Option<OpenAiOutputItem<'a>>,
    response: Option<OpenAiResponseObj<'a>>,
    usage: Option<WireUsage<'a>>,
    output: Option<Vec<OpenAiOutputItem<'a>>>,
    incomplete_details: Option<OpenAiIncompleteDetails<'a>>,
    error: Option<WireError<'a>>,
    annotations: Option<Vec<WireAnnotation<'a>>>,
    annotation: Option<WireAnnotation<'a>>,
    choices: Option<Vec<ChatChoice<'a>>>,
}

impl StreamState {
    pub(super) fn decode_openai_payload<'a>(
        &mut self,
        payload: &'a str,
        is_sse_error: bool,
    ) -> Result<DecodedFrame<'a>, serde_json::Error> {
        let mut frame: OpenAiFrame<'a> = serde_json::from_str(payload)?;
        if frame
            .sequence_number
            .get()
            .is_some_and(|seq| self.record_openai_seq(seq))
        {
            return Ok(DecodedFrame::duplicate());
        }
        let mut out = DecodedFrame::default();
        let kind_opt = frame.kind.as_deref();
        if frame.error.as_ref().is_some_and(WireError::is_object)
            && kind_opt.is_none_or(|t| t == "error")
        {
            out.hard_terminal = true;
        }
        let kind = kind_opt.unwrap_or("");
        if is_openai_hosted_tool_event(kind) {
            self.mark_server_tool_observed();
        }
        if let Some(id) = frame
            .response
            .as_ref()
            .and_then(|r| r.id.as_deref())
            .or_else(|| {
                frame.id.as_deref().filter(|_| {
                    frame.object.as_deref() == Some("response") || kind.starts_with("response.")
                })
            })
            .filter(|s| !s.is_empty())
        {
            assign_opt_str(&mut self.out.provider_response_id, id);
        }
        merge_service_tier_str(
            frame
                .response
                .as_ref()
                .and_then(|r| r.service_tier.as_deref())
                .or(frame.service_tier.as_deref()),
            &mut self.out.usage,
        );
        if let Some(u) = frame
            .response
            .as_ref()
            .and_then(|r| r.usage.as_ref())
            .or(frame.usage.as_ref())
        {
            merge_openai_usage(u, &mut self.out.usage);
        }
        if let Some(ann) = frame.annotation.as_ref() {
            absorb_wire_annotation(&mut self.grounding, ann);
        }
        if let Some(anns) = frame.annotations.as_deref() {
            for ann in anns {
                absorb_wire_annotation(&mut self.grounding, ann);
            }
        }
        match kind {
            "response.output_text.delta" => {
                out.text = frame.delta.0.take();
            }
            "response.reasoning_summary_text.delta" | "response.reasoning_text.delta" => {
                out.thinking = frame.delta.0.take();
            }
            "response.output_item.added" => self.handle_openai_item_added(&frame),
            "response.function_call_arguments.delta" => self.handle_openai_args_delta(&frame),
            "response.function_call_arguments.done" => self.handle_openai_args_done(&frame),
            "response.output_item.done" => self.handle_openai_item_done(&frame),
            "response.completed" => {
                out.mark_hard();
                self.handle_openai_completed(&frame);
            }
            "response.incomplete" | "response.failed" | "error" => {
                self.clear_server_tools();
                out.mark_hard();
                if let Some(outputs) = frame.response.as_ref().and_then(|r| r.output.as_deref()) {
                    self.observe_openai_hosted_outputs(outputs);
                    count_openai_paid_calls(outputs, &mut self.out.usage);
                }
            }
            _ => self.decode_openai_plain_or_chat(&mut frame, &mut out),
        }
        let kind = frame.kind.as_deref().unwrap_or("");
        out.finish = classify_openai_finish(&frame, kind, is_sse_error);
        if matches!(out.finish, Some(FinishKind::Error { .. })) {
            out.error_message = extract_error_message(
                frame.error.as_ref(),
                frame.response.as_ref().and_then(|r| r.error.as_ref()),
                frame.message.as_deref(),
            )
            .map(ToOwned::to_owned);
        }
        Ok(out)
    }

    fn decode_openai_plain_or_chat<'a>(
        &mut self,
        frame: &mut OpenAiFrame<'a>,
        out: &mut DecodedFrame<'a>,
    ) {
        if matches!(
            frame.status.as_deref(),
            Some("completed" | "incomplete" | "failed")
        ) && (frame.kind.as_deref().is_none()
            || frame.output.is_some()
            || frame.object.as_deref() == Some("response"))
        {
            out.soft_terminal = true;
        }
        if let Some(outputs) = frame.output.as_deref() {
            self.out.response_framing = ResponseFraming::PlainJson;
            self.out.usage_completeness = UsageCompleteness::Final;
            self.process_openai_plain_outputs(outputs, out);
        }
        self.decode_chat_choice(frame.usage.is_some(), frame.choices.as_deref_mut(), out);
    }

    fn handle_openai_item_added(&mut self, frame: &OpenAiFrame<'_>) {
        let Some(item) = frame.item.as_ref() else {
            return;
        };
        match item.kind.as_deref() {
            Some("function_call") => {
                let key = openai_call_key(frame, Some(item));
                let entry = self
                    .dialect
                    .openai_mut()
                    .calls_by_slot
                    .entry(key)
                    .or_default();
                if let Some(cid) = item.call_id.as_deref() {
                    cid.clone_into(&mut entry.call_id);
                }
                if let Some(name) = item.name.as_deref() {
                    name.clone_into(&mut entry.name);
                }
                if let Some(args) = item.arguments.non_empty() {
                    args.clone_into(&mut entry.arguments);
                }
            }
            Some(t) if is_openai_hosted_tool_type(t) => {
                self.enter_server_tool(openai_server_tool_key(frame, item));
            }
            _ => {}
        }
    }

    fn handle_openai_args_delta(&mut self, frame: &OpenAiFrame<'_>) {
        let key = openai_call_key(frame, None);
        if let Some(delta) = frame.delta.as_deref() {
            if !delta.is_empty() {
                self.mark_tool_args_token(delta);
            }
            self.dialect
                .openai_mut()
                .calls_by_slot
                .entry(key)
                .or_default()
                .arguments
                .push_str(delta);
        }
    }

    fn handle_openai_args_done(&mut self, frame: &OpenAiFrame<'_>) {
        let key = openai_call_key(frame, None);
        if let Some(args) = frame.arguments.non_empty() {
            args.clone_into(
                &mut self
                    .dialect
                    .openai_mut()
                    .calls_by_slot
                    .entry(key)
                    .or_default()
                    .arguments,
            );
        }
    }

    fn handle_openai_item_done(&mut self, frame: &OpenAiFrame<'_>) {
        let Some(item) = frame.item.as_ref() else {
            return;
        };
        self.absorb_openai_item_grounding(item);
        let removed = match item.kind.as_deref() {
            Some(t) if is_openai_hosted_tool_type(t) => {
                self.mark_server_tool_observed();
                self.exit_server_tool(&openai_server_tool_key(frame, item));
                None
            }
            Some("function_call") => {
                let acc = self.dialect.openai_mut();
                acc.streamed_calls = true;
                acc.calls_by_slot
                    .remove(&openai_call_key(frame, Some(item)))
            }
            _ => None,
        };
        self.capture_openai_output_item(item, removed.as_ref(), false);
    }

    fn handle_openai_completed(&mut self, frame: &OpenAiFrame<'_>) {
        self.clear_server_tools();
        self.out.usage_completeness = UsageCompleteness::Final;
        if let Some(outputs) = frame.response.as_ref().and_then(|r| r.output.as_deref()) {
            self.observe_openai_hosted_outputs(outputs);
            let mut paid = PaidCallCounter::default();
            for item in outputs {
                self.absorb_openai_item_grounding(item);
                if !paid.observe(item) {
                    self.capture_openai_output_item(item, None, true);
                }
            }
            paid.apply(&mut self.out.usage);
        }
        let pending = core::mem::take(&mut self.dialect.openai_mut().calls_by_slot);
        for (_, acc) in pending {
            self.finalize_completed_openai_tool_call(&acc.call_id, acc.name, &acc.arguments, false);
        }
    }
}

fn is_openai_hosted_tool_event(kind: &str) -> bool {
    kind.strip_prefix("response.")
        .is_some_and(|rest| OPENAI_HOSTED_TOOL_TYPES.iter().any(|t| rest.starts_with(t)))
}

fn openai_server_tool_key(frame: &OpenAiFrame<'_>, item: &OpenAiOutputItem<'_>) -> String {
    if let Some(id) = item
        .id
        .non_empty()
        .or_else(|| item.call_id.non_empty())
        .or_else(|| frame.item_id.non_empty())
    {
        return format!("openai:{id}");
    }
    if let Some(idx) = frame.output_index.get() {
        return format!("openai:idx:{idx}");
    }
    "openai:default".to_owned()
}

fn openai_call_key(frame: &OpenAiFrame<'_>, item: Option<&OpenAiOutputItem<'_>>) -> CallSlotKey {
    if let Some(idx) = frame
        .output_index
        .get()
        .and_then(|v| crate::ok_opt(usize::try_from(v)))
    {
        return CallSlotKey::Index(idx);
    }
    CallSlotKey::Id(
        item.and_then(|it| it.id.as_deref().or(it.call_id.as_deref()))
            .or(frame.item_id.as_deref())
            .unwrap_or("#?")
            .to_owned(),
    )
}

fn classify_openai_finish(
    frame: &OpenAiFrame<'_>,
    kind: &str,
    is_sse_error: bool,
) -> Option<FinishKind> {
    if let Some(err) = frame.error.as_ref().filter(|e| e.is_present_error())
        && frame
            .kind
            .as_deref()
            .is_none_or(|t| matches!(t, "error" | "response.error"))
    {
        return Some(err.to_finish_kind());
    }
    let failed_err = || {
        frame
            .response
            .as_ref()
            .and_then(|r| r.error.as_ref())
            .or(frame.error.as_ref())
            .map_or_else(
                || {
                    error_kind_from_parts(
                        frame.kind.as_deref(),
                        frame.code.as_deref(),
                        frame.status.as_deref(),
                    )
                },
                WireError::to_finish_kind,
            )
    };
    if kind == "response.error" {
        return Some(failed_err());
    }
    let chat = || {
        frame
            .choices
            .as_deref()
            .and_then(|c| c.first())
            .and_then(|c| c.finish_reason.as_deref())
            .and_then(finish_from_chat_reason)
    };
    let finish = match kind {
        "response.completed" => Some(FinishKind::Stop),
        "response.incomplete" => Some(finish_from_openai_incomplete_reason(
            frame
                .response
                .as_ref()
                .and_then(|r| r.incomplete_details.as_ref())
                .and_then(|d| d.reason.as_deref()),
        )),
        "response.failed" => Some(failed_err()),
        "" if frame.output.is_some() || frame.status.as_deref().is_some() => {
            match frame.status.as_deref() {
                Some("completed") => Some(FinishKind::Stop),
                Some("incomplete") => Some(finish_from_openai_incomplete_reason(
                    frame
                        .incomplete_details
                        .as_ref()
                        .and_then(|d| d.reason.as_deref()),
                )),
                Some("failed") => Some(frame.error.as_ref().filter(|e| e.is_object()).map_or_else(
                    || FinishKind::Error {
                        retryable: true,
                        code: "failed".to_owned(),
                    },
                    WireError::to_finish_kind,
                )),
                _ => chat(),
            }
        }
        _ => chat(),
    };
    finish.or_else(|| is_sse_error.then(failed_err))
}
