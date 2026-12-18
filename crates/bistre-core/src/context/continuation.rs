//! Exhaustive run disposition and bounded client-side continuation recovery for Persistent Mode.
//!
//! When a provider stream ends prematurely (`eof_without_finish`), hits `FinishKind::Length`, or
//! drops after emitting only thinking tokens with zero visible answer, this module classifies the
//! incomplete state, builds bounded recovery turns (preserving partial text or trailing thought
//! notes), steps down thinking effort temporarily on repeated thinking-only EOFs, and stitches
//! continued output into one coherent assistant turn.

use bistre_protocol::{DiagnosticKey, NodeRecord, NodeRole, RunStatus};

use crate::finish::FinishKind;
use crate::providers::StreamOutcome;

/// Maximum automatic continuation attempts per turn in Persistent Mode.
pub(crate) const MAX_AUTO_CONTINUATIONS: u32 = 3;

/// Maximum trailing characters carried forward from an interrupted thinking-only turn.
pub(crate) const MAX_CONTINUATION_THOUGHT_CHARS: usize = 3_000;

/// Why a streamed reply did not finish cleanly.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum IncompleteReason {
    /// Socket/SSE stream ended before any dialect terminal frame (`eof_without_finish`).
    StreamInterrupted,
    /// Provider hit output token ceiling (`FinishKind::Length`).
    LengthTruncated,
    /// Stream produced reasoning tokens only with zero visible answer and zero tool calls.
    ThinkingOnlyStop,
}

impl IncompleteReason {
    pub(crate) const fn diagnostic_key(self) -> DiagnosticKey {
        match self {
            Self::LengthTruncated => DiagnosticKey::ProviderReplyTruncated,
            Self::StreamInterrupted | Self::ThinkingOnlyStop => {
                DiagnosticKey::ProviderStreamInterrupted
            }
        }
    }

