//! Pure continuation plan, disposition, and incomplete-reason types shared across
//! `bistre-protocol` and `bistre-core`.

use crate::replay_types::ReasoningBlock;
use crate::{DiagnosticKey, RunStatus};

/// Maximum automatic continuation attempts per turn in Persistent Mode.
pub const MAX_AUTO_CONTINUATIONS: u32 = 3;
/// Minimum unsigned thinking characters before carrying notes forward instead of a clean retry.
pub const MIN_UNSIGNED_CARRYOVER_CHARS: usize = 1_500;
/// Hard ceiling on unsigned thinking carryover characters (Tier 1D).
pub const MAX_UNSIGNED_CARRYOVER_CHARS: usize = 32_000;
/// Maximum clean full-effort retries for transient short (`< 1_500` chars) thinking-only EOFs.
pub const MAX_TIER1D_CLEAN_RETRIES: u32 = 2;

pub const PLACEHOLDER_ASSISTANT_TEXT: &str = "[Thinking interrupted before visible answer.]";
pub const RESUME_PROMPT_LENGTH: &str = "Your previous response hit the output length limit. Continue directly from where you stopped without repeating any text already written.";
pub const RESUME_PROMPT_INTERRUPTED: &str = "Your previous response stream was interrupted before finishing. Continue directly from the exact cutoff without repeating any text already written.";
pub const RESUME_PROMPT_THINKING_SIGNED: &str = "Your previous response stopped after reasoning and before emitting the visible answer. Continue directly and write the complete final response now.";

/// Returns `true` when `blocks` contains at least one valid cryptographic/signed reasoning block
/// (including Anthropic empty-thinking-string blocks carrying a non-empty signature).
#[must_use]
pub fn has_signed_reasoning(blocks: &[ReasoningBlock]) -> bool {
    blocks.iter().any(|b| match b {
        ReasoningBlock::AnthropicThinking { signature, .. } => !signature.is_empty(),
        ReasoningBlock::AnthropicRedactedThinking { data } => !data.is_empty(),
        ReasoningBlock::AnthropicCompaction { content } => !content.is_empty(),
        ReasoningBlock::OpenAiReasoning {
            encrypted_content, ..
        } => !encrypted_content.is_empty(),
        ReasoningBlock::GeminiThought {
            signature: Some(sig),
            ..
        } => !sig.is_empty(),
        ReasoningBlock::OpenRouterDetails { details } => !details.is_empty(),
        _ => false,
    })
}

/// Computes the exact synthetic user resume prompt for `reason` and whether visible text arrived.
#[must_use]
pub fn resume_prompt_for(reason: IncompleteReason, has_visible_text: bool) -> String {
    if !has_visible_text {
        return RESUME_PROMPT_THINKING_SIGNED.to_owned();
    }
    match reason {
        IncompleteReason::LengthTruncated => RESUME_PROMPT_LENGTH.to_owned(),
        _ => RESUME_PROMPT_INTERRUPTED.to_owned(),
    }
}

/// Computes the dynamic Tier-1D unsigned carryover budget:
/// `min(32_000 chars, 25% of remaining headroom tokens * 4 chars/token)`.
#[must_use]
pub fn tier1d_carryover_budget_chars(remaining_context_tokens: Option<u64>) -> usize {
    remaining_context_tokens.map_or(MAX_UNSIGNED_CARRYOVER_CHARS, |rem| {
        let quarter_tokens = rem / 4;
        let chars = usize::try_from(quarter_tokens.saturating_mul(4)).unwrap_or(usize::MAX);
        chars.min(MAX_UNSIGNED_CARRYOVER_CHARS)
    })
}

/// Extracts the trailing bounded thought tail on a paragraph/line boundary, preserving UTF-8.
#[must_use]
pub fn extract_thought_tail(thinking: &str, max_chars: usize) -> String {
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

/// Why a streamed reply did not finish cleanly.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IncompleteReason {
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
    #[must_use]
    pub const fn diagnostic_key(self) -> DiagnosticKey {
        match self {
            Self::LengthTruncated => DiagnosticKey::ProviderReplyTruncated,
            Self::ContextWindowExceeded => DiagnosticKey::ProviderContextOverflow,
            Self::StreamInterrupted | Self::ThinkingOnlyStop => {
                DiagnosticKey::ProviderStreamInterrupted
            }
        }
    }

    #[must_use]
    pub const fn detail_code(self) -> Option<&'static str> {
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
pub enum RunDisposition {
    Completed,
    Incomplete(IncompleteReason),
    Cancelled,
    Failed(String),
}

impl RunDisposition {
    #[must_use]
    pub fn classify(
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

    #[must_use]
    pub const fn is_failed(&self) -> bool {
        matches!(self, Self::Failed(_))
    }

    #[must_use]
    pub const fn run_status(&self) -> RunStatus {
        match self {
            Self::Completed => RunStatus::Completed,
            Self::Incomplete(_) => RunStatus::Interrupted,
            Self::Cancelled => RunStatus::Cancelled,
            Self::Failed(_) => RunStatus::Failed,
        }
    }

    #[must_use]
    pub fn error_key(&self) -> Option<String> {
        match self {
            Self::Failed(key) => Some(key.clone()),
            Self::Incomplete(reason) => Some(reason.diagnostic_key().as_key().to_owned()),
            Self::Completed | Self::Cancelled => None,
        }
    }

    #[must_use]
    pub const fn is_stopped_or_failed(&self) -> bool {
        !matches!(self, Self::Completed)
    }
}

/// Selected continuation strategy for an incomplete turn.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ContinuationTier {
    /// Tier 0: Native transport stream resumption (`GET /responses/{id}` / `GET /interactions/{id}`),
    /// gated strictly on `store_enabled == true` and evaluated BEFORE `acc.tool_calls.is_empty()`.
    Tier0TransportResume {
        server_id: String,
        last_sequence_number: Option<u64>,
        last_event_id: Option<String>,
    },
    /// Explicit Gemini `REQUIRES_CONTINUATION` / `continuationToken` hop.
    GeminiContinuationToken {
        token: String,
        previous_interaction_id: Option<String>,
    },
    /// Tier 1A: Server-side chaining (`previous_response_id` / `previous_interaction_id`),
    /// gated on `store_enabled == true && acc.tool_calls.is_empty()`. Takes precedence over Tier 1C.
    Tier1AServerChain {
        previous_id: String,
        resume_prompt: String,
    },
    /// Tier 1B / 1C: Stateless lossless replay using per-hop `continuation_segments`.
    Tier1BCStatelessReplay { resume_prompt: String },
    /// Tier 1D (`< 1_500` chars unsigned thinking): clean full-effort retry on untouched history.
    Tier1DCleanRetry,
    /// Tier 1D (`>= 1_500` chars unsigned thinking): bounded carryover preserving byte-identical user prefix.
    Tier1DUnsignedCarryover {
        thought_notes: String,
        attach_to_assistant_reasoning: bool,
    },
    /// Do not continue (completed, cancelled, cap reached, context overflow, or completed tool calls).
    Stop,
}

/// Complete continuation decision computed BEFORE `chain_plan_guarded`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ContinuationPlan {
    pub tier: ContinuationTier,
    pub reason: IncompleteReason,
    pub hop_index: u32,
}
