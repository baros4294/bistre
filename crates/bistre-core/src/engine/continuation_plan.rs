//! Formalized multi-tier continuation planner computed BEFORE `chain_plan_guarded`.
//!
//! Gating order:
//! 1. Gemini `REQUIRES_CONTINUATION` token and Tier 0 transport resumption BEFORE `tool_calls.is_empty()`
//! 2. Strict `acc.tool_calls.is_empty()` gate before Tiers 1A..1D
//! 3. Tier 1A (server chaining) before Tier 1B/1C (stateless lossless replay) before Tier 1D (unsigned).

use bistre_protocol::ProviderDialect;
#[cfg(test)]
pub(crate) use bistre_protocol::run_machine::continuation_types::MAX_UNSIGNED_CARRYOVER_CHARS;
pub(crate) use bistre_protocol::run_machine::continuation_types::{
    MAX_TIER1D_CLEAN_RETRIES, MIN_UNSIGNED_CARRYOVER_CHARS, PLACEHOLDER_ASSISTANT_TEXT,
    RESUME_PROMPT_INTERRUPTED, RESUME_PROMPT_THINKING_SIGNED, has_signed_reasoning,
    resume_prompt_for, tier1d_carryover_budget_chars,
};
pub(crate) use bistre_protocol::run_machine::{ContinuationPlan, ContinuationTier};

use crate::continuation::{ContinuationSeed, IncompleteReason, extract_thought_tail};
use crate::finish::FinishKind;
use crate::providers::StreamOutcome;

/// Immutable inputs for [`plan_continuation`].
#[expect(
    clippy::struct_excessive_bools,
    reason = "Explicit protocol gating flags keep tier selection auditably stateless."
)]
#[derive(Debug)]
pub struct ContinuationInputs<'a> {
    pub dialect: ProviderDialect,
    pub is_openrouter: bool,
    pub store_enabled: bool,
    pub background_long_decode: bool,
    pub acc: &'a StreamOutcome,
    pub reason: IncompleteReason,
    pub auto_continue_count: u32,
    pub max_auto_continuations: u32,
    pub short_retry_count: u32,
    pub remaining_context_tokens: Option<u64>,
    pub can_use_server_chain: bool,
    pub server_id: Option<&'a str>,
}

/// Evaluates the continuation tier hierarchy with strict gating.
#[must_use]
pub(crate) fn plan_continuation(inputs: &ContinuationInputs<'_>) -> ContinuationPlan {
    let stop = ContinuationPlan {
        tier: ContinuationTier::Stop,
        reason: inputs.reason,
        hop_index: inputs.auto_continue_count,
    };
    if inputs.acc.cancelled
        || inputs.auto_continue_count >= inputs.max_auto_continuations
        || inputs.reason == IncompleteReason::ContextWindowExceeded
    {
        return stop;
    }
    let clean_sid = inputs.server_id.filter(|s| !s.is_empty());
    if let Some(plan) = plan_transport_or_token_tier(inputs, clean_sid) {
        return plan;
    }
    if inputs.acc.background_in_progress {
        return stop;
    }
    // CRITICAL GATE: Completed tool calls never enter plain-user Tiers 1A..1D.
    if !inputs.acc.tool_calls.is_empty() {
        return stop;
    }
    let has_text = !inputs.acc.full_text.is_empty();
    let has_signed = has_signed_reasoning(&inputs.acc.reasoning_blocks)
        || inputs
            .acc
            .continuation_segments
            .iter()
            .any(|s| has_signed_reasoning(&s.reasoning_blocks));
    if inputs.store_enabled
        && inputs.can_use_server_chain
        && !inputs.acc.background_in_progress
        && matches!(
            inputs.dialect,
            ProviderDialect::OpenAi | ProviderDialect::GoogleGemini
        )
        && let Some(sid) = clean_sid
        && (has_text || has_signed)
    {
        return ContinuationPlan {
            tier: ContinuationTier::Tier1AServerChain {
                previous_id: sid.to_owned(),
                resume_prompt: resume_prompt_for(inputs.reason, has_text),
            },
            reason: inputs.reason,
            hop_index: inputs.auto_continue_count,
        };
    }
    if has_text || has_signed {
        return ContinuationPlan {
            tier: ContinuationTier::Tier1BCStatelessReplay {
                resume_prompt: resume_prompt_for(inputs.reason, has_text),
            },
            reason: inputs.reason,
            hop_index: inputs.auto_continue_count,
        };
    }
    plan_tier1d(inputs, stop)
}

