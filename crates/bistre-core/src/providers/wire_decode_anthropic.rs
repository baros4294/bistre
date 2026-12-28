//! Single-pass zero-DOM frame decoder for Anthropic Messages SSE and plain-JSON responses.

use std::borrow::Cow;

use bistre_protocol::MapDeserialize;
use bistre_protocol::finish::{
    OptCode, OptStr, OptU64, WireError, error_kind_from_parts, extract_error_message,
    finish_from_anthropic_stop_reason,
};
use serde::Deserialize;
use serde::de::IgnoredAny;
use serde_json::value::RawValue;

use super::wire_parse::{
    WireAnnotation, WireUsage, absorb_wire_annotation, is_non_empty_json_object,
    merge_anthropic_usage, opt_usize_index,
};
use super::wire_stream::{
    AnthropicBlockAcc, DecodedFrame, ResponseFraming, StreamState, UsageCompleteness,
};
use crate::finish::FinishKind;
use crate::replay_policy::ReasoningBlock;

#[derive(Default, MapDeserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct AnthropicMessageStart<'a> {
    id: OptStr<'a>,
    speed: OptStr<'a>,
    usage: Option<WireUsage<'a>>,
}

enum AnthropicBlockContent<'a> {
    Text(Cow<'a, str>),
    Items(Vec<WireAnnotation<'a>>),
    Other(IgnoredAny),
}

impl<'de: 'a, 'a> Deserialize<'de> for AnthropicBlockContent<'a> {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct BlockContentVisitor;
        impl<'de> serde::de::Visitor<'de> for BlockContentVisitor {
            type Value = AnthropicBlockContent<'de>;

            fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str("a string, annotation array, or ignored JSON value")
            }

            fn visit_borrowed_str<E: serde::de::Error>(
                self,
                v: &'de str,
            ) -> Result<Self::Value, E> {
                Ok(AnthropicBlockContent::Text(Cow::Borrowed(v)))
            }

            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(AnthropicBlockContent::Text(Cow::Owned(v.to_owned())))
            }

            fn visit_string<E: serde::de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(AnthropicBlockContent::Text(Cow::Owned(v)))
            }

            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                let mut items = Vec::new();
                while let Some(item) = seq.next_element::<WireAnnotation<'de>>()? {
                    items.push(item);
                }
                Ok(AnthropicBlockContent::Items(items))
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(AnthropicBlockContent::Other(IgnoredAny))
            }

            fn visit_bool<E: serde::de::Error>(self, _v: bool) -> Result<Self::Value, E> {
                Ok(AnthropicBlockContent::Other(IgnoredAny))
            }

            fn visit_i64<E: serde::de::Error>(self, _v: i64) -> Result<Self::Value, E> {
                Ok(AnthropicBlockContent::Other(IgnoredAny))
            }

            fn visit_u64<E: serde::de::Error>(self, _v: u64) -> Result<Self::Value, E> {
                Ok(AnthropicBlockContent::Other(IgnoredAny))
            }

            fn visit_f64<E: serde::de::Error>(self, _v: f64) -> Result<Self::Value, E> {
                Ok(AnthropicBlockContent::Other(IgnoredAny))
            }

            fn visit_none<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(AnthropicBlockContent::Other(IgnoredAny))
            }

            fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(AnthropicBlockContent::Other(IgnoredAny))
            }
        }
        deserializer.deserialize_any(BlockContentVisitor)
    }
}

#[derive(Default, MapDeserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct AnthropicContentBlock<'a> {
    #[serde(rename = "type")]
    kind: OptStr<'a>,
    id: OptStr<'a>,
    name: OptStr<'a>,
    text: OptStr<'a>,
    thinking: OptStr<'a>,
    signature: OptStr<'a>,
    data: OptStr<'a>,
    tool_use_id: OptStr<'a>,
    content: Option<AnthropicBlockContent<'a>>,
    input: Option<&'a RawValue>,
    citations: Option<Vec<WireAnnotation<'a>>>,
}

#[derive(Default, MapDeserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct AnthropicDelta<'a> {
    #[serde(rename = "type")]
    kind: OptStr<'a>,
    text: OptStr<'a>,
    thinking: OptStr<'a>,
    signature: OptStr<'a>,
    partial_json: OptStr<'a>,
    content: OptStr<'a>,
    stop_reason: OptStr<'a>,
    citation: Option<WireAnnotation<'a>>,
    citations: Option<Vec<WireAnnotation<'a>>>,
}

