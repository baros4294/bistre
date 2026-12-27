//! Single-pass frame decoder for `OpenAI` Responses, Chat Completions, and `CustomOpenAi`.

use std::collections::BTreeSet;
use std::time::Instant;

use serde_json::Value;

use super::wire_parse::{
    first_non_empty_str, is_generic_error_frame, json_index, merge_openai_usage_block,
    merge_service_tier, opt_str,
};
use super::wire_stream::{
    CallSlotKey, DecodedFrame, OPENAI_HOSTED_TOOL_TYPES, OpenAiToolAcc, StreamState,
    is_openai_hosted_tool_type, normalize_tool_args,
};
use crate::replay_policy::ReasoningBlock;

impl StreamState {
    pub(super) fn decode_openai_frame(&mut self, val: &Value) -> DecodedFrame {
        if val
            .get("sequence_number")
            .and_then(Value::as_u64)
            .is_some_and(|seq| self.record_openai_seq(seq))
        {
            return DecodedFrame::duplicate();
        }
        let mut out = DecodedFrame::default();
        if is_generic_error_frame(val) {
            out.hard_terminal = true;
        }
        let kind = opt_str(val, "type").unwrap_or("");
        if is_openai_hosted_tool_event(kind) {
            self.mark_server_tool_observed();
        }
        if let Some(id) = val
            .pointer("/response/id")
            .or_else(|| {
                val.get("id").filter(|_| {
                    opt_str(val, "object") == Some("response") || kind.starts_with("response.")
                })
            })
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
        {
            self.out.provider_response_id = Some(id.to_owned());
        }
        merge_service_tier(
            val.pointer("/response/service_tier")
                .or_else(|| val.get("service_tier")),
            &mut self.out.usage,
        );
        if let Some(u) = val
            .get("response")
            .and_then(|r| r.get("usage"))
            .or_else(|| val.get("usage"))
        {
            merge_openai_usage_block(u, &mut self.out.usage);
        }
        match kind {
            "response.output_text.delta" => {
                out.text = opt_str(val, "delta").map(ToOwned::to_owned);
            }
            "response.reasoning_summary_text.delta" | "response.reasoning_text.delta" => {
                out.thinking = opt_str(val, "delta").map(ToOwned::to_owned);
            }
            "response.output_item.added" => self.handle_openai_item_added(val),
            "response.function_call_arguments.delta" => self.handle_openai_args_delta(val),
            "response.function_call_arguments.done" => self.handle_openai_args_done(val),
            "response.output_item.done" => self.handle_openai_item_done(val),
            "response.completed" => {
                out.mark_hard();
                self.handle_openai_completed(val);
            }
            "response.incomplete" | "response.failed" | "error" => {
                out.mark_hard();
                if let Some(outputs) = val.pointer("/response/output").and_then(Value::as_array) {
                    self.observe_openai_hosted_outputs(outputs);
                    count_openai_paid_calls(outputs, &mut self.out.usage);
                }
            }
            _ => self.decode_openai_plain_or_chat(val, &mut out),
        }
        out
    }

    pub(super) fn decode_chat_frame(&mut self, val: &Value) -> DecodedFrame {
        let mut out = DecodedFrame::default();
        if is_generic_error_frame(val) {
            out.hard_terminal = true;
        }
        if let Some(u) = val.get("usage") {
            merge_openai_usage_block(u, &mut self.out.usage);
        }
        self.decode_chat_choice(val, &mut out);
        out
    }

    fn decode_openai_plain_or_chat(&mut self, val: &Value, out: &mut DecodedFrame) {
        if matches!(
            opt_str(val, "status"),
            Some("completed" | "incomplete" | "failed")
        ) && (val.get("type").is_none()
            || val.get("output").is_some()
            || opt_str(val, "object") == Some("response"))
        {
            out.soft_terminal = true;
        }
        if let Some(outputs) = val.get("output").and_then(Value::as_array) {
            self.out.plain_json_response = true;
            self.out.final_usage_seen = true;
            self.process_openai_plain_outputs(outputs, out);
        }
        self.decode_chat_choice(val, out);
    }

