//! Single-pass zero-DOM frame decoder for Anthropic Messages SSE and plain-JSON responses.

mod blocks;
mod wire;

use bistre_protocol::finish::{
    WireError, error_kind_from_parts, extract_error_message, finish_from_anthropic_stop_reason,
};

use super::wire_parse::{merge_anthropic_usage, opt_usize_index};
use super::wire_stream::{DecodedFrame, StreamState, UsageCompleteness};
use crate::finish::FinishKind;
use wire::{AnthropicEventKind, AnthropicFrame, AnthropicMessageField};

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
        let kind_raw = kind_opt.unwrap_or("");
        match AnthropicEventKind::parse(kind_raw) {
            AnthropicEventKind::MessageStart => {
                if let Some(id) = msg_start.and_then(|m| m.id.as_deref()) {
                    self.out.provider_response_id = Some(id.to_owned());
                }
            }
            AnthropicEventKind::ContentBlockStart => {
                if let Some(cb) = frame.content_block.as_ref() {
                    self.capture_anthropic_block_start(opt_usize_index(frame.index.get(), 0), cb);
                }
            }
            AnthropicEventKind::ContentBlockDelta => {
                if let Some(delta) = frame.delta.as_ref() {
                    self.decode_anthropic_block_delta(
                        opt_usize_index(frame.index.get(), 0),
                        delta,
                        &mut out,
                    );
                }
            }
            AnthropicEventKind::ContentBlockStop => {
                let idx = opt_usize_index(frame.index.get(), 0);
                if let Some(blk) = self.dialect.anthropic_mut().blocks.remove(&idx) {
                    self.commit_anthropic_block(blk);
                }
            }
            AnthropicEventKind::MessageDelta => {
                self.dialect.anthropic_mut().message_delta_seen = true;
                if frame.usage.is_some() {
                    self.out.usage_completeness = UsageCompleteness::Final;
                }
            }
            AnthropicEventKind::MessageStop => {
                self.dialect.anthropic_mut().message_stop_seen = true;
                self.clear_server_tools();
                out.mark_hard();
            }
            AnthropicEventKind::Error => {
                self.clear_server_tools();
                out.mark_hard();
            }
            AnthropicEventKind::Message => self.decode_anthropic_plain_message(&frame, &mut out),
            AnthropicEventKind::Other => {}
        }
        out.finish = classify_anthropic_finish(&frame, kind_raw, is_sse_error);
        if matches!(out.finish, Some(FinishKind::Error { .. })) {
            out.error_message = extract_error_message(frame.error.as_ref(), None, top_msg_str)
                .map(ToOwned::to_owned);
        }
        Ok(out)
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
    let stop_reason = match AnthropicEventKind::parse(kind) {
        AnthropicEventKind::MessageDelta => {
            frame.delta.as_ref().and_then(|d| d.stop_reason.as_deref())
        }
        AnthropicEventKind::Message => frame.stop_reason.as_deref(),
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