#[derive(Default, MapDeserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct AnthropicFrame<'a> {
    #[serde(rename = "type")]
    kind: OptStr<'a>,
    code: OptCode<'a>,
    status: OptStr<'a>,
    id: OptStr<'a>,
    speed: OptStr<'a>,
    index: OptU64,
    stop_reason: OptStr<'a>,
    message: Option<AnthropicMessageField<'a>>,
    usage: Option<WireUsage<'a>>,
    content_block: Option<AnthropicContentBlock<'a>>,
    delta: Option<AnthropicDelta<'a>>,
    content: Option<Vec<AnthropicContentBlock<'a>>>,
    error: Option<WireError<'a>>,
}

enum AnthropicMessageField<'a> {
    Start(Box<AnthropicMessageStart<'a>>),
    Text(Cow<'a, str>),
    Other(IgnoredAny),
}

impl<'de: 'a, 'a> Deserialize<'de> for AnthropicMessageField<'a> {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct MessageFieldVisitor;
        impl<'de> serde::de::Visitor<'de> for MessageFieldVisitor {
            type Value = AnthropicMessageField<'de>;

            fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str("a message_start object, string, or ignored JSON value")
            }

            fn visit_borrowed_str<E: serde::de::Error>(
                self,
                v: &'de str,
            ) -> Result<Self::Value, E> {
                Ok(AnthropicMessageField::Text(Cow::Borrowed(v)))
            }

            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(AnthropicMessageField::Text(Cow::Owned(v.to_owned())))
            }

            fn visit_string<E: serde::de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(AnthropicMessageField::Text(Cow::Owned(v)))
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                map: A,
            ) -> Result<Self::Value, A::Error> {
                AnthropicMessageStart::deserialize(serde::de::value::MapAccessDeserializer::new(
                    map,
                ))
                .map(|m| AnthropicMessageField::Start(Box::new(m)))
            }

            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(AnthropicMessageField::Other(IgnoredAny))
            }

            fn visit_bool<E: serde::de::Error>(self, _v: bool) -> Result<Self::Value, E> {
                Ok(AnthropicMessageField::Other(IgnoredAny))
            }

            fn visit_i64<E: serde::de::Error>(self, _v: i64) -> Result<Self::Value, E> {
                Ok(AnthropicMessageField::Other(IgnoredAny))
            }

            fn visit_u64<E: serde::de::Error>(self, _v: u64) -> Result<Self::Value, E> {
                Ok(AnthropicMessageField::Other(IgnoredAny))
            }

            fn visit_f64<E: serde::de::Error>(self, _v: f64) -> Result<Self::Value, E> {
                Ok(AnthropicMessageField::Other(IgnoredAny))
            }

            fn visit_none<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(AnthropicMessageField::Other(IgnoredAny))
            }

            fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(AnthropicMessageField::Other(IgnoredAny))
            }
        }
        deserializer.deserialize_any(MessageFieldVisitor)
    }
}

fn anthropic_server_tool_key(id: Option<&str>, idx: usize) -> String {
    match id.filter(|s| !s.is_empty()) {
        Some(id) => format!("anthropic:{id}"),
        None => format!("anthropic:idx:{idx}"),
    }
}