    fn process_openai_plain_outputs(&mut self, outputs: &[Value], out: &mut DecodedFrame) {
        let mut paid = PaidCallCounter::default();
        let mut plain_text = String::new();
        let mut plain_thinking = String::new();
        for item in outputs {
            if opt_str(item, "type").is_some_and(is_openai_hosted_tool_type) {
                self.mark_server_tool_observed();
            }
            if paid.observe(item) {
                continue;
            }
            match opt_str(item, "type") {
                Some("message") => {
                    if let Some(parts) = item.get("content").and_then(Value::as_array) {
                        for p in parts {
                            if opt_str(p, "type") == Some("output_text")
                                && let Some(t) = opt_str(p, "text")
                            {
                                plain_text.push_str(t);
                            }
                        }
                    }
                }
                Some("reasoning") => {
                    for key in ["summary", "content"] {
                        if let Some(parts) = item.get(key).and_then(Value::as_array) {
                            for p in parts {
                                if let Some(t) = opt_str(p, "text") {
                                    plain_thinking.push_str(t);
                                }
                            }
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
            out.text = Some(plain_text);
        }
        if !plain_thinking.is_empty() {
            out.thinking = Some(plain_thinking);
        }
    }

    fn handle_openai_item_added(&mut self, val: &Value) {
        let Some(item) = val.get("item") else {
            return;
        };
        match opt_str(item, "type") {
            Some("function_call") => {
                let key = openai_call_key(val, Some(item));
                let entry = self.openai_calls_by_slot.entry(key).or_default();
                if let Some(cid) = opt_str(item, "call_id") {
                    cid.clone_into(&mut entry.call_id);
                }
                if let Some(name) = opt_str(item, "name") {
                    name.clone_into(&mut entry.name);
                }
                if let Some(args) = opt_str(item, "arguments")
                    && !args.is_empty()
                {
                    args.clone_into(&mut entry.arguments);
                }
            }
            Some(t) if is_openai_hosted_tool_type(t) => {
                self.enter_server_tool(openai_server_tool_key(val, item));
            }
            _ => {}
        }
    }

    fn handle_openai_args_delta(&mut self, val: &Value) {
        let key = openai_call_key(val, None);
        if let Some(delta) = opt_str(val, "delta") {
            if !delta.is_empty() {
                self.mark_tool_args_token(delta);
            }
            self.openai_calls_by_slot
                .entry(key)
                .or_default()
                .arguments
                .push_str(delta);
        }
    }

    fn handle_openai_args_done(&mut self, val: &Value) {
        let key = openai_call_key(val, None);
        if let Some(args) = opt_str(val, "arguments")
            && !args.is_empty()
        {
            args.clone_into(&mut self.openai_calls_by_slot.entry(key).or_default().arguments);
        }
    }

    fn handle_openai_item_done(&mut self, val: &Value) {
        let Some(item) = val.get("item") else {
            return;
        };
        let removed = match opt_str(item, "type") {
            Some(t) if is_openai_hosted_tool_type(t) => {
                self.mark_server_tool_observed();
                self.exit_server_tool(&openai_server_tool_key(val, item));
                None
            }
            Some("function_call") => {
                self.openai_streamed_calls = true;
                self.openai_calls_by_slot
                    .remove(&openai_call_key(val, Some(item)))
            }
            _ => None,
        };
        self.capture_openai_output_item(item, removed.as_ref(), false);
    }

    fn handle_openai_completed(&mut self, val: &Value) {
        self.clear_server_tools();
        self.out.final_usage_seen = true;
        if let Some(outputs) = val.pointer("/response/output").and_then(Value::as_array) {
            self.observe_openai_hosted_outputs(outputs);
            let mut paid = PaidCallCounter::default();
            for item in outputs {
                if !paid.observe(item) {
                    self.capture_openai_output_item(item, None, true);
                }
            }
            paid.apply(&mut self.out.usage);
        }
        let pending = core::mem::take(&mut self.openai_calls_by_slot);
        for (_, acc) in pending {
            self.finalize_completed_openai_tool_call(&acc.call_id, acc.name, &acc.arguments, false);
        }
    }

    fn finalize_completed_openai_tool_call(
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
        } else if serde_json::from_str::<Value>(raw_arguments.trim()).is_ok() {
            self.out.dropped_incomplete_tool_calls = true;
        } else {
            // Preserve unparseable arguments on a completed call so tool_batch
            // rejects it fail-closed with a model-visible JSON error.
            self.push_tool_call_ex(
                call_id,
                name,
                raw_arguments.to_owned(),
                None,
                is_summary_replay,
            );
        }
    }

    fn capture_openai_reasoning_item(&mut self, item: &Value) {
        let Some(enc) = opt_str(item, "encrypted_content").filter(|s| !s.is_empty()) else {
            return;
        };
        let id = opt_str(item, "id").unwrap_or("");
        if self.out.reasoning_blocks.iter().any(|b| {
            matches!(b, ReasoningBlock::OpenAiReasoning { id: existing, encrypted_content, .. }
                if (!id.is_empty() && existing == id) || encrypted_content == enc)
        }) {
            return;
        }
        let summary = item
            .get("summary")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        self.out
            .reasoning_blocks
            .push(ReasoningBlock::OpenAiReasoning {
                id: id.to_owned(),
                summary,
                encrypted_content: enc.to_owned(),
            });
    }

    fn capture_openai_output_item(
        &mut self,
        item: &Value,
        streamed_acc: Option<&OpenAiToolAcc>,
        from_completed: bool,
    ) {
        match opt_str(item, "type") {
            Some("reasoning") => self.capture_openai_reasoning_item(item),
            Some("function_call") => {
                if opt_str(item, "status").is_some_and(|s| s != "completed") {
                    if let Some(cid) = first_non_empty_str(item, &["call_id", "id"]) {
                        self.openai_calls_by_slot
                            .retain(|_, acc| acc.call_id != cid);
                    }
                    self.out.dropped_incomplete_tool_calls = true;
                    return;
                }
                let pick = |keys: &[&str], acc_fn: fn(&OpenAiToolAcc) -> &str| {
                    first_non_empty_str(item, keys)
                        .or_else(|| streamed_acc.map(acc_fn).filter(|s| !s.trim().is_empty()))
                        .unwrap_or_default()
                };
                let call_id = pick(&["call_id", "id"], |a| &a.call_id).to_owned();
                if from_completed && call_id.is_empty() && self.openai_streamed_calls {
                    return;
                }
                let name = pick(&["name"], |a| &a.name).to_owned();
                let raw_arguments = pick(&["arguments"], |a| &a.arguments);
                if !call_id.is_empty() {
                    self.openai_calls_by_slot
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

    fn decode_chat_choice(&mut self, val: &Value, out: &mut DecodedFrame) {
        if val.get("usage").is_some_and(|u| !u.is_null()) {
            self.out.final_usage_seen = true;
        }
        let Some(choice) = val.pointer("/choices/0") else {
            return;
        };
        if choice.get("finish_reason").is_some_and(|f| !f.is_null()) {
            out.soft_terminal = true;
        }
        let delta = choice.get("delta");
        let message = choice.get("message");
        if message.is_some() && delta.is_none() {
            self.out.plain_json_response = true;
        }
        if let Some(content) = delta
            .and_then(|d| opt_str(d, "content"))
            .or_else(|| message.and_then(|m| opt_str(m, "content")))
        {
            out.text = Some(content.to_owned());
        }
        let Some(holder) = delta.or(message) else {
            return;
        };
        let details = holder.get("reasoning_details").and_then(Value::as_array);
        if let Some(list) = details {
            for fragment in list {
                self.reasoning_details.push(fragment);
            }
        }
        if out.thinking.is_none() {
            let text = match opt_str(holder, "reasoning_content")
                .or_else(|| opt_str(holder, "reasoning"))
            {
                Some(plain) => plain.to_owned(),
                None => {
                    crate::reasoning_details::readable_text(details.map_or(&[][..], Vec::as_slice))
                }
            };
            if !text.is_empty() && !crate::reasoning_details::is_placeholder(&text) {
                out.thinking = Some(text);
            }
        }
        if let Some(calls) = holder.get("tool_calls").and_then(Value::as_array) {
            self.capture_chat_tool_calls(calls);
        }
    }

    fn capture_chat_tool_calls(&mut self, calls: &[Value]) {
        for (fallback_idx, call) in calls.iter().enumerate() {
            let raw_name = call.pointer("/function/name").and_then(Value::as_str);
            let raw_args = call.pointer("/function/arguments").and_then(Value::as_str);
            if let Some(args) = raw_args.filter(|s| !s.is_empty()) {
                self.mark_tool_args_token(args);
            } else if raw_name.is_some() {
                self.mark_output_chunk_at(Instant::now(), None, true, false);
            }
            let wire_idx = json_index(call, fallback_idx);
            let incoming_id = opt_str(call, "id").filter(|s| !s.is_empty());
            let incoming_name = raw_name.filter(|s| !s.is_empty());
            let slot = self.resolve_chat_tool_slot(wire_idx, incoming_id, incoming_name);
            let entry = self.chat_calls_by_index.entry(slot).or_default();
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

    fn observe_openai_hosted_outputs(&mut self, outputs: &[Value]) {
        if outputs
            .iter()
            .any(|item| opt_str(item, "type").is_some_and(is_openai_hosted_tool_type))
        {
            self.mark_server_tool_observed();
        }
    }

    fn resolve_chat_tool_slot(
        &mut self,
        wire_idx: usize,
        incoming_id: Option<&str>,
        incoming_name: Option<&str>,
    ) -> usize {
        let next_free = self
            .chat_calls_by_index
            .keys()
            .next_back()
            .map_or(0, |k| k.saturating_add(1));
        let slot = match self.chat_wire_to_slot.get(&wire_idx).copied() {
            Some(slot)
                if !self.chat_calls_by_index.get(&slot).is_some_and(|e| {
                    incoming_id.map_or_else(
                        || {
                            incoming_name.is_some()
                                && !e.name.is_empty()
                                && serde_json::from_str::<Value>(e.arguments.trim())
                                    .is_ok_and(|v| v.is_object())
                        },
                        |id| !e.call_id.is_empty() && e.call_id != id,
                    )
                }) =>
            {
                return slot;
            }
            Some(_) => next_free,
            None if self.chat_calls_by_index.contains_key(&wire_idx) => next_free,
            None => wire_idx,
        };
        self.chat_wire_to_slot.insert(wire_idx, slot);
        slot
    }
}

#[derive(Default)]
struct PaidCallCounter<'a> {
    web_searches: u64,
    containers: BTreeSet<&'a str>,
}

impl<'a> PaidCallCounter<'a> {
    fn observe(&mut self, item: &'a Value) -> bool {
        match opt_str(item, "type") {
            Some("web_search_call") => {
                self.web_searches = self.web_searches.saturating_add(1);
                true
            }
            Some("code_interpreter_call") => {
                self.containers
                    .insert(opt_str(item, "container_id").unwrap_or_default());
                true
            }
            _ => false,
        }
    }

    fn apply(&self, usage: &mut bistre_protocol::UsageMetrics) {
        usage.web_searches = self.web_searches;
        usage.code_sessions = u64::try_from(self.containers.len()).unwrap_or(u64::MAX);
    }
}

fn count_openai_paid_calls(output: &[Value], usage: &mut bistre_protocol::UsageMetrics) {
    let mut paid = PaidCallCounter::default();
    for item in output {
        paid.observe(item);
    }
    paid.apply(usage);
}

fn is_openai_hosted_tool_event(kind: &str) -> bool {
    kind.strip_prefix("response.")
        .is_some_and(|rest| OPENAI_HOSTED_TOOL_TYPES.iter().any(|t| rest.starts_with(t)))
}

fn openai_server_tool_key(frame: &Value, item: &Value) -> String {
    if let Some(id) = first_non_empty_str(item, &["id", "call_id"])
        .or_else(|| first_non_empty_str(frame, &["item_id"]))
    {
        return format!("openai:{id}");
    }
    if let Some(idx) = frame.get("output_index").and_then(Value::as_u64) {
        return format!("openai:idx:{idx}");
    }
    "openai:default".to_owned()
}

/// Ordered accumulator key of a streamed Responses function call: numeric `output_index` first,
/// else item/call ID, so parallel slots sort numerically (`0 < 1 < 2 < 10`).
fn openai_call_key(frame: &Value, item: Option<&Value>) -> CallSlotKey {
    if let Some(idx) = frame
        .get("output_index")
        .and_then(Value::as_u64)
        .and_then(|v| crate::ok_opt(usize::try_from(v)))
    {
        return CallSlotKey::Index(idx);
    }
    CallSlotKey::Id(
        item.and_then(|it| it.get("id").or_else(|| it.get("call_id")))
            .or_else(|| frame.get("item_id"))
            .and_then(Value::as_str)
            .unwrap_or("#?")
            .to_owned(),
    )
}
