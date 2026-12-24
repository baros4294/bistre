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
pub fn plan_hop_continuation(inputs: &ContinuationInputs<'_>) -> ContinuationPlan {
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
        ContinuationTier::Tier1AServerChain { .. }
        | ContinuationTier::Tier1BCStatelessReplay { .. }
        | ContinuationTier::Tier1DUnsignedCarryover { .. } => {
            let chain = crate::engine::continuation_segments::materialize_continuation_turns(
                history,
                thread_id,
                acc,
                plan,
                fallback_origin,
                now_ms,
            );
            match &plan.tier {
                ContinuationTier::Tier1AServerChain { .. } => chain
                    .map_or(ContinuationDispatch::None, |chain| {
                        ContinuationDispatch::Tier1AServerChain { chain }
                    }),
                ContinuationTier::Tier1BCStatelessReplay { .. } => {
                    ContinuationDispatch::Tier1BCStatelessReplay
                }
                _ => ContinuationDispatch::Tier1DUnsignedCarryover,
            }
        }
    }
}

impl crate::providers::WireRequest {
    /// Applies a Gemini continuation token hop transform to an already-built `WireRequest`.
    pub(crate) fn with_continuation_token(
        self,
        opts: &crate::providers::StreamRequestOptions<'_>,
        store_server_state: bool,
    ) -> Self {
        match opts.continuation_token {
            Some(tok) => crate::long_decode::build_continuation_hop_request(
                &self,
                tok,
                opts.previous_server_id,
                store_server_state,
            ),
            None => self,
        }
    }
}

/// Resumes a [`ContinuationDispatch::Tier0TransportResume`] stream using provider and
/// step configuration, returning `None` for any other dispatch variant.
#[expect(
    clippy::too_many_arguments,
    reason = "forwards borrowed runtime handles into BackgroundResumeCtx without extra wrapper structs"
)]
pub(crate) async fn try_resume_tier0_dispatch<F, G>(
    dispatch: &ContinuationDispatch,
    client: &reqwest::Client,
    provider: &bistre_protocol::ProviderProfile,
    keys: &crate::credentials::KeyRing,
    prov_adv: &crate::provider_prefs::ProviderAdvancedPrefs,
    effort: &bistre_protocol::ReasoningEffort,
    cancel_flag: &std::sync::atomic::AtomicBool,
    mut on_delta: F,
    mut on_thinking: G,
) -> Option<bistre_protocol::BistreResult<StreamOutcome>>
where
    F: FnMut(&str) + Send,
    G: FnMut(&str) + Send,
{
    let ContinuationDispatch::Tier0TransportResume {
        server_id,
        last_sequence_number,
        last_event_id,
    } = dispatch
    else {
        return None;
    };
    let bg_ctx = crate::engine::background_resume::BackgroundResumeCtx {
        client,
        dialect: provider.dialect,
        base: provider.base_url.trim_end_matches('/'),
        auth: prov_adv.auth_mode,
        keys,
        effort,
        allow_insecure_http: prov_adv.allow_insecure_http,
        include_gemini_api_revision: true,
        cancel_flag,
    };
    let mut state = crate::wire_stream::StreamState::default();
    state.out.provider_response_id = Some(server_id.clone());
    state.out.last_sequence_number = *last_sequence_number;
    state.out.last_event_id.clone_from(last_event_id);
    state.out.interrupted = true;
    crate::engine::background_resume::try_resume_background_stream(
        &bg_ctx,
        &mut state,
        &mut on_delta,
        &mut on_thinking,
    )
    .await;
    Some(Ok(state.out))
}

/// Resolves the continuation plan and materialized dispatch for an accumulated partial stream.
pub(crate) fn resolve_accumulated_continuation(
    inputs: &ContinuationInputs<'_>,
    pending_plan: Option<ContinuationPlan>,
    fallback_origin: &TurnOriginMeta,
    thread_id: &str,
    now_ms: i64,
    history: &mut Vec<NodeRecord>,
) -> (
    ContinuationPlan,
    ContinuationDispatch,
    bool,
    Option<ChainPlan>,
    u64,
) {
    let plan = pending_plan.unwrap_or_else(|| plan_hop_continuation(inputs));
    if plan.tier == ContinuationTier::Tier1DCleanRetry {
        return (plan, ContinuationDispatch::Tier1DCleanRetry, false, None, 0);
    }
    let len_before = history.len();
    let dispatch = materialize_continuation_dispatch(
        history,
        thread_id,
        inputs.acc,
        &plan,
        fallback_origin,
        now_ms,
    );
    let delta_tokens = history.get(len_before..).map_or(0, |added| {
        crate::compaction::estimate_history_tokens_for_model(added, Some(&fallback_origin.model_id))
    });
    let hop = !matches!(
        dispatch,
        ContinuationDispatch::None | ContinuationDispatch::Tier1DCleanRetry
    );
    let chain = match &dispatch {
        ContinuationDispatch::Tier1AServerChain { chain } => Some(chain.clone()),
        _ => None,
    };
    (plan, dispatch, hop, chain, delta_tokens)
}
