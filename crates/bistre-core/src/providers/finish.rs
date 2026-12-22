//! How a streamed reply ended, parsed from each dialect's terminal frames into one
//! typed [`FinishKind`]. Values verified against live official docs (Anthropic
//! `stop_reason` and the `error` event, `OpenAI` `incomplete_details.reason`,
//! `response.failed` `ResponseError {code, message}`, and Chat `finish_reason`,
//! Gemini `FinishReason` including `CONTINUATION`, and Interactions `interaction.*` events).

use bistre_protocol::ProviderDialect;
use serde_json::Value;

/// Stream termination progress: `Soft` allows trailing usage frames; `Hard` ends the SSE read loop.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub(crate) enum StreamTerminal {
    #[default]
    Open,
    Soft,
    Hard,
}

impl StreamTerminal {
    pub(crate) const fn is_seen(self) -> bool {
        !matches!(self, Self::Open)
    }

    pub(crate) const fn is_hard(self) -> bool {
        matches!(self, Self::Hard)
    }

    pub(crate) fn mark_soft(&mut self) {
        if matches!(self, Self::Open) {
            *self = Self::Soft;
        }
    }

    pub(crate) fn mark_hard(&mut self) {
        *self = Self::Hard;
    }
}

/// Longest provider-written error detail kept.
pub(crate) const MAX_REASON_CHARS: usize = 200;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum FinishKind {
    /// A normal end of the reply.
    Stop,
    /// The reply asked for tools (another step follows).
    ToolUse,
    /// The output limit cut the reply short.
    Length,
    /// The model's total context window was exhausted (e.g. Anthropic `model_context_window_exceeded`).
    ContextWindowExceeded,
    /// Anthropic paused a long server-side turn; sending it back continues it.
    PauseTurn,
    /// Gemini long decode hit its per-hop ceiling; resend frozen baseline with `continuation_token`.
    Continuation,
    /// The provider declined or filtered the reply.
    Refusal,
    /// The provider ended the stream with an error. `retryable` for overload and server errors.
    Error { retryable: bool, code: String },
}

/// The provider's own words about an error, bounded and stripped of control characters and of
/// the `;` and `=` separators diagnostic details use.
pub(crate) fn sanitize_reason(raw: &str) -> String {
    raw.chars()
        .filter(|c| !c.is_control())
        .map(|c| if matches!(c, ';' | '=') { ',' } else { c })
        .collect::<String>()
        .trim()
        .chars()
        .take(MAX_REASON_CHARS)
        .collect()
}

/// The human message of a provider error body, if it has one.
pub(crate) fn provider_reason(body: &str) -> Option<String> {
    let Ok(val) = serde_json::from_str::<Value>(body.trim()) else {
        return None;
    };
    let msg = val
        .pointer("/error/message")
        .or_else(|| val.pointer("/response/error/message"))
        .or_else(|| val.get("message"))
        .or_else(|| val.get("error").filter(|e| e.is_string()))
        .and_then(Value::as_str)?;
    let clean = sanitize_reason(msg);
    (!clean.is_empty()).then_some(clean)
}

fn value_as_code(v: &Value) -> Option<String> {
    if let Some(s) = v.as_str() {
        let t = s.trim();
        return (!t.is_empty()).then(|| t.to_owned());
    }
    v.as_u64()
        .map(|n| n.to_string())
        .or_else(|| v.as_i64().map(|n| n.to_string()))
}

fn is_retryable_error_code(code: &str) -> bool {
    if let Ok(status) = code.trim().parse::<u16>() {
        return matches!(status, 408 | 409 | 425 | 429 | 500..=599);
    }
    matches!(
        code.trim().to_ascii_lowercase().as_str(),
        "overloaded_error"
            | "api_error"
            | "timeout_error"
            | "server_error"
            | "rate_limit_exceeded"
            | "rate_limit_error"
            | "unavailable"
            | "internal"
            | "resource_exhausted"
            | "deadline_exceeded"
            | "upstream_error"
            | "service_unavailable"
            | "bad_gateway"
            | "gateway_timeout"
            | "too_many_requests"
    )
}

