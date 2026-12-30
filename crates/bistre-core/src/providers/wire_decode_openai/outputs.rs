//! `OpenAI` Responses output item, reasoning block, tool call, and paid-call decoding (zero-DOM).

use bistre_protocol::ThinDeserialize;
use std::borrow::Cow;
use std::collections::BTreeSet;

use bistre_protocol::finish::OptStr;

use super::super::wire_parse::absorb_wire_annotation;
use super::super::wire_stream::{
    DecodedFrame, OpenAiToolAcc, StreamState, is_openai_hosted_tool_type, is_valid_json,
    normalize_tool_args,
};
use super::OpenAiOutputItem;
use crate::replay_policy::{RawJsonValue, ReasoningBlock};

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct OpenAiTextLeaf<'a> {
    text: OptStr<'a>,
}

impl StreamState {
    pub(super) fn process_openai_plain_outputs(
        &mut self,
        outputs: &[OpenAiOutputItem<'_>],
        out: &mut DecodedFrame<'_>,
    ) {
        let mut paid = PaidCallCounter::default();
        let mut plain_text = String::new();
        let mut plain_thinking = String::new();
        for item in outputs {
            if item.kind.as_deref().is_some_and(is_openai_hosted_tool_type) {
                self.mark_server_tool_observed();
            }
            if paid.observe(item) {
                continue;
            }
            match item.kind.as_deref() {
                Some("message") => {
                    for p in item.content.as_deref().unwrap_or(&[]) {
                        for ann in p.annotations.as_deref().unwrap_or(&[]) {
                            absorb_wire_annotation(&mut self.grounding, ann);
                        }
                        if p.kind.as_deref() == Some("output_text")
                            && let Some(t) = p.text.as_deref()
                        {
                            plain_text.push_str(t);
                        }
                    }
                }
                Some("reasoning") => {
                    for raw in item.summary.as_deref().unwrap_or(&[]) {
                        if let Ok(leaf) = serde_json::from_str::<OpenAiTextLeaf<'_>>(raw.get())
                            && let Some(t) = leaf.text.as_deref()
                        {
                            plain_thinking.push_str(t);
                        }
                    }
                    for p in item.content.as_deref().unwrap_or(&[]) {
                        if let Some(t) = p.text.as_deref() {
                            plain_thinking.push_str(t);
                        }
                    }
                    self.capture_openai_reasoning_item(item);
                }
                Some("function_call") => self.capture_openai_output_item(item, None, false),
                _ => {}
            }
        }
        paid.apply(&mut self.out.usage);
        if !plain_text.is_empty() {
            out.text = Some(Cow::Owned(plain_text));
        }
        if !plain_thinking.is_empty() {
            out.thinking = Some(Cow::Owned(plain_thinking));
        }
    }

    pub(super) fn absorb_openai_item_grounding(&mut self, item: &OpenAiOutputItem<'_>) {
        for p in item.content.as_deref().unwrap_or(&[]) {
            for ann in p.annotations.as_deref().unwrap_or(&[]) {
                absorb_wire_annotation(&mut self.grounding, ann);
            }
        }
    }

    pub(super) fn finalize_completed_openai_tool_call(
        &mut self,
        call_id: &str,
        name: String,
        raw_arguments: &str,
        is_summary_replay: bool,
    ) {
        if name.trim().is_empty() {
            self.out.dropped_incomplete_tool_calls = true;
        } else if let Some(valid) = normalize_tool_args(raw_arguments) {
            self.push_tool_call_ex(call_id, name, valid, None, is_summary_replay);
        } else if is_valid_json(raw_arguments.trim()) {
            self.out.dropped_incomplete_tool_calls = true;
        } else {
            self.push_tool_call_ex(
                call_id,
                name,
                raw_arguments.to_owned(),
                None,
                is_summary_replay,
            );
        }
    }

    pub(super) fn capture_openai_reasoning_item(&mut self, item: &OpenAiOutputItem<'_>) {
        let Some(enc) = item.encrypted_content.non_empty() else {
            return;
        };
        let id = item.id.as_deref().unwrap_or("");
        if self.out.reasoning_blocks.iter().any(|b| {
            matches!(b, ReasoningBlock::OpenAiReasoning { id: existing, encrypted_content, .. }
                if (!id.is_empty() && existing == id) || encrypted_content == enc)
        }) {
            return;
        }
        let summary: Vec<RawJsonValue> = item
            .summary
            .as_deref()
            .unwrap_or(&[])
            .iter()
            .map(|raw| RawJsonValue::from_raw_ref(raw))
            .collect();
        self.out
            .reasoning_blocks
            .push(ReasoningBlock::OpenAiReasoning {
                id: id.to_owned(),
                summary,
                encrypted_content: enc.to_owned(),
            });
    }

    pub(super) fn capture_openai_output_item(
        &mut self,
        item: &OpenAiOutputItem<'_>,
        streamed_acc: Option<&OpenAiToolAcc>,
        from_completed: bool,
    ) {
        match item.kind.as_deref() {
            Some("reasoning") => self.capture_openai_reasoning_item(item),
            Some("function_call") => {
                if item.status.as_deref().is_some_and(|s| s != "completed") {
                    if let Some(cid) = item.call_id.non_empty().or_else(|| item.id.non_empty()) {
                        self.dialect
                            .openai_mut()
                            .calls_by_slot
                            .retain(|_, acc| acc.call_id != cid);
                    }
                    self.out.dropped_incomplete_tool_calls = true;
                    return;
                }
                let call_id = item
                    .call_id
                    .non_empty()
                    .or_else(|| item.id.non_empty())
                    .or_else(|| {
                        streamed_acc
                            .map(|a| a.call_id.as_str())
                            .filter(|s| !s.trim().is_empty())
                    })
                    .unwrap_or_default()
                    .to_owned();
                if from_completed && call_id.is_empty() && self.dialect.openai_mut().streamed_calls
                {
                    return;
                }
                let name = item
                    .name
                    .non_empty()
                    .or_else(|| {
                        streamed_acc
                            .map(|a| a.name.as_str())
                            .filter(|s| !s.trim().is_empty())
                    })
                    .unwrap_or_default()
                    .to_owned();
                let raw_arguments = item
                    .arguments
                    .non_empty()
                    .or_else(|| {
                        streamed_acc
                            .map(|a| a.arguments.as_str())
                            .filter(|s| !s.trim().is_empty())
                    })
                    .unwrap_or_default();
                if !call_id.is_empty() {
                    self.dialect
                        .openai_mut()
                        .calls_by_slot
                        .retain(|_, acc| acc.call_id != call_id);
                }
                self.finalize_completed_openai_tool_call(
                    &call_id,
                    name,
                    raw_arguments,
                    from_completed,
                );
            }
            _ => {}
        }
    }

    pub(super) fn observe_openai_hosted_outputs(&mut self, outputs: &[OpenAiOutputItem<'_>]) {
        if outputs
            .iter()
            .any(|item| item.kind.as_deref().is_some_and(is_openai_hosted_tool_type))
        {
            self.mark_server_tool_observed();
        }
    }
}

#[derive(Default)]
pub(super) struct PaidCallCounter<'a> {
    web_searches: u64,
    containers: BTreeSet<&'a str>,
}

impl<'a> PaidCallCounter<'a> {
    pub(super) fn observe(&mut self, item: &'a OpenAiOutputItem<'a>) -> bool {
        match item.kind.as_deref() {
            Some("web_search_call") => {
                self.web_searches = self.web_searches.saturating_add(1);
                true
            }
            Some("code_interpreter_call") => {
                self.containers
                    .insert(item.container_id.as_deref().unwrap_or_default());
                true
            }
            _ => false,
        }
    }

    pub(super) fn apply(&self, usage: &mut bistre_protocol::UsageMetrics) {
        usage.web_searches = self.web_searches;
        usage.code_sessions = u64::try_from(self.containers.len()).unwrap_or(u64::MAX);
    }
}

pub(super) fn count_openai_paid_calls(
    output: &[OpenAiOutputItem<'_>],
    usage: &mut bistre_protocol::UsageMetrics,
) {
    let mut paid = PaidCallCounter::default();
    for item in output {
        paid.observe(item);
    }
    paid.apply(usage);
}
