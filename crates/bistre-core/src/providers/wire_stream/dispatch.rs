//! Single-pass zero-DOM SSE frame dispatch, fast-path text/thinking delta handling, and Gemini
//! summary deduplication.

use std::borrow::Cow;

use bistre_protocol::ProviderDialect;
use bistre_protocol::finish::{
    WireError, de_opt_code, de_opt_str, error_kind_from_parts, extract_error_message,
};
use serde::Deserialize;

use super::super::wire_decode_gemini::dedup_gemini_delta;
use super::{AnthropicBlockAcc, DecodedFrame, StreamState};
use crate::finish::FinishKind;

#[derive(Deserialize)]
struct UnknownFrame<'a> {
    #[serde(rename = "type", borrow, default, deserialize_with = "de_opt_str")]
    kind: Option<Cow<'a, str>>,
    #[serde(borrow, default, deserialize_with = "de_opt_code")]
    code: Option<Cow<'a, str>>,
    #[serde(borrow, default, deserialize_with = "de_opt_str")]
    status: Option<Cow<'a, str>>,
    #[serde(borrow, default, deserialize_with = "de_opt_str")]
    message: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    error: Option<WireError<'a>>,
}

impl StreamState {
    pub(in crate::providers) fn decode_payload_once(
        &mut self,
        dialect: ProviderDialect,
        is_sse_error: bool,
        payload: &str,
    ) -> Result<DecodedFrame, serde_json::Error> {
        match dialect {
            ProviderDialect::OpenAi => self.decode_openai_payload(payload, is_sse_error),
            ProviderDialect::Anthropic => self.decode_anthropic_payload(payload, is_sse_error),
            ProviderDialect::GoogleGemini => self.decode_gemini_payload(payload, is_sse_error),
            ProviderDialect::CustomOpenAi => self.decode_chat_payload(payload, is_sse_error),
            ProviderDialect::Unknown => decode_unknown_payload(payload, is_sse_error),
        }
    }

    pub fn handle_frame<F: FnMut(&str) + Send, T: FnMut(&str) + Send>(
        &mut self,
        dialect: ProviderDialect,
        frame: &crate::sse::SseFrame,
        on_delta: &mut F,
        on_thinking: &mut T,
    ) {
        self.handle_payload_with_event(
            dialect,
            frame.event.as_deref(),
            &frame.data,
            on_delta,
            on_thinking,
        );
    }

    pub fn handle_payload<F: FnMut(&str) + Send, T: FnMut(&str) + Send>(
        &mut self,
        dialect: ProviderDialect,
        payload: &str,
        on_delta: &mut F,
        on_thinking: &mut T,
    ) {
        self.handle_payload_with_event(dialect, None, payload, on_delta, on_thinking);
    }

    fn set_finish(&mut self, finish: FinishKind) {
        if !matches!(self.out.finish, Some(FinishKind::Error { .. })) {
            self.out.finish = Some(finish);
        }
    }

    fn emit_thinking_delta<T: FnMut(&str)>(&mut self, thought: &str, on_thinking: &mut T) {
        if thought.is_empty() {
            return;
        }
        self.mark_thinking_token(thought);
        self.out.thinking_text.push_str(thought);
        on_thinking(thought);
    }

    fn emit_visible_delta<F: FnMut(&str)>(&mut self, delta: &str, on_delta: &mut F) {
        if delta.is_empty() {
            return;
        }
        let norm = self.text_norm.push(delta);
        if norm.is_empty() {
            return;
        }
        self.mark_visible_token(&norm);
        self.out.full_text.push_str(&norm);
        on_delta(&norm);
    }

