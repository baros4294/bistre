//! Provider `/models` catalog parsing, shared zero-DOM usage/annotation wire structs,
//! and test inspection entry points backed by the single-pass dialect decoders.

mod models;
mod usage;

#[cfg(test)]
use bistre_protocol::{ProviderDialect, UsageMetrics};

#[cfg(test)]
use crate::wire_stream::StreamState;

#[cfg(test)]
pub(crate) use models::parse_models_payload;
pub(crate) use models::parse_models_payload_str;
pub(super) use usage::{
    WireAnnotation, WireUsage, absorb_wire_annotation, merge_anthropic_usage, merge_gemini_usage,
    merge_openai_usage, merge_service_tier_str,
};

/// Returns `true` when `raw` is a JSON object with at least one member (zero-DOM).
pub(super) fn is_non_empty_json_object(raw: &str) -> bool {
    let trimmed = raw.trim();
    let Some(rest) = trimmed.strip_prefix('{') else {
        return false;
    };
    !rest.trim_start().starts_with('}')
}

/// Converts an optional `u64` wire index into `usize`, falling back to `default`.
pub(super) fn opt_usize_index(v: Option<u64>, default: usize) -> usize {
    v.and_then(|n| crate::ok_opt(usize::try_from(n)))
        .unwrap_or(default)
}

/// Extracts incremental text delta (or non-streaming plain-JSON reply text) across all 4 dialects.
#[cfg(test)]
pub(crate) fn extract_sse_delta(dialect: ProviderDialect, json_str: &str) -> Option<String> {
    let mut state = StreamState::default();
    match state.decode_payload_once(dialect, false, json_str) {
        Ok(d) => d.text.map(std::borrow::Cow::into_owned),
        Err(_) => None,
    }
}

/// Extracts incremental text delta on a frame already constructed as JSON.
#[cfg(test)]
pub(crate) fn delta_of_frame(dialect: ProviderDialect, val: &serde_json::Value) -> Option<String> {
    extract_sse_delta(dialect, &val.to_string())
}

/// Extracts incremental reasoning/thinking deltas across all 4 dialects.
#[cfg(test)]
pub(crate) fn extract_sse_thinking_delta(
    dialect: ProviderDialect,
    json_str: &str,
) -> Option<String> {
    let mut state = StreamState::default();
    match state.decode_payload_once(dialect, false, json_str) {
        Ok(d) => d.thinking.map(std::borrow::Cow::into_owned),
        Err(_) => None,
    }
}

/// Extracts incremental reasoning/thinking delta on a frame already constructed as JSON.
#[cfg(test)]
pub(crate) fn thinking_delta_of_frame(
    dialect: ProviderDialect,
    val: &serde_json::Value,
) -> Option<String> {
    extract_sse_thinking_delta(dialect, &val.to_string())
}

/// Extracts exact integer token counts from SSE lifecycle frames across all 4 supported dialects.
#[cfg(test)]
pub(crate) fn merge_sse_usage(dialect: ProviderDialect, json_str: &str, usage: &mut UsageMetrics) {
    let mut state = StreamState::default();
    core::mem::swap(&mut state.out.usage, usage);
    let _decoded = state.decode_payload_once(dialect, false, json_str);
    core::mem::swap(&mut state.out.usage, usage);
}

/// Merges usage metrics on a frame already constructed as JSON.
#[cfg(test)]
pub(crate) fn merge_usage_of_frame(
    dialect: ProviderDialect,
    val: &serde_json::Value,
    usage: &mut UsageMetrics,
) {
    merge_sse_usage(dialect, &val.to_string(), usage);
}

/// Returns `true` when `payload` is the dialect's end-of-reply marker.
#[cfg(test)]
pub(crate) fn is_terminal_event(dialect: ProviderDialect, payload: &str) -> bool {
    if payload.trim() == "[DONE]" {
        return true;
    }
    let mut state = StreamState::default();
    state
        .decode_payload_once(dialect, false, payload)
        .is_ok_and(|d| d.soft_terminal)
}

/// Returns `true` when a frame is a soft or hard terminal frame for `dialect`.
#[cfg(test)]
pub(crate) fn is_terminal_frame(dialect: ProviderDialect, val: &serde_json::Value) -> bool {
    is_terminal_event(dialect, &val.to_string())
}

/// Returns `true` for unambiguous end-of-stream frames after which no further SSE frames
/// (including trailing usage frames) can arrive, so keep-alive proxies cannot stall EOF reads.
#[cfg(test)]
pub(crate) fn is_hard_terminal_frame(dialect: ProviderDialect, val: &serde_json::Value) -> bool {
    let mut state = StreamState::default();
    state
        .decode_payload_once(dialect, false, &val.to_string())
        .is_ok_and(|d| d.hard_terminal)
}