impl StreamState {
    pub(super) fn decode_anthropic_payload(
        &mut self,
        payload: &str,
        is_sse_error: bool,
    ) -> Result<DecodedFrame, serde_json::Error> {
        let frame: AnthropicFrame<'_> = serde_json::from_str(payload)?;
        let mut out = DecodedFrame::default();
        let kind_opt = frame.kind.as_deref();
        if frame.error.as_ref().is_some_and(WireError::is_object)
            && kind_opt.is_none_or(|t| t == "error")
        {
            out.hard_terminal = true;
        }
        let msg_start = match frame.message.as_ref() {
            Some(AnthropicMessageField::Start(m)) => Some(m.as_ref()),
            _ => None,
        };
        let top_msg_str = match frame.message.as_ref() {
            Some(AnthropicMessageField::Text(s)) => Some(s.as_ref()),
            _ => None,
        };
        if msg_start
            .and_then(|m| m.speed.as_deref())
            .or(frame.speed.as_deref())
            .is_some_and(|s| s.eq_ignore_ascii_case("fast"))
        {
            self.out.usage.fast_speed = true;
        }
        if let Some(u) = msg_start.and_then(|m| m.usage.as_ref()) {
            merge_anthropic_usage(u, &mut self.out.usage);
        }
        if let Some(u) = frame.usage.as_ref() {
            merge_anthropic_usage(u, &mut self.out.usage);
        }
        let kind = kind_opt.unwrap_or("");
        match kind {
            "message_start" => {
                if let Some(id) = msg_start.and_then(|m| m.id.as_deref()) {
                    self.out.provider_response_id = Some(id.to_owned());
                }
            }
            "content_block_start" => {
                if let Some(cb) = frame.content_block.as_ref() {
                    self.capture_anthropic_block_start(opt_usize_index(frame.index.get(), 0), cb);
                }
            }
            "content_block_delta" => {
                if let Some(delta) = frame.delta.as_ref() {
                    self.decode_anthropic_block_delta(
                        opt_usize_index(frame.index.get(), 0),
                        delta,
                        &mut out,
                    );
                }
            }
            "content_block_stop" => {
                let idx = opt_usize_index(frame.index.get(), 0);
                if let Some(blk) = self.dialect.anthropic_mut().blocks.remove(&idx) {
                    self.commit_anthropic_block(blk);
                }
            }
            "message_delta" => {
                self.dialect.anthropic_mut().message_delta_seen = true;
                if frame.usage.is_some() {
                    self.out.usage_completeness = UsageCompleteness::Final;
                }
            }
            "message_stop" => {
                self.dialect.anthropic_mut().message_stop_seen = true;
                self.clear_server_tools();
                out.mark_hard();
            }
            "error" => out.mark_hard(),
            "message" => self.decode_anthropic_plain_message(&frame, &mut out),
            _ => {}
        }
        out.finish = classify_anthropic_finish(&frame, kind, is_sse_error);
        if matches!(out.finish, Some(FinishKind::Error { .. })) {
            out.error_message = extract_error_message(frame.error.as_ref(), None, top_msg_str)
                .map(ToOwned::to_owned);
        }
        Ok(out)
    }

    fn capture_anthropic_block_start(&mut self, idx: usize, cb: &AnthropicContentBlock<'_>) {
        if let Some(prev) = self.dialect.anthropic_mut().blocks.remove(&idx) {
            self.commit_anthropic_block(prev);
        }
        if let Some(citations) = cb.citations.as_deref() {
            for c in citations {
                absorb_wire_annotation(&mut self.grounding, c);
            }
        }
        if let Some(AnthropicBlockContent::Items(items)) = cb.content.as_ref() {
            for item in items {
                absorb_wire_annotation(&mut self.grounding, item);
            }
        }
        let acc = match cb.kind.as_deref().unwrap_or("") {
            "thinking" => AnthropicBlockAcc::Thinking {
                text: cb.thinking.as_deref().unwrap_or("").to_owned(),
                signature: cb.signature.as_deref().unwrap_or("").to_owned(),
            },
            "redacted_thinking" => AnthropicBlockAcc::RedactedThinking {
                data: cb.data.as_deref().unwrap_or("").to_owned(),
            },
            "compaction" => AnthropicBlockAcc::Compaction {
                text: match cb.content.as_ref() {
                    Some(AnthropicBlockContent::Text(c)) => c.as_ref().to_owned(),
                    _ => String::new(),
                },
            },
            "server_tool_use" | "mcp_tool_use" => {
                self.enter_server_tool(anthropic_server_tool_key(cb.id.as_deref(), idx));
                AnthropicBlockAcc::ServerToolUse
            }
            t if t.ends_with("_tool_result") => {
                self.mark_server_tool_observed();
                if let Some(id) = cb.tool_use_id.as_deref().filter(|s| !s.is_empty()) {
                    self.exit_server_tool(&format!("anthropic:{id}"));
                } else {
                    self.clear_server_tools();
                }
                AnthropicBlockAcc::Ignored
            }
            "tool_use" => AnthropicBlockAcc::ToolUse {
                id: cb.id.as_deref().unwrap_or("").to_owned(),
                name: cb.name.as_deref().unwrap_or("").to_owned(),
                input_json: cb
                    .input
                    .filter(|raw| is_non_empty_json_object(raw.get()))
                    .map_or_else(String::new, |raw| raw.get().to_owned()),
            },
            _ => AnthropicBlockAcc::Ignored,
        };
        self.dialect.anthropic_mut().blocks.insert(idx, acc);
    }