    fn try_handle_fast_delta<F: FnMut(&str), T: FnMut(&str)>(
        &mut self,
        dialect: ProviderDialect,
        payload: &str,
        on_delta: &mut F,
        on_thinking: &mut T,
    ) -> bool {
        let Some(fast) = bistre_protocol::try_parse_fast_text_delta(dialect, payload) else {
            return false;
        };
        if let Some(seq) = fast.openai_seq
            && self.record_openai_seq(seq)
        {
            return true;
        }
        if let Some(ev_id) = fast.gemini_event_id
            && !ev_id.is_empty()
            && self.record_gemini_event_id(ev_id)
        {
            return true;
        }
        match fast.kind {
            bistre_protocol::FastDeltaKind::Text => {
                if dialect == ProviderDialect::GoogleGemini {
                    self.dialect.gemini_mut().streamed_text.push_str(&fast.text);
                }
                self.emit_visible_delta(&fast.text, on_delta);
            }
            bistre_protocol::FastDeltaKind::Thinking => {
                if dialect == ProviderDialect::CustomOpenAi
                    && crate::reasoning_details::is_placeholder(&fast.text)
                {
                    return true;
                }
                if let Some(idx) = fast.anthropic_block_index {
                    let blocks = &mut self.dialect.anthropic_mut().blocks;
                    match blocks.get_mut(&idx) {
                        Some(AnthropicBlockAcc::Thinking { text, .. }) => {
                            text.push_str(&fast.text);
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
                                    text: String::from(&*fast.text),
                                    signature: String::new(),
                                },
                            );
                        }
                    }
                }
                if dialect == ProviderDialect::GoogleGemini {
                    let gemini = self.dialect.gemini_mut();
                    gemini.thought_buf.push_str(&fast.text);
                    gemini.streamed_thinking.push_str(&fast.text);
                }
                self.emit_thinking_delta(&fast.text, on_thinking);
            }
        }
        true
    }

    #[cfg(test)]
    pub(crate) fn handle_payload_without_fast_path<F: FnMut(&str) + Send, T: FnMut(&str) + Send>(
        &mut self,
        dialect: ProviderDialect,
        payload: &str,
        on_delta: &mut F,
        on_thinking: &mut T,
    ) {
        self.handle_payload_inner(dialect, None, payload, false, on_delta, on_thinking);
    }

    fn handle_payload_with_event<F: FnMut(&str) + Send, T: FnMut(&str) + Send>(
        &mut self,
        dialect: ProviderDialect,
        sse_event: Option<&str>,
        payload: &str,
        on_delta: &mut F,
        on_thinking: &mut T,
    ) {
        self.handle_payload_inner(dialect, sse_event, payload, true, on_delta, on_thinking);
    }

    fn handle_payload_inner<F: FnMut(&str) + Send, T: FnMut(&str) + Send>(
        &mut self,
        dialect: ProviderDialect,
        sse_event: Option<&str>,
        payload: &str,
        allow_fast_path: bool,
        on_delta: &mut F,
        on_thinking: &mut T,
    ) {
        if payload.trim() == "[DONE]" {
            self.terminal.mark_hard();
            return;
        }
        let is_sse_error = sse_event.is_some_and(|e| e.eq_ignore_ascii_case("error"));
        if allow_fast_path
            && !is_sse_error
            && self.try_handle_fast_delta(dialect, payload, on_delta, on_thinking)
        {
            return;
        }
        let Ok(decoded) = self.decode_payload_once(dialect, is_sse_error, payload) else {
            if is_sse_error {
                let raw = match serde_json::from_str::<Cow<'_, str>>(payload.trim()) {
                    Ok(s) => s,
                    Err(_) => Cow::Borrowed(payload),
                };
                let redacted = crate::diag_log::redact_secrets(&raw);
                let clean = crate::finish::sanitize_reason(&redacted);
                self.out.error_reason = (!clean.is_empty()).then_some(clean);
                self.terminal.mark_soft();
                self.set_finish(crate::finish::error_from_raw_text(&redacted));
            }
            return;
        };
        if self.out.usage.web_searches > 0 || self.out.usage.code_sessions > 0 {
            self.server_tool_observed = true;
        }
        if decoded.duplicate {
            return;
        }
        if decoded.soft_terminal {
            self.terminal.mark_soft();
        }
        if decoded.hard_terminal {
            self.terminal.mark_hard();
        }
        if let Some(finish) = decoded.finish {
            if matches!(finish, FinishKind::Error { .. }) {
                self.out.error_reason = decoded
                    .error_message
                    .map(|r| crate::finish::sanitize_reason(&crate::diag_log::redact_secrets(&r)))
                    .filter(|r| !r.is_empty());
                self.terminal.mark_soft();
            }
            self.set_finish(finish);
        }
        if let Some(thought) = decoded.thinking.filter(|t| !t.is_empty()).and_then(|t| {
            if dialect == ProviderDialect::GoogleGemini {
                dedup_gemini_delta(
                    &mut self.dialect.gemini_mut().streamed_thinking,
                    t,
                    decoded.is_gemini_summary,
                )
            } else {
                Some(t)
            }
        }) {
            self.emit_thinking_delta(&thought, on_thinking);
        }
        let spoken = self.media.absorb(dialect, payload);
        let text_delta = decoded.text.and_then(|d| {
            if dialect == ProviderDialect::GoogleGemini {
                dedup_gemini_delta(
                    &mut self.dialect.gemini_mut().streamed_text,
                    d,
                    decoded.is_gemini_summary,
                )
            } else {
                Some(d)
            }
        });
        for delta in [text_delta, spoken].into_iter().flatten() {
            self.emit_visible_delta(&delta, on_delta);
        }
    }
}

fn decode_unknown_payload(
    payload: &str,
    is_sse_error: bool,
) -> Result<DecodedFrame, serde_json::Error> {
    let frame: UnknownFrame<'_> = serde_json::from_str(payload)?;
    let mut out = DecodedFrame::default();
    let kind_opt = frame.kind.as_deref();
    if frame.error.as_ref().is_some_and(WireError::is_object)
        && kind_opt.is_none_or(|t| t == "error")
    {
        out.hard_terminal = true;
    }
    if let Some(err) = frame.error.as_ref().filter(|e| e.is_present_error())
        && kind_opt.is_none_or(|t| matches!(t, "error" | "response.error"))
    {
        out.finish = Some(err.to_finish_kind());
    } else if is_sse_error {
        out.finish = Some(frame.error.as_ref().map_or_else(
            || error_kind_from_parts(kind_opt, frame.code.as_deref(), frame.status.as_deref()),
            WireError::to_finish_kind,
        ));
    }
    if matches!(out.finish, Some(FinishKind::Error { .. })) {
        out.error_message =
            extract_error_message(frame.error.as_ref(), None, frame.message.as_deref())
                .map(ToOwned::to_owned);
    }
    Ok(out)
}
