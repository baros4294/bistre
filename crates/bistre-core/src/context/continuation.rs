//! Exhaustive run disposition and bounded continuation classification/stitching for Persistent Mode.
//!
//! When a provider stream ends prematurely (`eof_without_finish`), hits `FinishKind::Length`,
//! exhausts the context window, or drops after emitting only thinking tokens with zero visible
//! answer, this module classifies the incomplete state, extracts bounded thought tails, and
//! stitches continued output into one coherent assistant turn without ever stepping down user
//! reasoning effort.

use bistre_protocol::{DiagnosticKey, RunStatus, UsageMetrics};

use crate::engine::continuation_plan::has_signed_reasoning;
use crate::engine::stream_stitch::compute_stitch_trim_bytes;
use crate::finish::FinishKind;
use crate::providers::StreamOutcome;
use crate::replay_policy::{
    ContinuationSegment, ReasoningBlock, ServerStateMeta, StoredToolCall, TurnOriginMeta,
};

/// Maximum automatic continuation attempts per turn in Persistent Mode.
pub(crate) const MAX_AUTO_CONTINUATIONS: u32 = 3;

/// Why a streamed reply did not finish cleanly.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum IncompleteReason {
    /// Socket/SSE stream ended before any dialect terminal frame (`eof_without_finish`).
    StreamInterrupted,
    /// Provider hit output token ceiling (`FinishKind::Length`).
    LengthTruncated,
    /// Provider exhausted the total context window (`model_context_window_exceeded`).
    ContextWindowExceeded,
    /// Stream produced reasoning tokens only with zero visible answer and zero tool calls.
    ThinkingOnlyStop,
}

impl IncompleteReason {
    pub(crate) const fn diagnostic_key(self) -> DiagnosticKey {
        match self {
            Self::LengthTruncated => DiagnosticKey::ProviderReplyTruncated,
            Self::ContextWindowExceeded => DiagnosticKey::ProviderContextOverflow,
            Self::StreamInterrupted | Self::ThinkingOnlyStop => {
                DiagnosticKey::ProviderStreamInterrupted
            }
        }
    }

    pub(crate) const fn detail_code(self) -> Option<&'static str> {
        match self {
            Self::StreamInterrupted => Some("eof_without_finish"),
            Self::ThinkingOnlyStop => Some("thinking_only_stop"),
            Self::ContextWindowExceeded => Some("context_window_exceeded"),
            Self::LengthTruncated => None,
        }
    }
}

/// Exhaustive final outcome of a durable agent run (eliminates boolean completion bugs).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum RunDisposition {
    Completed,
    Incomplete(IncompleteReason),
    Cancelled,
    Failed(String),
}

impl RunDisposition {
    pub(crate) fn classify(
        cancelled: bool,
        failed_key: Option<String>,
        incomplete: Option<IncompleteReason>,
    ) -> Self {
        if cancelled {
            Self::Cancelled
        } else if let Some(key) = failed_key {
            Self::Failed(key)
        } else if let Some(reason) = incomplete {
            Self::Incomplete(reason)
        } else {
            Self::Completed
        }
    }

    pub(crate) const fn is_failed(&self) -> bool {
        matches!(self, Self::Failed(_))
    }

    pub(crate) const fn run_status(&self) -> RunStatus {
        match self {
            Self::Completed => RunStatus::Completed,
            Self::Incomplete(_) => RunStatus::Incomplete,
            Self::Cancelled => RunStatus::Cancelled,
            Self::Failed(_) => RunStatus::Failed,
        }
    }

    pub(crate) fn error_key(&self) -> Option<String> {
        match self {
            Self::Failed(key) => Some(key.clone()),
            Self::Incomplete(reason) => Some(reason.diagnostic_key().as_key().to_owned()),
            Self::Completed | Self::Cancelled => None,
        }
    }

    pub(crate) const fn is_stopped_or_failed(&self) -> bool {
        !matches!(self, Self::Completed)
    }
}

