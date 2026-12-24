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
    ContinuationPlan {
        tier: plan_continuation_tier(inputs),
        reason: inputs.reason,
        hop_index: inputs.auto_continue_count,
    }
}

fn plan_continuation_tier(inputs: &ContinuationInputs<'_>) -> ContinuationTier {
    if inputs.acc.cancelled
        || inputs.auto_continue_count >= inputs.max_auto_continuations
        || inputs.reason == IncompleteReason::ContextWindowExceeded
    {
        return ContinuationTier::Stop;
    }
    let clean_sid = inputs.server_id.filter(|s| !s.is_empty());
    if let Some(tier) = plan_transport_or_token_tier(inputs, clean_sid) {
        return tier;
    }
    if inputs.acc.background_in_progress || !inputs.acc.tool_calls.is_empty() {
        return ContinuationTier::Stop;
    }
    let has_text = !inputs.acc.full_text.is_empty();
    let has_signed = has_signed_reasoning(&inputs.acc.reasoning_blocks)
        || inputs
            .acc
            .continuation_segments
            .iter()
            .any(|s| has_signed_reasoning(&s.reasoning_blocks));
    let chain_dialect = matches!(
        inputs.dialect,
        ProviderDialect::OpenAi | ProviderDialect::GoogleGemini
    );
    if inputs.store_enabled
        && inputs.can_use_server_chain
        && chain_dialect
        && let Some(sid) = clean_sid
        && (has_text || has_signed)
    {
        return ContinuationTier::Tier1AServerChain {
            previous_id: sid.to_owned(),
            resume_prompt: resume_prompt_for(inputs.reason, has_text),
        };
    }
    if has_text || has_signed {
        return ContinuationTier::Tier1BCStatelessReplay {
            resume_prompt: resume_prompt_for(inputs.reason, has_text),
        };
    }
    plan_tier1d(inputs)
}

fn plan_transport_or_token_tier(
    inputs: &ContinuationInputs<'_>,
    clean_sid: Option<&str>,
) -> Option<ContinuationTier> {
    if inputs.dialect == ProviderDialect::GoogleGemini
        && inputs.acc.finish == Some(FinishKind::Continuation)
        && let Some(token) = inputs
            .acc
            .continuation_token
            .as_deref()
            .filter(|t| !t.is_empty())
    {
        return Some(ContinuationTier::GeminiContinuationToken {
            token: token.to_owned(),
            previous_interaction_id: inputs
                .store_enabled
                .then_some(clean_sid)
                .flatten()
                .map(ToOwned::to_owned),
        });
    }
    let chain_dialect = matches!(
        inputs.dialect,
        ProviderDialect::OpenAi | ProviderDialect::GoogleGemini
    );
    if inputs.store_enabled
        && inputs.background_long_decode
        && inputs.reason == IncompleteReason::StreamInterrupted
        && chain_dialect
        && let Some(sid) = clean_sid
    {
        return Some(ContinuationTier::Tier0TransportResume {
            server_id: sid.to_owned(),
            last_sequence_number: inputs.acc.last_sequence_number,
            last_event_id: inputs.acc.last_event_id.clone(),
        });
    }
    None
}

fn plan_tier1d(inputs: &ContinuationInputs<'_>) -> ContinuationTier {
    let thought_chars = inputs.acc.thinking_text.trim().chars().count();
    if thought_chars < MIN_UNSIGNED_CARRYOVER_CHARS {
        let deterministic_length = inputs.reason == IncompleteReason::LengthTruncated
            || matches!(inputs.acc.finish, Some(FinishKind::Length));
        if deterministic_length || inputs.short_retry_count >= MAX_TIER1D_CLEAN_RETRIES {
            return ContinuationTier::Stop;
        }
        return ContinuationTier::Tier1DCleanRetry;
    }
    let budget = tier1d_carryover_budget_chars(inputs.remaining_context_tokens);
    let thought_notes = extract_thought_tail(&inputs.acc.thinking_text, budget);
    if thought_notes.is_empty() {
        return ContinuationTier::Stop;
    }
    ContinuationTier::Tier1DUnsignedCarryover {
        thought_notes,
        attach_to_assistant_reasoning: inputs.dialect == ProviderDialect::CustomOpenAi
            && !inputs.is_openrouter,
    }
}

/// Converts a manual `continue_turn` [`ContinuationSeed`] into an initial in-flight
/// [`StreamOutcome`], preserving provenance, server state, segments, reasoning blocks, and usage.
#[must_use]
pub(crate) fn stream_outcome_from_seed(
    seed: ContinuationSeed,
) -> (StreamOutcome, String, IncompleteReason) {
    let provider_response_id = seed
        .server_state
        .as_ref()
        .and_then(|ss| ss.response_id.clone().or_else(|| ss.interaction_id.clone()));
    let finish = match seed.reason {
        IncompleteReason::LengthTruncated => Some(FinishKind::Length),
        IncompleteReason::ContextWindowExceeded => Some(FinishKind::ContextWindowExceeded),
        IncompleteReason::StreamInterrupted | IncompleteReason::ThinkingOnlyStop => None,
    };
    let outcome = StreamOutcome {
        full_text: seed.partial_text,
        thinking_text: seed.thinking_text,
        reasoning_blocks: seed.reasoning_blocks,
        tool_calls: seed.tool_calls,
        provider_response_id,
        interrupted: finish.is_none(),
        finish,
        usage: seed.usage,
        continuation_segments: seed.continuation_segments,
        origin: seed.origin,
        store_enabled: seed.store_enabled,
        ..StreamOutcome::default()
    };
    (outcome, seed.source_node_id, seed.reason)
}

