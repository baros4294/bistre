//! How a streamed reply ended, parsed from each dialect's terminal frames into one
//! typed [`FinishKind`] without constructing a `serde_json::Value` DOM tree.
//! Values verified against live official docs (Anthropic `stop_reason` and the `error` event,
//! `OpenAI` `incomplete_details.reason`, `response.failed` `ResponseError {code, message}`,
//! Chat `finish_reason`, Gemini `FinishReason` including `CONTINUATION`, and Interactions
//! `interaction.*` events).

mod wire_de;

use std::borrow::Cow;

use serde::Deserialize;
use serde::de::IgnoredAny;

pub use wire_de::{
    IsNonNull, OptBool, OptCode, OptStr, OptU64, de_is_non_null, de_opt_bool, de_opt_code,
    de_opt_str, de_opt_u64,
};

use crate::ProviderDialect;

/// Stream termination progress: `Soft` allows trailing usage frames; `Hard` ends the SSE read loop.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub enum StreamTerminal {
    #[default]
    Open,
    Soft,
    Hard,
}

impl StreamTerminal {
    #[must_use]
    pub const fn is_seen(self) -> bool {
        !matches!(self, Self::Open)
    }

    #[must_use]
    pub const fn is_hard(self) -> bool {
        matches!(self, Self::Hard)
    }

    pub fn mark_soft(&mut self) {
        if matches!(self, Self::Open) {
            *self = Self::Soft;
        }
    }

    pub fn mark_hard(&mut self) {
        *self = Self::Hard;
    }
}

/// Longest provider-written error detail kept.
pub const MAX_REASON_CHARS: usize = 200;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FinishKind {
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

/// Typed zero-DOM representation of a structured provider error object.
#[derive(Debug, Default, bistre_protocol_macros::MapDeserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
pub struct WireErrorObj<'a> {
    #[serde(rename = "type")]
    pub kind: OptCode<'a>,
    pub code: OptCode<'a>,
    pub status: OptCode<'a>,
    pub message: OptStr<'a>,
}

/// Typed zero-DOM representation of a provider `"error"` field (object, string, or ignored).
#[derive(Debug)]
pub enum WireError<'a> {
    Obj(WireErrorObj<'a>),
    Str(Cow<'a, str>),
    Other(IgnoredAny),
}

impl<'de: 'a, 'a> Deserialize<'de> for WireError<'a> {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct WireErrorVisitor;

        impl<'de> serde::de::Visitor<'de> for WireErrorVisitor {
            type Value = WireError<'de>;

            fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str("a provider error object, string, or ignored JSON value")
            }

            fn visit_borrowed_str<E: serde::de::Error>(
                self,
                v: &'de str,
            ) -> Result<Self::Value, E> {
                Ok(WireError::Str(Cow::Borrowed(v)))
            }

            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(WireError::Str(Cow::Owned(v.to_owned())))
            }

            fn visit_string<E: serde::de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(WireError::Str(Cow::Owned(v)))
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                map: A,
            ) -> Result<Self::Value, A::Error> {
                WireErrorObj::deserialize(serde::de::value::MapAccessDeserializer::new(map))
                    .map(WireError::Obj)
            }

            fn visit_bool<E: serde::de::Error>(self, _v: bool) -> Result<Self::Value, E> {
                Ok(WireError::Other(IgnoredAny))
            }

            fn visit_i64<E: serde::de::Error>(self, _v: i64) -> Result<Self::Value, E> {
                Ok(WireError::Other(IgnoredAny))
            }

            fn visit_u64<E: serde::de::Error>(self, _v: u64) -> Result<Self::Value, E> {
                Ok(WireError::Other(IgnoredAny))
            }

            fn visit_f64<E: serde::de::Error>(self, _v: f64) -> Result<Self::Value, E> {
                Ok(WireError::Other(IgnoredAny))
            }

            fn visit_none<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(WireError::Other(IgnoredAny))
            }

            fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(WireError::Other(IgnoredAny))
            }

            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(WireError::Other(IgnoredAny))
            }
        }

        deserializer.deserialize_any(WireErrorVisitor)
    }
}