/// Initial continuation context seeded by an explicit user `Continue` action on an incomplete node.
#[derive(Debug, Clone)]
pub(crate) struct ContinuationSeed {
    pub(crate) source_node_id: String,
    pub(crate) partial_text: String,
    pub(crate) thinking_text: String,
    pub(crate) reasoning_blocks: Vec<ReasoningBlock>,
    pub(crate) tool_calls: Vec<StoredToolCall>,
    pub(crate) continuation_segments: Vec<ContinuationSegment>,
    pub(crate) origin: Option<TurnOriginMeta>,
    pub(crate) server_state: Option<ServerStateMeta>,
    pub(crate) store_enabled: bool,
    pub(crate) usage: UsageMetrics,
    pub(crate) reason: IncompleteReason,
}

/// Classifies whether a non-cancelled stream outcome stopped before producing a complete reply.
#[must_use]
pub(crate) fn classify_incomplete(res: &StreamOutcome) -> Option<IncompleteReason> {
    if res.cancelled {
        return None;
    }
    let has_text = !res.full_text.trim().is_empty();
    let has_thinking =
        !res.thinking_text.trim().is_empty() || has_signed_reasoning(&res.reasoning_blocks);
    if res.interrupted {
        if !has_text && has_thinking && res.tool_calls.is_empty() && res.media.is_empty() {
            return Some(IncompleteReason::ThinkingOnlyStop);
        }
        return Some(IncompleteReason::StreamInterrupted);
    }
    if matches!(res.finish, Some(FinishKind::ContextWindowExceeded)) {
        return Some(IncompleteReason::ContextWindowExceeded);
    }
    if !res.tool_calls.is_empty() || !res.media.is_empty() {
        return None;
    }
    if matches!(
        res.finish,
        Some(FinishKind::PauseTurn | FinishKind::Refusal)
    ) {
        return None;
    }
    if !has_text && has_thinking {
        return Some(IncompleteReason::ThinkingOnlyStop);
    }
    if matches!(res.finish, Some(FinishKind::Length)) {
        return Some(IncompleteReason::LengthTruncated);
    }
    None
}

/// Extracts at most `max_chars` from the tail of `thinking`, preferring a paragraph boundary.
#[must_use]
pub(crate) fn extract_thought_tail(thinking: &str, max_chars: usize) -> String {
    let trimmed = thinking.trim();
    if trimmed.is_empty() || max_chars == 0 {
        return String::new();
    }
    let total = trimmed.chars().count();
    if total <= max_chars {
        return trimmed.to_owned();
    }
    let skip = total.saturating_sub(max_chars);
    let byte_start = trimmed.char_indices().nth(skip).map_or(0, |(idx, _)| idx);
    let slice = trimmed.get(byte_start..).unwrap_or(trimmed);
    if let Some((head, tail)) = slice.split_once("\n\n")
        && head.len() < slice.len() / 2
    {
        return tail.trim().to_owned();
    }
    if let Some((head, tail)) = slice.split_once('\n')
        && head.len() < slice.len() / 3
    {
        return tail.trim().to_owned();
    }
    slice.trim().to_owned()
}

/// Stitches a continuation stream outcome onto the accumulated in-flight turn outcome using
/// boundary-safe overlap/fence deduplication and lossless usage/tier merging.
pub(crate) fn stitch_outcome(acc: &mut StreamOutcome, next: StreamOutcome) {
    if !next.full_text.is_empty() {
        let trim = compute_stitch_trim_bytes(&acc.full_text, &next.full_text);
        if let Some(tail) = next.full_text.get(trim..) {
            acc.full_text.push_str(tail);
        }
    }
    if !next.thinking_text.trim().is_empty() {
        if !acc.thinking_text.trim().is_empty() {
            acc.thinking_text.push_str("\n\n");
        }
        acc.thinking_text.push_str(&next.thinking_text);
    }
    acc.thinking_duration_ms = acc
        .thinking_duration_ms
        .saturating_add(next.thinking_duration_ms);
    acc.reasoning_blocks.extend(next.reasoning_blocks);
    acc.tool_calls.extend(next.tool_calls);
    acc.media.extend(next.media);
    acc.grounding.extend(next.grounding);
    acc.notices.extend(next.notices);
    merge_usage_totals(&mut acc.usage, &next.usage);
    if next.provider_response_id.is_some() {
        acc.provider_response_id = next.provider_response_id;
    }
    if next.last_event_id.is_some() {
        acc.last_event_id = next.last_event_id;
    }
    if next.last_sequence_number.is_some() {
        acc.last_sequence_number = next.last_sequence_number;
    }
    acc.continuation_token = next.continuation_token;
    acc.dropped_incomplete_tool_calls |= next.dropped_incomplete_tool_calls;
    acc.dispatched |= next.dispatched;
    acc.background_in_progress = next.background_in_progress;
    if next.origin.is_some() {
        acc.origin = next.origin;
        acc.store_enabled = next.store_enabled;
    }
    acc.cancelled = next.cancelled;
    acc.interrupted = next.interrupted;
    acc.finish = next.finish;
}