fn is_retryable_error_text(raw: &str) -> bool {
    let lower = raw.to_ascii_lowercase();
    is_retryable_error_code(&lower)
        || [
            "429",
            "500",
            "502",
            "503",
            "504",
            "529",
            "rate limit",
            "rate_limit",
            "overloaded",
            "temporarily",
            "timeout",
            "bad gateway",
            "service unavailable",
            "try again",
        ]
        .iter()
        .any(|needle| lower.contains(needle))
}

pub(crate) fn error_from_raw_text(raw: &str) -> FinishKind {
    let clean = sanitize_reason(raw);
    let code = if clean.is_empty() {
        "error".to_owned()
    } else {
        clean
    };
    FinishKind::Error {
        retryable: is_retryable_error_text(raw),
        code,
    }
}

fn error_kind(err: &Value) -> FinishKind {
    if let Some(s) = err.as_str() {
        return error_from_raw_text(s);
    }
    let type_field = err.get("type").and_then(value_as_code);
    let code_field = err.get("code").and_then(value_as_code);
    let status_field = err.get("status").and_then(value_as_code);
    let code = type_field
        .clone()
        .filter(|t| t != "error")
        .or_else(|| code_field.clone())
        .or_else(|| status_field.clone())
        .or_else(|| type_field.clone())
        .unwrap_or_else(|| "error".to_owned());
    let retryable = [type_field, code_field, status_field]
        .iter()
        .flatten()
        .any(|c| is_retryable_error_code(c));
    FinishKind::Error { retryable, code }
}

fn from_chat_reason(reason: &str) -> Option<FinishKind> {
    Some(match reason {
        "stop" => FinishKind::Stop,
        "length" => FinishKind::Length,
        "tool_calls" | "function_call" => FinishKind::ToolUse,
        "content_filter" => FinishKind::Refusal,
        "error" => FinishKind::Error {
            retryable: true,
            code: "error".to_owned(),
        },
        _ => return None,
    })
}

fn from_gemini_reason(reason: &str) -> Option<FinishKind> {
    Some(match reason {
        "STOP" | "FINISH_REASON_UNSPECIFIED" => FinishKind::Stop,
        "MAX_TOKENS" => FinishKind::Length,
        "CONTINUATION" => FinishKind::Continuation,
        "SAFETY"
        | "RECITATION"
        | "BLOCKLIST"
        | "PROHIBITED_CONTENT"
        | "SPII"
        | "IMAGE_SAFETY"
        | "IMAGE_PROHIBITED_CONTENT"
        | "IMAGE_RECITATION"
        | "LANGUAGE" => FinishKind::Refusal,
        "MALFORMED_FUNCTION_CALL" | "MALFORMED_RESPONSE" | "OTHER" => FinishKind::Error {
            retryable: true,
            code: reason.to_owned(),
        },
        _ => return None,
    })
}

fn openai_finish_of_frame(kind: &str, val: &Value) -> Option<FinishKind> {
    match kind {
        "response.completed" => Some(FinishKind::Stop),
        "response.incomplete" => Some(openai_incomplete_finish(
            val.pointer("/response/incomplete_details/reason")
                .and_then(Value::as_str),
        )),
        "response.failed" | "response.error" => Some(openai_failed_finish(
            val.pointer("/response/error")
                .or_else(|| val.get("error"))
                .or(Some(val)),
        )),
        "" if val.get("output").is_some() || val.get("status").is_some() => {
            match val.get("status").and_then(Value::as_str) {
                Some("completed") => Some(FinishKind::Stop),
                Some("incomplete") => Some(openai_incomplete_finish(
                    val.pointer("/incomplete_details/reason")
                        .and_then(Value::as_str),
                )),
                Some("failed") => Some(openai_failed_finish(
                    val.get("error").filter(|e| e.is_object()),
                )),
                _ => chat_finish(val),
            }
        }
        _ => chat_finish(val),
    }
}