    pub(crate) const fn detail_code(self) -> Option<&'static str> {
        match self {
            Self::StreamInterrupted => Some("eof_without_finish"),
            Self::ThinkingOnlyStop => Some("thinking_only_stop"),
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
    pub(crate) partial_text: String,
    pub(crate) thinking_text: String,
    pub(crate) reason: IncompleteReason,
}

/// Classifies whether a non-cancelled stream outcome stopped before producing a complete reply.
#[must_use]
pub(crate) fn classify_incomplete(res: &StreamOutcome) -> Option<IncompleteReason> {
    if res.cancelled {
        return None;
    }
    let has_text = !res.full_text.trim().is_empty();
    let has_thinking = !res.thinking_text.trim().is_empty();
    if res.interrupted {
        if !has_text && has_thinking && res.tool_calls.is_empty() && res.media.is_empty() {
            return Some(IncompleteReason::ThinkingOnlyStop);
        }
        return Some(IncompleteReason::StreamInterrupted);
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

/// Temporarily steps reasoning effort down by one notch on repeated thinking-only EOFs so the
/// recovery request emits visible prose instead of hitting the same upstream timeout again.
#[must_use]
pub(crate) fn step_down_reasoning_effort(current: &str) -> Option<&'static str> {
    match current.trim().to_ascii_lowercase().as_str() {
        "max" | "xhigh" => Some("high"),
        "high" => Some("medium"),
        "medium" | "adaptive" | "" => Some("low"),
        _ => None,
    }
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

/// Appends synthetic in-memory recovery messages to `history` (never persisted as user chat bubbles)
/// so the continuation request picks up cleanly from partial text or prior thinking notes.
pub(crate) fn append_recovery_turns(
    history: &mut Vec<NodeRecord>,
    thread_id: &str,
    partial_text: &str,
    thinking_text: &str,
    reason: IncompleteReason,
) {
    let partial = partial_text.trim_end();
    if !partial.is_empty() {
        history.push(NodeRecord {
            id: "continuation-partial-assistant".to_owned(),
            thread_id: thread_id.to_owned(),
            parent_id: history.last().map(|n| n.id.clone()),
            role: NodeRole::Assistant,
            content: partial.to_owned(),
            provider_meta_json: None,
            created_at_ms: 0,
        });
        let prompt = match reason {
            IncompleteReason::LengthTruncated => {
                "Your previous response hit the output length limit. Continue directly from where you stopped without repeating any text already written."
            }
            _ => {
                "Your previous response stream was interrupted before finishing. Continue directly from the exact cutoff without repeating any text already written."
            }
        };
        history.push(NodeRecord {
            id: "continuation-resume-user".to_owned(),
            thread_id: thread_id.to_owned(),
            parent_id: Some("continuation-partial-assistant".to_owned()),
            role: NodeRole::User,
            content: prompt.to_owned(),
            provider_meta_json: None,
            created_at_ms: 0,
        });
        return;
    }

    let tail = extract_thought_tail(thinking_text, MAX_CONTINUATION_THOUGHT_CHARS);
    let instruction = if tail.is_empty() {
        "Your previous response stopped before producing visible output. Write the complete final response now.".to_owned()
    } else {
        format!(
            "Your previous stream stopped after planning and before emitting the visible answer. Do not re-analyze from scratch; use your prior notes below and write the complete final response now.\n\n[Prior planning notes]\n{tail}"
        )
    };
    if let Some(last) = history.last_mut()
        && last.role == NodeRole::User
    {
        last.content.push_str("\n\n");
        last.content.push_str(&instruction);
    } else {
        history.push(NodeRecord {
            id: "continuation-thinking-user".to_owned(),
            thread_id: thread_id.to_owned(),
            parent_id: history.last().map(|n| n.id.clone()),
            role: NodeRole::User,
            content: instruction,
            provider_meta_json: None,
            created_at_ms: 0,
        });
    }
}

/// Stitches a continuation stream outcome onto the accumulated in-flight turn outcome.
pub(crate) fn stitch_outcome(acc: &mut StreamOutcome, next: StreamOutcome) {
    if !next.full_text.is_empty() {
        acc.full_text.push_str(&next.full_text);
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
    acc.usage.input_tokens = acc
        .usage
        .input_tokens
        .saturating_add(next.usage.input_tokens);
    acc.usage.output_tokens = acc
        .usage
        .output_tokens
        .saturating_add(next.usage.output_tokens);
    acc.usage.reasoning_tokens = acc
        .usage
        .reasoning_tokens
        .saturating_add(next.usage.reasoning_tokens);
    acc.usage.cached_input_tokens = acc
        .usage
        .cached_input_tokens
        .saturating_add(next.usage.cached_input_tokens);
    acc.usage.cache_creation_input_tokens = acc
        .usage
        .cache_creation_input_tokens
        .saturating_add(next.usage.cache_creation_input_tokens);
    acc.usage.estimated_cost_micros = acc
        .usage
        .estimated_cost_micros
        .saturating_add(next.usage.estimated_cost_micros);
    acc.usage.usage_estimated &= next.usage.usage_estimated;
    if next.provider_response_id.is_some() {
        acc.provider_response_id = next.provider_response_id;
    }
    acc.cancelled = next.cancelled;
    acc.interrupted = next.interrupted;
    acc.finish = next.finish;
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
    fn classifies_partial_text_eof_and_length_as_incomplete() {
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
    }

    #[test]
    fn steps_down_reasoning_effort_one_notch() {
        assert_eq!(step_down_reasoning_effort("max"), Some("high"));
        assert_eq!(step_down_reasoning_effort("high"), Some("medium"));
        assert_eq!(step_down_reasoning_effort("medium"), Some("low"));
        assert_eq!(step_down_reasoning_effort("adaptive"), Some("low"));
        assert_eq!(step_down_reasoning_effort("low"), None);
    }

    #[test]
    fn extract_thought_tail_bounds_and_preserves_utf8() {
        let text = "First paragraph.\n\nSecond paragraph with café.\n\nFinal conclusion.";
        let tail = extract_thought_tail(text, 35);
        assert!(tail.chars().count() <= 35);
        assert!(tail.contains("Final conclusion."));
    }
}