pub(crate) fn merge_usage_totals(acc: &mut UsageMetrics, next: &UsageMetrics) {
    if acc.initial_input_tokens == 0 && acc.input_tokens > 0 {
        acc.initial_input_tokens = acc.input_tokens;
    } else if acc.initial_input_tokens == 0 {
        acc.initial_input_tokens = next.initial_input_tokens;
    }
    acc.input_tokens = acc.input_tokens.saturating_add(next.input_tokens);
    acc.output_tokens = acc.output_tokens.saturating_add(next.output_tokens);
    acc.reasoning_tokens = acc.reasoning_tokens.saturating_add(next.reasoning_tokens);
    acc.cached_input_tokens = acc
        .cached_input_tokens
        .saturating_add(next.cached_input_tokens);
    acc.cache_creation_input_tokens = acc
        .cache_creation_input_tokens
        .saturating_add(next.cache_creation_input_tokens);
    acc.cache_creation_1h_input_tokens = acc
        .cache_creation_1h_input_tokens
        .saturating_add(next.cache_creation_1h_input_tokens);
    acc.web_searches = acc.web_searches.saturating_add(next.web_searches);
    acc.code_sessions = acc.code_sessions.saturating_add(next.code_sessions);
    acc.output_image_tokens = acc
        .output_image_tokens
        .saturating_add(next.output_image_tokens);
    acc.output_audio_tokens = acc
        .output_audio_tokens
        .saturating_add(next.output_audio_tokens);
    acc.fast_speed |= next.fast_speed;
    acc.priority_tier |= next.priority_tier;
    acc.flex_tier |= next.flex_tier;
    acc.estimated_cost_micros = acc
        .estimated_cost_micros
        .saturating_add(next.estimated_cost_micros);
    acc.usage_estimated |= next.usage_estimated;
}

/// Builds a lossless [`ContinuationSeed`] and resolved `parent_id` from a persisted incomplete
/// assistant node for manual `continue_turn`. Rejects parentless targets cleanly.
pub(crate) fn build_continuation_seed(
    target: bistre_protocol::NodeRecord,
) -> bistre_protocol::BistreResult<(String, ContinuationSeed)> {
    let parent_id = target.parent_id.clone().ok_or_else(|| {
        bistre_protocol::BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "continue_turn_parentless",
        )
    })?;
    let parsed_meta =
        crate::replay_policy::parse_turn_wire_meta(target.provider_meta_json.as_deref());
    let raw_meta = target.provider_meta_json.as_deref().and_then(|raw| {
        let Ok(v) = serde_json::from_str::<serde_json::Value>(raw) else {
            return None;
        };
        Some(v)
    });
    let thinking_text = raw_meta
        .as_ref()
        .and_then(|v| v.get("thinking_text"))
        .and_then(serde_json::Value::as_str)
        .unwrap_or_default()
        .to_owned();
    let truncated = raw_meta
        .as_ref()
        .and_then(|v| v.get("truncated"))
        .and_then(serde_json::Value::as_bool)
        .unwrap_or(false);
    let reason = if target.content.trim().is_empty() && !thinking_text.trim().is_empty() {
        IncompleteReason::ThinkingOnlyStop
    } else if truncated {
        IncompleteReason::LengthTruncated
    } else {
        IncompleteReason::StreamInterrupted
    };
    let usage = raw_meta
        .as_ref()
        .map_or_else(UsageMetrics::default, parse_stored_usage_metrics);
    let store_enabled = parsed_meta
        .server_state
        .as_ref()
        .is_some_and(|ss| ss.store_enabled);
    Ok((
        parent_id,
        ContinuationSeed {
            source_node_id: target.id,
            partial_text: target.content,
            thinking_text,
            reasoning_blocks: parsed_meta.reasoning_blocks,
            tool_calls: parsed_meta.tool_calls,
            continuation_segments: parsed_meta.continuation_segments,
            origin: parsed_meta.origin,
            server_state: parsed_meta.server_state,
            store_enabled,
            usage,
            reason,
        },
    ))
}