impl super::engine_runs::DurableRun<'_> {
    pub(super) fn continuation_inputs<'a>(
        &'a self,
        state: &crate::engine::run_machine::RunMachineState,
        acc: &'a StreamOutcome,
        reason: IncompleteReason,
        prov_adv: &crate::provider_prefs::ProviderAdvancedPrefs,
        (auto_continue_count, store_enabled, remaining_context_tokens, can_use_server_chain): (
            u32,
            bool,
            Option<u64>,
            bool,
        ),
    ) -> ContinuationInputs<'a> {
        ContinuationInputs {
            dialect: self.provider.dialect,
            is_openrouter: bistre_protocol::dialect::is_openrouter_base(&self.provider.base_url),
            store_enabled,
            background_long_decode: prov_adv.background_long_decode,
            acc,
            reason,
            auto_continue_count,
            max_auto_continuations: crate::continuation::MAX_AUTO_CONTINUATIONS,
            short_retry_count: state.short_retry_count,
            remaining_context_tokens,
            can_use_server_chain,
            server_id: acc.provider_response_id.as_deref(),
        }
    }

    pub(super) fn current_atomic_completion(
        state: &crate::engine::run_machine::RunMachineState,
        cancelled_override: bool,
        incomplete_override: Option<IncompleteReason>,
        cost_delta: crate::MoneyMicros,
    ) -> bistre_storage::AtomicRunCompletion {
        let disp = crate::continuation::RunDisposition::classify(
            state.cancelled || cancelled_override,
            state.failed_key.clone(),
            incomplete_override.or(state.incomplete_reason),
        );
        bistre_storage::AtomicRunCompletion {
            status: disp.run_status(),
            step_index: state.step_index,
            cost_micros: state.total_cost.saturating_add(cost_delta),
            error_key: disp.error_key(),
        }
    }

    #[expect(
        clippy::too_many_arguments,
        reason = "Evaluates atomic commit eligibility from step and machine state."
    )]
    pub(super) fn terminal_completion_for_step(
        &self,
        state: &crate::engine::run_machine::RunMachineState,
        step: &super::engine_runs::PreparedStep,
        pending_tools: &[crate::replay_policy::StoredToolCall],
        paused_turn: bool,
        abnormal_stop: bool,
        hop_cancelled: bool,
        step_incomplete: Option<IncompleteReason>,
        cost_delta: crate::MoneyMicros,
    ) -> Option<bistre_storage::AtomicRunCompletion> {
        if !pending_tools.is_empty() || paused_turn {
            return None;
        }
        let bg = &self.services.bg_tasks;
        let tid = self.thread_id;
        let will_stop = state.cancelled
            || hop_cancelled
            || state.failed_key.is_some()
            || (!self
                .storage
                .list_pending_steering(tid)
                .is_ok_and(|p| !p.is_empty())
                && !bg.has_pending_wakeups(tid)
                && !bg.has_active_non_daemon_tasks(tid)
                && (!self.persistent_mode
                    || abnormal_stop
                    || crate::goal::tools_wire_has_goal_complete(&step.tools_wire)));
        will_stop.then(|| {
            Self::current_atomic_completion(state, hop_cancelled, step_incomplete, cost_delta)
        })
    }

    pub(super) async fn finalize_from_machine(
        &mut self,
        state: &crate::engine::run_machine::RunMachineState,
        step_index: u32,
        total_cost: crate::MoneyMicros,
    ) {
        if let Some(mut partial) = self.accumulated_res.take()
            && (!partial.full_text.trim().is_empty() || !partial.thinking_text.trim().is_empty())
        {
            partial.interrupted = true;
            let req = format!("{}:llm:{step_index}:partial", self.run_id);
            let ms = i64::try_from(self.run_started.elapsed().as_millis()).unwrap_or(i64::MAX);
            let comp =
                Self::current_atomic_completion(state, false, None, crate::MoneyMicros::ZERO);
            drop(self.commit_reply_if_nonempty(
                None,
                &req,
                ms,
                self.any_cost_known,
                &mut partial,
                true,
                Some(comp),
                None,
            ));
        }
        self.services.host_actions.clear_run(self.run_id);
        if !state.cancelled {
            crate::agent_approvals::run_end_hooks_for_thread(
                self.storage,
                self.events_tx,
                self.thread_id,
                self.last_workspace_root.take(),
                state.failed_key.is_some(),
            )
            .await;
        }
        let disp = crate::continuation::RunDisposition::classify(
            state.cancelled,
            state.failed_key.clone(),
            state.incomplete_reason,
        );
        if self.run_finalized_in_commit {
            if disp.is_stopped_or_failed() {
                crate::goal::mark_stopped_if_open(self.storage, self.events_tx, self.thread_id);
            }
        } else {
            crate::turn_context::finish_run(
                self.storage,
                self.events_tx,
                self.thread_id,
                self.run_id,
                &disp,
                step_index,
                total_cost,
            );
            self.run_finalized_in_commit = true;
        }
    }
}