fn openai_incomplete_finish(reason: Option<&str>) -> FinishKind {
    match reason {
        Some("content_filter") => FinishKind::Refusal,
        _ => FinishKind::Length,
    }
}

fn openai_failed_finish(err: Option<&Value>) -> FinishKind {
    err.map_or(
        FinishKind::Error {
            retryable: true,
            code: "failed".to_owned(),
        },
        error_kind,
    )
}

fn gemini_interaction_status_finish(
    status: Option<&str>,
    err: Option<&Value>,
) -> Option<FinishKind> {
    match status {
        Some("completed") => Some(FinishKind::Stop),
        Some("requires_action") => Some(FinishKind::ToolUse),
        Some("incomplete") => Some(FinishKind::Length),
        Some("failed") => Some(err.map_or(
            FinishKind::Error {
                retryable: true,
                code: "interaction_failed".to_owned(),
            },
            error_kind,
        )),
        _ => None,
    }
}

fn gemini_finish_of_frame(val: &Value) -> Option<FinishKind> {
    if let Some(reason) = val
        .pointer("/candidates/0/finishReason")
        .and_then(Value::as_str)
        .and_then(from_gemini_reason)
    {
        return Some(reason);
    }
    if crate::long_decode::is_gemini_continuation_frame(val) {
        return Some(FinishKind::Continuation);
    }
    let err = val
        .pointer("/interaction/error")
        .or_else(|| val.get("error"))
        .filter(|e| e.is_object());
    match val.get("event_type").and_then(Value::as_str) {
        Some("interaction.completed" | "interaction.complete") => {
            match val.pointer("/interaction/status").and_then(Value::as_str) {
                Some("requires_action") => Some(FinishKind::ToolUse),
                Some("incomplete") => Some(FinishKind::Length),
                _ => Some(FinishKind::Stop),
            }
        }
        Some("interaction.requires_action") => Some(FinishKind::ToolUse),
        Some("interaction.incomplete") => Some(FinishKind::Length),
        Some("interaction.failed") => Some(err.map_or(
            FinishKind::Error {
                retryable: true,
                code: "interaction_failed".to_owned(),
            },
            error_kind,
        )),
        None if val.get("outputs").is_some() || val.get("status").is_some() => {
            gemini_interaction_status_finish(val.get("status").and_then(Value::as_str), err)
        }
        _ => None,
    }
}

/// The finish this frame reports, including SSE `event: error` headers.
pub(crate) fn finish_of_frame_with_event(
    dialect: ProviderDialect,
    sse_event: Option<&str>,
    val: &Value,
) -> Option<FinishKind> {
    if let Some(finish) = finish_of_frame(dialect, val) {
        return Some(finish);
    }
    if sse_event.is_some_and(|e| e.eq_ignore_ascii_case("error")) {
        let err = val
            .get("error")
            .or_else(|| val.pointer("/response/error"))
            .unwrap_or(val);
        return Some(error_kind(err));
    }
    None
}

/// The finish this frame reports, if it is a terminal (or error) frame.
pub(crate) fn finish_of_frame(dialect: ProviderDialect, val: &Value) -> Option<FinishKind> {
    // A plain JSON error body (often with HTTP 200) in any dialect, including string envelopes.
    if let Some(err) = val
        .get("error")
        .filter(|e| e.is_object() || e.as_str().is_some_and(|s| !s.trim().is_empty()))
        && val
            .get("type")
            .and_then(Value::as_str)
            .is_none_or(|t| matches!(t, "error" | "response.error"))
    {
        return Some(error_kind(err));
    }
    let kind = val.get("type").and_then(Value::as_str).unwrap_or("");
    if kind == "response.error" {
        return Some(openai_failed_finish(
            val.pointer("/response/error")
                .or_else(|| val.get("error"))
                .or(Some(val)),
        ));
    }
    match dialect {
        ProviderDialect::Anthropic => match kind {
            "message_delta" => match val.pointer("/delta/stop_reason").and_then(Value::as_str)? {
                "end_turn" | "stop_sequence" | "compaction" => Some(FinishKind::Stop),
                "max_tokens" => Some(FinishKind::Length),
                "model_context_window_exceeded" => Some(FinishKind::ContextWindowExceeded),
                "tool_use" => Some(FinishKind::ToolUse),
                "pause_turn" => Some(FinishKind::PauseTurn),
                "refusal" => Some(FinishKind::Refusal),
                _ => None,
            },
            _ => None,
        },
        ProviderDialect::OpenAi => openai_finish_of_frame(kind, val),
        ProviderDialect::CustomOpenAi => chat_finish(val),
        ProviderDialect::GoogleGemini => gemini_finish_of_frame(val),
    }
}