impl WireError<'_> {
    #[must_use]
    pub const fn is_object(&self) -> bool {
        matches!(self, Self::Obj(_))
    }

    #[must_use]
    pub fn is_present_error(&self) -> bool {
        match self {
            Self::Obj(_) => true,
            Self::Str(s) => !s.trim().is_empty(),
            Self::Other(_) => false,
        }
    }

    #[must_use]
    pub fn obj_message(&self) -> Option<&str> {
        match self {
            Self::Obj(obj) => obj.message.as_deref(),
            Self::Str(_) | Self::Other(_) => None,
        }
    }

    #[must_use]
    pub fn str_message(&self) -> Option<&str> {
        match self {
            Self::Str(s) => Some(s.as_ref()),
            Self::Obj(_) | Self::Other(_) => None,
        }
    }

    #[must_use]
    pub fn to_finish_kind(&self) -> FinishKind {
        match self {
            Self::Obj(obj) => error_kind_from_obj(obj),
            Self::Str(s) => error_from_raw_text(s),
            Self::Other(_) => FinishKind::Error {
                retryable: false,
                code: "error".to_owned(),
            },
        }
    }
}

/// The provider's own words about an error, bounded and stripped of control characters and of
/// the `;` and `=` separators diagnostic details use.
#[must_use]
pub fn sanitize_reason(raw: &str) -> String {
    raw.chars()
        .filter(|c| !c.is_control())
        .map(|c| if matches!(c, ';' | '=') { ',' } else { c })
        .collect::<String>()
        .trim()
        .chars()
        .take(MAX_REASON_CHARS)
        .collect()
}

/// The human message of a provider error body, if it has one (zero-DOM).
#[must_use]
pub fn provider_reason(body: &str) -> Option<String> {
    #[derive(Default, bistre_protocol_macros::MapDeserialize)]
    #[serde(default, bound(deserialize = "'de: 'a"))]
    struct InnerResp<'a> {
        error: Option<WireError<'a>>,
    }
    #[derive(Default, bistre_protocol_macros::MapDeserialize)]
    #[serde(default, bound(deserialize = "'de: 'a"))]
    struct ReasonFrame<'a> {
        error: Option<WireError<'a>>,
        response: Option<InnerResp<'a>>,
        message: OptStr<'a>,
    }
    let Ok(frame) = serde_json::from_str::<ReasonFrame<'_>>(body.trim()) else {
        return None;
    };
    let msg = extract_error_message(
        frame.error.as_ref(),
        frame.response.as_ref().and_then(|r| r.error.as_ref()),
        frame.message.as_deref(),
    )?;
    let clean = sanitize_reason(msg);
    (!clean.is_empty()).then_some(clean)
}

/// Extracts the raw human error message from already-decoded error fields without re-parsing.
#[must_use]
pub fn extract_error_message<'a>(
    top_error: Option<&'a WireError<'a>>,
    nested_error: Option<&'a WireError<'a>>,
    top_message: Option<&'a str>,
) -> Option<&'a str> {
    top_error
        .and_then(WireError::obj_message)
        .or_else(|| nested_error.and_then(WireError::obj_message))
        .or(top_message)
        .or_else(|| top_error.and_then(WireError::str_message))
}

const RETRYABLE_CODES: &str = "overloaded_error|api_error|timeout_error|server_error|rate_limit_exceeded|rate_limit_error|unavailable|internal|resource_exhausted|deadline_exceeded|upstream_error|service_unavailable|bad_gateway|gateway_timeout|too_many_requests";
const RETRYABLE_TEXT_MARKERS: &str = "429|500|502|503|504|529|rate limit|rate_limit|overloaded|temporarily|timeout|bad gateway|service unavailable|try again";