    fn decode_anthropic_block_delta(
        &mut self,
        idx: usize,
        delta: &AnthropicDelta<'_>,
        out: &mut DecodedFrame,
    ) {
        if let Some(c) = delta.citation.as_ref() {
            absorb_wire_annotation(&mut self.grounding, c);
        }
        if let Some(cs) = delta.citations.as_deref() {
            for c in cs {
                absorb_wire_annotation(&mut self.grounding, c);
            }
        }
        let d_type = delta.kind.as_deref().unwrap_or("");
        if d_type == "text_delta" {
            out.text = delta.text.as_deref().map(ToOwned::to_owned);
            return;
        }
        match d_type {
            "thinking_delta" => {
                if let Some(t) = delta.thinking.as_deref() {
                    let blocks = &mut self.dialect.anthropic_mut().blocks;
                    match blocks.get_mut(&idx) {
                        Some(AnthropicBlockAcc::Thinking { text, .. }) => text.push_str(t),
                        Some(
                            AnthropicBlockAcc::RedactedThinking { .. }
                            | AnthropicBlockAcc::Compaction { .. }
                            | AnthropicBlockAcc::ToolUse { .. }
                            | AnthropicBlockAcc::ServerToolUse
                            | AnthropicBlockAcc::Ignored,
                        ) => {}
                        None => {
                            blocks.insert(
                                idx,
                                AnthropicBlockAcc::Thinking {
                                    text: t.to_owned(),
                                    signature: String::new(),
                                },
                            );
                        }
                    }
                    out.thinking = Some(t.to_owned());
                }
            }
            "signature_delta" => {
                if let Some(s) = delta.signature.as_deref() {
                    let blocks = &mut self.dialect.anthropic_mut().blocks;
                    match blocks.get_mut(&idx) {
                        Some(AnthropicBlockAcc::Thinking { signature, .. }) => {
                            signature.push_str(s);
                        }
                        Some(
                            AnthropicBlockAcc::RedactedThinking { .. }
                            | AnthropicBlockAcc::Compaction { .. }
                            | AnthropicBlockAcc::ToolUse { .. }
                            | AnthropicBlockAcc::ServerToolUse
                            | AnthropicBlockAcc::Ignored,
                        ) => {}
                        None => {
                            blocks.insert(
                                idx,
                                AnthropicBlockAcc::Thinking {
                                    text: String::new(),
                                    signature: s.to_owned(),
                                },
                            );
                        }
                    }
                }
            }
            "input_json_delta" => {
                if let Some(j) = delta.partial_json.as_deref() {
                    let blocks = &mut self.dialect.anthropic_mut().blocks;
                    let record_delta = match blocks.get_mut(&idx) {
                        Some(AnthropicBlockAcc::ToolUse { input_json, .. }) => {
                            input_json.push_str(j);
                            !j.is_empty()
                        }
                        Some(
                            AnthropicBlockAcc::ServerToolUse
                            | AnthropicBlockAcc::Thinking { .. }
                            | AnthropicBlockAcc::RedactedThinking { .. }
                            | AnthropicBlockAcc::Compaction { .. }
                            | AnthropicBlockAcc::Ignored,
                        ) => false,
                        None => {
                            blocks.insert(
                                idx,
                                AnthropicBlockAcc::ToolUse {
                                    id: String::new(),
                                    name: String::new(),
                                    input_json: j.to_owned(),
                                },
                            );
                            !j.is_empty()
                        }
                    };
                    if record_delta {
                        self.mark_tool_args_token(j);
                    }
                }
            }
            "compaction_delta" => {
                if let Some(c) = delta.content.as_deref() {
                    let blocks = &mut self.dialect.anthropic_mut().blocks;
                    match blocks.get_mut(&idx) {
                        Some(AnthropicBlockAcc::Compaction { text }) => text.push_str(c),
                        Some(
                            AnthropicBlockAcc::Thinking { .. }
                            | AnthropicBlockAcc::RedactedThinking { .. }
                            | AnthropicBlockAcc::ToolUse { .. }
                            | AnthropicBlockAcc::ServerToolUse
                            | AnthropicBlockAcc::Ignored,
                        ) => {}
                        None => {
                            blocks
                                .insert(idx, AnthropicBlockAcc::Compaction { text: c.to_owned() });
                        }
                    }
                }
            }
            _ => {}
        }
    }