fn parse_stored_usage_metrics(meta: &serde_json::Value) -> UsageMetrics {
    let u64_f = |k: &str| meta.get(k).and_then(serde_json::Value::as_u64).unwrap_or(0);
    let bool_f = |k: &str| {
        meta.get(k)
            .and_then(serde_json::Value::as_bool)
            .unwrap_or(false)
    };
    let cost_micros = meta
        .get("cost_micros")
        .or_else(|| meta.get("estimated_cost_micros"))
        .and_then(serde_json::Value::as_i64)
        .unwrap_or(0);
    UsageMetrics {
        input_tokens: u64_f("input_tokens"),
        output_tokens: u64_f("output_tokens"),
        reasoning_tokens: u64_f("reasoning_tokens"),
        cached_input_tokens: u64_f("cached_input_tokens"),
        cache_creation_input_tokens: u64_f("cache_creation_input_tokens"),
        cache_creation_1h_input_tokens: u64_f("cache_creation_1h_input_tokens"),
        initial_input_tokens: u64_f("initial_input_tokens"),
        web_searches: u64_f("web_searches"),
        code_sessions: u64_f("code_sessions"),
        output_image_tokens: u64_f("output_image_tokens"),
        output_audio_tokens: u64_f("output_audio_tokens"),
        fast_speed: bool_f("fast_speed"),
        priority_tier: bool_f("priority_tier"),
        flex_tier: bool_f("flex_tier"),
        estimated_cost_micros: bistre_protocol::MoneyMicros::from_micros(cost_micros),
        usage_estimated: bool_f("usage_estimated"),
        ..UsageMetrics::default()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn empty_outcome() -> StreamOutcome {
        StreamOutcome::default()
    }

    #[test]
    fn classifies_thinking_only_eof_as_incomplete_never_completed() {
        let mut out = empty_outcome();
        out.thinking_text = "Analyzing scene structure...".to_owned();
        out.interrupted = true;
        let reason = classify_incomplete(&out);
        assert_eq!(reason, Some(IncompleteReason::ThinkingOnlyStop));
        let disp = RunDisposition::classify(false, None, reason);
        assert_eq!(disp.run_status(), RunStatus::Incomplete);
    }

    #[test]
    fn classifies_partial_text_eof_length_and_context_overflow() {
        let mut eof = empty_outcome();
        eof.full_text = "Half a sentence".to_owned();
        eof.interrupted = true;
        assert_eq!(
            classify_incomplete(&eof),
            Some(IncompleteReason::StreamInterrupted)
        );

        let mut len = empty_outcome();
        len.full_text = "Cut off at limit".to_owned();
        len.finish = Some(FinishKind::Length);
        assert_eq!(
            classify_incomplete(&len),
            Some(IncompleteReason::LengthTruncated)
        );

        let mut ctx = empty_outcome();
        ctx.full_text = "Ran out of context".to_owned();
        ctx.finish = Some(FinishKind::ContextWindowExceeded);
        assert_eq!(
            classify_incomplete(&ctx),
            Some(IncompleteReason::ContextWindowExceeded)
        );
    }

    #[test]
    fn extract_thought_tail_bounds_and_preserves_utf8() {
        let text = "First paragraph.\n\nSecond paragraph with café.\n\nFinal conclusion.";
        let tail = extract_thought_tail(text, 35);
        assert!(tail.chars().count() <= 35);
        assert!(tail.contains("Final conclusion."));
    }
}
