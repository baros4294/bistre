//! How a streamed reply ended, parsed from each dialect's terminal frames into one
//! typed [`FinishKind`] without constructing a `serde_json::Value` DOM tree.
//! Values verified against live official docs (Anthropic `stop_reason` and the `error` event,
//! `OpenAI` `incomplete_details.reason`, `response.failed` `ResponseError {code, message}`,
//! Chat `finish_reason`, Gemini `FinishReason` including `CONTINUATION`, and Interactions
//! `interaction.*` events).

mod classify;
mod wire_de;
mod wire_error;

pub use classify::{
    finish_from_anthropic_stop_reason, finish_from_chat_reason,
    finish_from_gemini_interaction_status, finish_from_gemini_reason,
    finish_from_openai_incomplete_reason, finish_of_payload, finish_of_payload_with_event,
};
pub use wire_de::{
    IsNonNull, OptBool, OptCode, OptStr, OptU64, de_is_non_null, de_opt_bool, de_opt_code,
    de_opt_str, de_opt_u64,
};
pub use wire_error::{
    WireError, WireErrorObj, error_from_raw_text, error_kind_from_obj, error_kind_from_parts,
    extract_error_message, provider_reason, sanitize_reason,
};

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

/// Typed terminal finish classification for a streamed provider reply.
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

#[cfg(test)]
mod tests;