    fn decode_anthropic_plain_message(
        &mut self,
        frame: &AnthropicFrame<'_>,
        out: &mut DecodedFrame,
    ) {
        if frame.stop_reason.as_deref().is_some() {
            out.soft_terminal = true;
        }
        self.out.response_framing = ResponseFraming::PlainJson;
        self.out.usage_completeness = UsageCompleteness::Final;
        if let Some(id) = frame.id.as_deref() {
            self.out.provider_response_id = Some(id.to_owned());
        }
        let Some(blocks) = frame.content.as_deref() else {
            return;
        };
        let mut plain_text = String::new();
        let mut plain_thinking = String::new();
        for b in blocks {
            if let Some(citations) = b.citations.as_deref() {
                for c in citations {
                    absorb_wire_annotation(&mut self.grounding, c);
                }
            }
            if let Some(AnthropicBlockContent::Items(items)) = b.content.as_ref() {
                for item in items {
                    absorb_wire_annotation(&mut self.grounding, item);
                }
            }
            let kind = b.kind.as_deref().unwrap_or("");
            if matches!(kind, "server_tool_use" | "mcp_tool_use") || kind.ends_with("_tool_result")
            {
                self.mark_server_tool_observed();
            }
            match kind {
                "text" => {
                    if let Some(t) = b.text.as_deref() {
                        plain_text.push_str(t);
                    }
                }
                "thinking" => {
                    if let Some(t) = b.thinking.as_deref() {
                        plain_thinking.push_str(t);
                    }
                    if let Some(sig) = b.signature.as_deref().filter(|s| !s.is_empty()) {
                        self.commit_anthropic_block(AnthropicBlockAcc::Thinking {
                            text: b.thinking.as_deref().unwrap_or("").to_owned(),
                            signature: sig.to_owned(),
                        });
                    }
                }
                "redacted_thinking" => {
                    if let Some(data) = b.data.as_deref().filter(|d| !d.is_empty()) {
                        self.commit_anthropic_block(AnthropicBlockAcc::RedactedThinking {
                            data: data.to_owned(),
                        });
                    }
                }
                "compaction" => {
                    if let Some(AnthropicBlockContent::Text(c)) = b.content.as_ref()
                        && !c.is_empty()
                    {
                        self.commit_anthropic_block(AnthropicBlockAcc::Compaction {
                            text: c.as_ref().to_owned(),
                        });
                    }
                }
                "tool_use" => {
                    if let Some(name) = b.name.as_deref().filter(|n| !n.is_empty()) {
                        self.commit_anthropic_block(AnthropicBlockAcc::ToolUse {
                            id: b.id.as_deref().unwrap_or("").to_owned(),
                            name: name.to_owned(),
                            input_json: b
                                .input
                                .map_or_else(|| "{}".to_owned(), |r| r.get().to_owned()),
                        });
                    }
                }
                _ => {}
            }
        }
        if !plain_text.is_empty() {
            out.text = Some(plain_text);
        }
        if !plain_thinking.is_empty() {
            out.thinking = Some(plain_thinking);
        }
    }

    pub(super) fn commit_anthropic_block(&mut self, blk: AnthropicBlockAcc) {
        match blk {
            AnthropicBlockAcc::Thinking { text, signature } => {
                if !signature.is_empty() {
                    self.out
                        .reasoning_blocks
                        .push(ReasoningBlock::AnthropicThinking {
                            thinking: text,
                            signature,
                        });
                }
            }
            AnthropicBlockAcc::RedactedThinking { data } => {
                if !data.is_empty() {
                    self.out
                        .reasoning_blocks
                        .push(ReasoningBlock::AnthropicRedactedThinking { data });
                }
            }
            AnthropicBlockAcc::Compaction { text } => {
                if !text.is_empty() {
                    self.out
                        .reasoning_blocks
                        .push(ReasoningBlock::AnthropicCompaction { content: text });
                }
            }
            AnthropicBlockAcc::ToolUse {
                id,
                name,
                input_json,
            } => {
                if !name.is_empty() {
                    self.push_validated_tool_call(&id, name, &input_json, None, false);
                }
            }
            AnthropicBlockAcc::ServerToolUse | AnthropicBlockAcc::Ignored => {}
        }
    }
}

fn classify_anthropic_finish(
    frame: &AnthropicFrame<'_>,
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
    if kind == "response.error" {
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
    let stop_reason = match kind {
        "message_delta" => frame.delta.as_ref().and_then(|d| d.stop_reason.as_deref()),
        "message" => frame.stop_reason.as_deref(),
        _ => None,
    };
    stop_reason
        .and_then(finish_from_anthropic_stop_reason)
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