fn plan_transport_or_token_tier(
    inputs: &ContinuationInputs<'_>,
    clean_sid: Option<&str>,
) -> Option<ContinuationPlan> {
    if inputs.dialect == ProviderDialect::GoogleGemini
        && inputs.acc.finish == Some(FinishKind::Continuation)
        && let Some(token) = inputs
            .acc
            .continuation_token
            .as_deref()
            .filter(|t| !t.is_empty())
    {
        return Some(ContinuationPlan {
            tier: ContinuationTier::GeminiContinuationToken {
                token: token.to_owned(),
                previous_interaction_id: inputs
                    .store_enabled
                    .then(|| clean_sid.map(ToOwned::to_owned))
                    .flatten(),
            },
            reason: inputs.reason,
            hop_index: inputs.auto_continue_count,
        });
    }
    // Tier 0: Evaluated BEFORE `acc.tool_calls.is_empty()`, gated strictly on `store_enabled`.
    if inputs.store_enabled
        && inputs.background_long_decode
        && inputs.reason == IncompleteReason::StreamInterrupted
        && matches!(
            inputs.dialect,
            ProviderDialect::OpenAi | ProviderDialect::GoogleGemini
        )
        && let Some(sid) = clean_sid
    {
        return Some(ContinuationPlan {
            tier: ContinuationTier::Tier0TransportResume {
                server_id: sid.to_owned(),
                last_sequence_number: inputs.acc.last_sequence_number,
                last_event_id: inputs.acc.last_event_id.clone(),
            },
            reason: inputs.reason,
            hop_index: inputs.auto_continue_count,
        });
    }
    None
}

fn plan_tier1d(inputs: &ContinuationInputs<'_>, stop: ContinuationPlan) -> ContinuationPlan {
    let thought_chars = inputs.acc.thinking_text.trim().chars().count();
    if thought_chars < MIN_UNSIGNED_CARRYOVER_CHARS {
        let deterministic_length = inputs.reason == IncompleteReason::LengthTruncated
            || matches!(inputs.acc.finish, Some(FinishKind::Length));
        if deterministic_length || inputs.short_retry_count >= MAX_TIER1D_CLEAN_RETRIES {
            return stop;
        }
        return ContinuationPlan {
            tier: ContinuationTier::Tier1DCleanRetry,
            reason: inputs.reason,
            hop_index: inputs.auto_continue_count,
        };
    }
    let budget = tier1d_carryover_budget_chars(inputs.remaining_context_tokens);
    let thought_notes = extract_thought_tail(&inputs.acc.thinking_text, budget);
    if thought_notes.is_empty() {
        return stop;
    }
    let attach_to_assistant_reasoning =
        inputs.dialect == ProviderDialect::CustomOpenAi && !inputs.is_openrouter;
    ContinuationPlan {
        tier: ContinuationTier::Tier1DUnsignedCarryover {
            thought_notes,
            attach_to_assistant_reasoning,
        },
        reason: inputs.reason,
        hop_index: inputs.auto_continue_count,
    }
}

/// Converts a manual `continue_turn` [`ContinuationSeed`] into an initial in-flight
/// [`StreamOutcome`], preserving provenance, server state, segments, reasoning blocks, and usage.
#[must_use]
pub(crate) fn stream_outcome_from_seed(
    seed: ContinuationSeed,
) -> (StreamOutcome, String, IncompleteReason) {
    let source_node_id = seed.source_node_id;
    let reason = seed.reason;
    let provider_response_id = seed
        .server_state
        .as_ref()
        .and_then(|ss| ss.response_id.clone().or_else(|| ss.interaction_id.clone()));
    let finish = match reason {
        IncompleteReason::LengthTruncated => Some(FinishKind::Length),
        IncompleteReason::ContextWindowExceeded => Some(FinishKind::ContextWindowExceeded),
        IncompleteReason::StreamInterrupted | IncompleteReason::ThinkingOnlyStop => None,
    };
    let interrupted = matches!(
        reason,
        IncompleteReason::StreamInterrupted | IncompleteReason::ThinkingOnlyStop
    );
    let outcome = StreamOutcome {
        full_text: seed.partial_text,
        thinking_text: seed.thinking_text,
        reasoning_blocks: seed.reasoning_blocks,
        tool_calls: seed.tool_calls,
        provider_response_id,
        interrupted,
        finish,
        usage: seed.usage,
        continuation_segments: seed.continuation_segments,
        origin: seed.origin,
        store_enabled: seed.store_enabled,
        ..StreamOutcome::default()
    };
    (outcome, source_node_id, reason)
}