fn chat_finish(val: &Value) -> Option<FinishKind> {
    val.pointer("/choices/0/finish_reason")
        .and_then(Value::as_str)
        .and_then(from_chat_reason)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn finish(dialect: ProviderDialect, raw: &str) -> Option<FinishKind> {
        let Ok(v) = serde_json::from_str::<Value>(raw) else {
            return None;
        };
        finish_of_frame(dialect, &v)
    }

    #[test]
    fn every_dialect_reports_how_the_reply_ended() {
        use ProviderDialect as D;
        assert_eq!(
            finish(
                D::Anthropic,
                r#"{"type":"message_delta","delta":{"stop_reason":"max_tokens"}}"#
            ),
            Some(FinishKind::Length)
        );
        assert_eq!(
            finish(
                D::Anthropic,
                r#"{"type":"message_delta","delta":{"stop_reason":"pause_turn"}}"#
            ),
            Some(FinishKind::PauseTurn)
        );
        assert_eq!(
            finish(
                D::Anthropic,
                r#"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#
            ),
            Some(FinishKind::Error {
                retryable: true,
                code: "overloaded_error".to_owned()
            })
        );
        assert_eq!(
            finish(
                D::OpenAi,
                r#"{"type":"response.incomplete","response":{"incomplete_details":{"reason":"max_output_tokens"}}}"#
            ),
            Some(FinishKind::Length)
        );
        assert_eq!(
            finish(
                D::CustomOpenAi,
                r#"{"choices":[{"delta":{},"finish_reason":"content_filter"}]}"#
            ),
            Some(FinishKind::Refusal)
        );
        assert_eq!(
            finish(
                D::GoogleGemini,
                r#"{"candidates":[{"finishReason":"SAFETY"}]}"#
            ),
            Some(FinishKind::Refusal)
        );
        assert_eq!(
            finish(
                D::GoogleGemini,
                r#"{"event_type":"interaction.requires_action","interaction":{"id":"i1","status":"requires_action"}}"#
            ),
            Some(FinishKind::ToolUse)
        );
        assert_eq!(
            finish(
                D::GoogleGemini,
                r#"{"event_type":"interaction.completed","interaction":{"id":"i2","status":"requires_action"}}"#
            ),
            Some(FinishKind::ToolUse)
        );
        assert_eq!(
            finish(
                D::CustomOpenAi,
                r#"{"error":{"message":"model not found","code":"model_not_found"}}"#
            ),
            Some(FinishKind::Error {
                retryable: false,
                code: "model_not_found".to_owned()
            })
        );
    }

    #[test]
    fn provider_reasons_are_bounded_and_cannot_forge_detail_fields() {
        assert_eq!(
            provider_reason(r#"{"error":{"message":"model x;retry_after_ms=1 not found\n"}}"#)
                .as_deref(),
            Some("model x,retry_after_ms,1 not found")
        );
        let long = format!(r#"{{"error":{{"message":"{}"}}}}"#, "a".repeat(500));
        assert_eq!(
            provider_reason(&long).map(|r| r.chars().count()),
            Some(MAX_REASON_CHARS)
        );
        assert_eq!(provider_reason("not json"), None);
    }
}
