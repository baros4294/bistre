//! Per-dialect terminal finish reason mapping and zero-DOM payload classification.

use crate::ThinDeserialize;
use serde::de::IgnoredAny;

use crate::ProviderDialect;

use super::FinishKind;
use super::wire_de::{OptCode, OptStr};
use super::wire_error::{WireError, error_from_raw_text, error_kind_from_parts};

#[must_use]
pub fn finish_from_chat_reason(reason: &str) -> Option<FinishKind> {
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

#[must_use]
pub fn finish_from_anthropic_stop_reason(reason: &str) -> Option<FinishKind> {
    match reason {
        "end_turn" | "stop_sequence" | "compaction" => Some(FinishKind::Stop),
        "max_tokens" => Some(FinishKind::Length),
        "model_context_window_exceeded" => Some(FinishKind::ContextWindowExceeded),
        "tool_use" => Some(FinishKind::ToolUse),
        "pause_turn" => Some(FinishKind::PauseTurn),
        "refusal" => Some(FinishKind::Refusal),
        _ => None,
    }
}

#[must_use]
pub fn finish_from_gemini_reason(reason: &str) -> Option<FinishKind> {
    const REFUSALS: &str = "SAFETY RECITATION BLOCKLIST PROHIBITED_CONTENT SPII IMAGE_SAFETY IMAGE_PROHIBITED_CONTENT IMAGE_RECITATION LANGUAGE";
    Some(match reason {
        "STOP" | "FINISH_REASON_UNSPECIFIED" => FinishKind::Stop,
        "MAX_TOKENS" => FinishKind::Length,
        "CONTINUATION" => FinishKind::Continuation,
        r if REFUSALS.split_ascii_whitespace().any(|k| k == r) => FinishKind::Refusal,
        "MALFORMED_FUNCTION_CALL" | "MALFORMED_RESPONSE" | "OTHER" => FinishKind::Error {
            retryable: true,
            code: reason.to_owned(),
        },
        _ => return None,
    })
}

#[must_use]
pub fn finish_from_openai_incomplete_reason(reason: Option<&str>) -> FinishKind {
    match reason {
        Some("content_filter") => FinishKind::Refusal,
        _ => FinishKind::Length,
    }
}

#[must_use]
pub fn finish_from_gemini_interaction_status(
    status: Option<&str>,
    err: Option<&WireError<'_>>,
) -> Option<FinishKind> {
    match status {
        Some("completed") => Some(FinishKind::Stop),
        Some("requires_action") => Some(FinishKind::ToolUse),
        Some("incomplete") => Some(FinishKind::Length),
        Some("failed") => Some(err.filter(|e| e.is_present_error()).map_or_else(
            || FinishKind::Error {
                retryable: true,
                code: "interaction_failed".to_owned(),
            },
            WireError::to_finish_kind,
        )),
        _ => None,
    }
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct FinishIncomplete<'a> {
    reason: OptStr<'a>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct FinishResp<'a> {
    incomplete_details: Option<FinishIncomplete<'a>>,
    error: Option<WireError<'a>>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct FinishDelta<'a> {
    stop_reason: OptStr<'a>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct FinishChoice<'a> {
    finish_reason: OptStr<'a>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct FinishCandidate<'a> {
    #[thin_serde(rename = "finishReason")]
    finish_reason: OptStr<'a>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct FinishInteraction<'a> {
    status: OptStr<'a>,
    error: Option<WireError<'a>>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct FinishFrame<'a> {
    #[thin_serde(rename = "type")]
    kind: OptStr<'a>,
    code: OptCode<'a>,
    status: OptStr<'a>,
    stop_reason: OptStr<'a>,
    event_type: OptStr<'a>,
    error: Option<WireError<'a>>,
    response: Option<FinishResp<'a>>,
    incomplete_details: Option<FinishIncomplete<'a>>,
    delta: Option<FinishDelta<'a>>,
    choices: Option<Vec<FinishChoice<'a>>>,
    candidates: Option<Vec<FinishCandidate<'a>>>,
    interaction: Option<FinishInteraction<'a>>,
    output: Option<IgnoredAny>,
    outputs: Option<IgnoredAny>,
}

fn frame_error_fallback(f: &FinishFrame<'_>, prefer_top: bool) -> FinishKind {
    let nested = f.response.as_ref().and_then(|r| r.error.as_ref());
    let chosen = if prefer_top {
        f.error.as_ref().or(nested)
    } else {
        nested.or(f.error.as_ref())
    };
    chosen.map_or_else(
        || error_kind_from_parts(f.kind.as_deref(), f.code.as_deref(), f.status.as_deref()),
        WireError::to_finish_kind,
    )
}

fn finish_openai(kind: &str, f: &FinishFrame<'_>) -> Option<FinishKind> {
    let chat = || {
        f.choices
            .as_deref()
            .and_then(|c| c.first())
            .and_then(|c| c.finish_reason.as_deref())
            .and_then(finish_from_chat_reason)
    };
    match kind {
        "response.completed" => Some(FinishKind::Stop),
        "response.incomplete" => Some(finish_from_openai_incomplete_reason(
            f.response
                .as_ref()
                .and_then(|r| r.incomplete_details.as_ref())
                .and_then(|d| d.reason.as_deref()),
        )),
        "response.failed" => Some(frame_error_fallback(f, false)),
        "" if f.output.is_some() || f.status.as_deref().is_some() => match f.status.as_deref() {
            Some("completed") => Some(FinishKind::Stop),
            Some("incomplete") => Some(finish_from_openai_incomplete_reason(
                f.incomplete_details
                    .as_ref()
                    .and_then(|d| d.reason.as_deref()),
            )),
            Some("failed") => Some(
                f.error
                    .as_ref()
                    .filter(|e| e.is_present_error())
                    .map_or_else(
                        || FinishKind::Error {
                            retryable: true,
                            code: "failed".to_owned(),
                        },
                        WireError::to_finish_kind,
                    ),
            ),
            _ => chat(),
        },
        _ => chat(),
    }
}

fn finish_gemini(f: &FinishFrame<'_>) -> Option<FinishKind> {
    if let Some(reason) = f
        .candidates
        .as_deref()
        .and_then(|c| c.first())
        .and_then(|c| c.finish_reason.as_deref())
        .and_then(finish_from_gemini_reason)
    {
        return Some(reason);
    }
    if f.interaction
        .as_ref()
        .and_then(|i| i.status.as_deref())
        .or(f.status.as_deref())
        .is_some_and(|s| s.eq_ignore_ascii_case("requires_continuation"))
        || f.event_type.as_deref() == Some("interaction.requires_continuation")
    {
        return Some(FinishKind::Continuation);
    }
    let err = f
        .interaction
        .as_ref()
        .and_then(|i| i.error.as_ref())
        .or(f.error.as_ref());
    match f.event_type.as_deref() {
        Some("interaction.completed" | "interaction.complete") => {
            match f.interaction.as_ref().and_then(|i| i.status.as_deref()) {
                Some("requires_action") => Some(FinishKind::ToolUse),
                Some("incomplete") => Some(FinishKind::Length),
                _ => Some(FinishKind::Stop),
            }
        }
        Some("interaction.requires_action") => Some(FinishKind::ToolUse),
        Some("interaction.incomplete") => Some(FinishKind::Length),
        Some("interaction.failed") => finish_from_gemini_interaction_status(Some("failed"), err),
        None if f.outputs.is_some() || f.status.as_deref().is_some() => {
            finish_from_gemini_interaction_status(f.status.as_deref(), err)
        }
        _ => None,
    }
}

/// Standalone zero-DOM finish classifier for a raw JSON payload.
#[must_use]
pub fn finish_of_payload(dialect: ProviderDialect, payload: &str) -> Option<FinishKind> {
    finish_of_payload_with_event(dialect, None, payload)
}

/// Standalone zero-DOM finish classifier including SSE `event: error` headers.
#[must_use]
pub fn finish_of_payload_with_event(
    dialect: ProviderDialect,
    sse_event: Option<&str>,
    payload: &str,
) -> Option<FinishKind> {
    let is_sse_error = sse_event.is_some_and(|e| e.eq_ignore_ascii_case("error"));
    let Ok(f) = serde_json::from_str::<FinishFrame<'_>>(payload) else {
        return is_sse_error.then(|| error_from_raw_text(payload));
    };
    let kind = f.kind.as_deref().unwrap_or("");
    if let Some(err) = f.error.as_ref().filter(|e| e.is_present_error())
        && f.kind
            .as_deref()
            .is_none_or(|t| matches!(t, "error" | "response.error"))
    {
        return Some(err.to_finish_kind());
    }
    if kind == "response.error" {
        return Some(frame_error_fallback(&f, false));
    }
    let finish = match dialect {
        ProviderDialect::Anthropic => match kind {
            "message_delta" => f.delta.as_ref().and_then(|d| d.stop_reason.as_deref()),
            "message" => f.stop_reason.as_deref(),
            _ => None,
        }
        .and_then(finish_from_anthropic_stop_reason),
        ProviderDialect::OpenAi => finish_openai(kind, &f),
        ProviderDialect::CustomOpenAi => f
            .choices
            .as_deref()
            .and_then(|c| c.first())
            .and_then(|c| c.finish_reason.as_deref())
            .and_then(finish_from_chat_reason),
        ProviderDialect::GoogleGemini => finish_gemini(&f),
        ProviderDialect::Unknown => None,
    };
    finish.or_else(|| is_sse_error.then(|| frame_error_fallback(&f, true)))
}