fn is_retryable_error_code(code: &str) -> bool {
    let trimmed = code.trim();
    if let Ok(status) = trimmed.parse::<u16>() {
        return matches!(status, 408 | 409 | 425 | 429 | 500..=599);
    }
    RETRYABLE_CODES
        .split('|')
        .any(|c| trimmed.eq_ignore_ascii_case(c))
}

#[must_use]
pub fn error_from_raw_text(raw: &str) -> FinishKind {
    let clean = sanitize_reason(raw);
    let lower = raw.to_ascii_lowercase();
    let retryable = is_retryable_error_code(&lower)
        || RETRYABLE_TEXT_MARKERS.split('|').any(|m| lower.contains(m));
    FinishKind::Error {
        retryable,
        code: if clean.is_empty() {
            "error".to_owned()
        } else {
            clean
        },
    }
}

/// Classifies a structured provider error object into [`FinishKind::Error`].
#[must_use]
pub fn error_kind_from_obj(err: &WireErrorObj<'_>) -> FinishKind {
    error_kind_from_parts(
        err.kind.as_deref(),
        err.code.as_deref(),
        err.status.as_deref(),
    )
}

/// Classifies optional `(type, code, status)` error fields into [`FinishKind::Error`].
#[must_use]
pub fn error_kind_from_parts(
    kind: Option<&str>,
    code: Option<&str>,
    status: Option<&str>,
) -> FinishKind {
    let fields = [kind, code, status];
    let retryable = fields.iter().flatten().any(|c| is_retryable_error_code(c));
    let chosen = fields
        .iter()
        .flatten()
        .find(|c| **c != "error")
        .or_else(|| fields.iter().flatten().next())
        .copied()
        .unwrap_or("error");
    FinishKind::Error {
        retryable,
        code: chosen.to_owned(),
    }
}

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
        Some("failed") => Some(err.filter(|e| e.is_object()).map_or_else(
            || FinishKind::Error {
                retryable: true,
                code: "interaction_failed".to_owned(),
            },
            WireError::to_finish_kind,
        )),
        _ => None,
    }
}

#[derive(Default, bistre_protocol_macros::MapDeserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct FinishIncomplete<'a> {
    reason: OptStr<'a>,
}

#[derive(Default, bistre_protocol_macros::MapDeserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct FinishResp<'a> {
    incomplete_details: Option<FinishIncomplete<'a>>,
    error: Option<WireError<'a>>,
}

#[derive(Default, bistre_protocol_macros::MapDeserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct FinishDelta<'a> {
    stop_reason: OptStr<'a>,
}

#[derive(Default, bistre_protocol_macros::MapDeserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct FinishChoice<'a> {
    finish_reason: OptStr<'a>,
}

#[derive(Default, bistre_protocol_macros::MapDeserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct FinishCandidate<'a> {
    #[serde(rename = "finishReason")]
    finish_reason: OptStr<'a>,
}

#[derive(Default, bistre_protocol_macros::MapDeserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct FinishInteraction<'a> {
    status: OptStr<'a>,
    error: Option<WireError<'a>>,
}

#[derive(Default, bistre_protocol_macros::MapDeserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct FinishFrame<'a> {
    #[serde(rename = "type")]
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
            Some("failed") => Some(f.error.as_ref().filter(|e| e.is_object()).map_or_else(
                || FinishKind::Error {
                    retryable: true,
                    code: "failed".to_owned(),
                },
                WireError::to_finish_kind,
            )),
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
    let Ok(f) = serde_json::from_str::<FinishFrame<'_>>(payload) else {
        return None;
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
    finish.or_else(|| {
        sse_event
            .is_some_and(|e| e.eq_ignore_ascii_case("error"))
            .then(|| frame_error_fallback(&f, true))
    })
}

#[cfg(test)]
mod tests;
