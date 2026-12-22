//! Unified single-pass continuation planning and first-class transport/token execution
//! for [`super::AgentRunMachine`].

use bistre_protocol::NodeRecord;

use crate::engine::continuation_plan::{
    ContinuationInputs, ContinuationPlan, ContinuationTier, plan_continuation,
};
use crate::providers::StreamOutcome;
use crate::replay_policy::{ChainPlan, TurnOriginMeta};

/// First-class execution action produced by materializing a [`ContinuationPlan`].
///
/// Unlike legacy `Option<ChainPlan>` mapping, `Tier0TransportResume` and
/// `GeminiContinuationToken` are preserved as typed kernel actions instead of returning `None`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ContinuationDispatch {
    /// No continuation active or planner returned `Stop`.
    None,
    /// Native transport SSE resumption (`GET /responses/{id}` or `GET /interactions/{id}`).
    Tier0TransportResume {
        server_id: String,
        last_sequence_number: Option<u64>,
        last_event_id: Option<String>,
    },
    /// Explicit Gemini `REQUIRES_CONTINUATION` / `continuation_token` hop on frozen baseline.
    GeminiContinuationToken {
        token: String,
        previous_interaction_id: Option<String>,
    },
    /// Server-side chaining (`previous_response_id` / `previous_interaction_id`).
    Tier1AServerChain { chain: ChainPlan },
    /// Stateless lossless replay with synthetic recovery turns appended to `history`.
    Tier1BCStatelessReplay,
    /// Clean full-effort retry on untouched history after short unsigned thinking EOF.
    Tier1DCleanRetry,
    /// Bounded unsigned thinking carryover turns appended to `history`.
    Tier1DUnsignedCarryover,
}

impl ContinuationDispatch {
    /// Extracts the `ChainPlan` if this dispatch uses server-side chaining.
    #[must_use]
    pub(crate) fn into_chain_plan(self) -> Option<ChainPlan> {
        match self {
            Self::Tier1AServerChain { chain } => Some(chain),
            _ => None,
        }
    }

    /// Returns `true` when this dispatch continues an existing response stream or turn.
    #[must_use]
    pub(crate) const fn is_continuation_hop(&self) -> bool {
        !matches!(self, Self::None | Self::Tier1DCleanRetry)
    }

    /// Extracts Gemini continuation token parameters when this dispatch is
    /// [`ContinuationDispatch::GeminiContinuationToken`].
    #[must_use]
    pub(crate) fn gemini_token(&self) -> Option<(&str, Option<&str>)> {
        match self {
            Self::GeminiContinuationToken {
                token,
                previous_interaction_id,
            } => Some((token.as_str(), previous_interaction_id.as_deref())),
            _ => None,
        }
    }
}

/// Single-pass continuation planner entrypoint for the kernel.
///
/// Evaluates [`plan_continuation`] exactly once per hop and returns the resulting plan.
#[must_use]
pub(crate) fn plan_hop_continuation(inputs: &ContinuationInputs<'_>) -> ContinuationPlan {
    plan_continuation(inputs)
}

/// Materializes `plan` onto `history` (when applicable) and returns the first-class
/// [`ContinuationDispatch`] action for the kernel runtime.
pub fn materialize_continuation_dispatch(
    history: &mut Vec<NodeRecord>,
    thread_id: &str,
    acc: &StreamOutcome,
    plan: &ContinuationPlan,
    fallback_origin: &TurnOriginMeta,
    now_ms: i64,
) -> ContinuationDispatch {
    match &plan.tier {
        ContinuationTier::Stop => ContinuationDispatch::None,
        ContinuationTier::Tier1DCleanRetry => ContinuationDispatch::Tier1DCleanRetry,
        ContinuationTier::Tier0TransportResume {
            server_id,
            last_sequence_number,
            last_event_id,
        } => ContinuationDispatch::Tier0TransportResume {
            server_id: server_id.clone(),
            last_sequence_number: *last_sequence_number,
            last_event_id: last_event_id.clone(),
        },
        ContinuationTier::GeminiContinuationToken {
            token,
            previous_interaction_id,
        } => ContinuationDispatch::GeminiContinuationToken {
            token: token.clone(),
            previous_interaction_id: previous_interaction_id.clone(),
        },
        ContinuationTier::Tier1AServerChain { .. } => {
            let chain = crate::engine::continuation_segments::materialize_continuation_turns(
                history,
                thread_id,
                acc,
                plan,
                fallback_origin,
                now_ms,
            );
            match chain {
                Some(chain) => ContinuationDispatch::Tier1AServerChain { chain },
                None => ContinuationDispatch::None,
            }
        }
        ContinuationTier::Tier1BCStatelessReplay { .. } => {
            let _chain = crate::engine::continuation_segments::materialize_continuation_turns(
                history,
                thread_id,
                acc,
                plan,
                fallback_origin,
                now_ms,
            );
            ContinuationDispatch::Tier1BCStatelessReplay
        }
        ContinuationTier::Tier1DUnsignedCarryover { .. } => {
            let _chain = crate::engine::continuation_segments::materialize_continuation_turns(
                history,
                thread_id,
                acc,
                plan,
                fallback_origin,
                now_ms,
            );
            ContinuationDispatch::Tier1DUnsignedCarryover
        }
    }
}
