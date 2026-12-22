//! Formalized multi-tier continuation planner computed BEFORE `chain_plan_guarded`.
//!
//! Gating order:
//! 1. Gemini `REQUIRES_CONTINUATION` token and Tier 0 transport resumption BEFORE `tool_calls.is_empty()`
//! 2. Strict `acc.tool_calls.is_empty()` gate before Tiers 1A..1D
//! 3. Tier 1A (server chaining) before Tier 1B/1C (stateless lossless replay) before Tier 1D (unsigned).

use bistre_protocol::ProviderDialect;

use crate::continuation::{ContinuationSeed, IncompleteReason, extract_thought_tail};
use crate::finish::FinishKind;
use crate::providers::StreamOutcome;
use crate::replay_policy::ReasoningBlock;

/// Minimum unsigned thinking characters before carrying notes forward instead of a clean retry.
pub(crate) const MIN_UNSIGNED_CARRYOVER_CHARS: usize = 1_500;
/// Hard ceiling on unsigned thinking carryover characters (Tier 1D).
pub(crate) const MAX_UNSIGNED_CARRYOVER_CHARS: usize = 32_000;
/// Maximum clean full-effort retries for transient short (`< 1_500` chars) thinking-only EOFs.
pub(crate) const MAX_TIER1D_CLEAN_RETRIES: u32 = 2;

pub(crate) const PLACEHOLDER_ASSISTANT_TEXT: &str = "[Thinking interrupted before visible answer.]";
pub(crate) const RESUME_PROMPT_LENGTH: &str = "Your previous response hit the output length limit. Continue directly from where you stopped without repeating any text already written.";
pub(crate) const RESUME_PROMPT_INTERRUPTED: &str = "Your previous response stream was interrupted before finishing. Continue directly from the exact cutoff without repeating any text already written.";
pub(crate) const RESUME_PROMPT_THINKING_SIGNED: &str = "Your previous response stopped after reasoning and before emitting the visible answer. Continue directly and write the complete final response now.";

/// Selected continuation strategy for an incomplete turn.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum ContinuationTier {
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
pub(crate) struct ContinuationPlan {
    pub(crate) tier: ContinuationTier,
    pub(crate) reason: IncompleteReason,
    pub(crate) hop_index: u32,
}

/// Immutable inputs for [`plan_continuation`].
#[expect(
    clippy::struct_excessive_bools,
    reason = "Explicit protocol gating flags keep tier selection auditably stateless."
)]
pub(crate) struct ContinuationInputs<'a> {
    pub(crate) dialect: ProviderDialect,
    pub(crate) is_openrouter: bool,
    pub(crate) store_enabled: bool,
    pub(crate) background_long_decode: bool,
    pub(crate) acc: &'a StreamOutcome,
    pub(crate) reason: IncompleteReason,
    pub(crate) auto_continue_count: u32,
    pub(crate) max_auto_continuations: u32,
    pub(crate) short_retry_count: u32,
    pub(crate) remaining_context_tokens: Option<u64>,
    pub(crate) can_use_server_chain: bool,
    pub(crate) server_id: Option<&'a str>,
}

/// Returns `true` when `blocks` contains at least one valid cryptographic/signed reasoning block
/// (including Anthropic empty-thinking-string blocks carrying a non-empty signature).
#[must_use]
pub(crate) fn has_signed_reasoning(blocks: &[ReasoningBlock]) -> bool {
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
pub(crate) fn resume_prompt_for(reason: IncompleteReason, has_visible_text: bool) -> String {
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
pub(crate) fn tier1d_carryover_budget_chars(remaining_context_tokens: Option<u64>) -> usize {
    remaining_context_tokens.map_or(MAX_UNSIGNED_CARRYOVER_CHARS, |rem| {
        let quarter_tokens = rem / 4;
        let chars = usize::try_from(quarter_tokens.saturating_mul(4)).unwrap_or(usize::MAX);
        chars.min(MAX_UNSIGNED_CARRYOVER_CHARS)
    })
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

impl super::engine_runs::DurableRun<'_> {
    pub(super) fn terminal_completion_for_step(
        &self,
        step: &super::engine_runs::PreparedStep,
        pending_tools: &[crate::replay_policy::StoredToolCall],
        paused_turn: bool,
        abnormal_stop: bool,
    ) -> Option<bistre_storage::AtomicRunCompletion> {
        if !pending_tools.is_empty() || paused_turn {
            return None;
        }
        let will_stop = self.cancelled
            || self.failed_key.is_some()
            || (!self
                .storage
                .list_pending_steering(self.thread_id)
                .is_ok_and(|p| !p.is_empty())
                && !self.services.bg_tasks.has_pending_wakeups(self.thread_id)
                && !self
                    .services
                    .bg_tasks
                    .has_active_non_daemon_tasks(self.thread_id)
                && (!self.persistent_mode
                    || abnormal_stop
                    || crate::goal::tools_wire_has_goal_complete(&step.tools_wire)));
        if !will_stop {
            return None;
        }
        let disp = crate::continuation::RunDisposition::classify(
            self.cancelled,
            self.failed_key.clone(),
            self.incomplete_reason,
        );
        Some(crate::run_commit::atomic_completion(
            &disp,
            self.step_index,
            self.total_cost,
        ))
    }

    pub(super) async fn finalize(mut self) -> (String, bool) {
        if let Some(mut partial) = self.accumulated_res.take()
            && (!partial.full_text.trim().is_empty() || !partial.thinking_text.trim().is_empty())
        {
            partial.interrupted = true;
            let origin = partial.origin.clone().unwrap_or_else(|| {
                crate::run_commit::fallback_origin(
                    self.provider,
                    self.model,
                    String::new(),
                    String::new(),
                )
            });
            let store_enabled = partial.store_enabled;
            let manual_src = self.manual_continue_source_id.take();
            let pre_disp = crate::continuation::RunDisposition::classify(
                self.cancelled,
                self.failed_key.clone(),
                self.incomplete_reason,
            );
            let mut commit_fail = None;
            let saved = crate::run_commit::commit_assistant_reply(
                &crate::run_commit::AssistantCommitArgs {
                    storage: self.storage,
                    services: self.services,
                    events_tx: self.events_tx,
                    thread_id: self.thread_id,
                    run_id: self.run_id,
                    parent_id: &self.current_parent_id,
                    provider: self.provider,
                    model: self.model,
                    request_id: &format!("{}:llm:{}:partial", self.run_id, self.step_index),
                    origin,
                    store_enabled,
                    elapsed_ms: i64::try_from(self.run_started.elapsed().as_millis())
                        .unwrap_or(i64::MAX),
                    cost_known: self.any_cost_known,
                    manual_continue_source_id: manual_src.as_deref(),
                    strip_unexecuted_tools: true,
                    run_completion: Some(crate::run_commit::atomic_completion(
                        &pre_disp,
                        self.step_index,
                        self.total_cost,
                    )),
                },
                &mut partial,
                None,
                &mut commit_fail,
            );
            if saved.is_some() {
                self.run_finalized_in_commit = true;
            } else if self.failed_key.is_none() {
                self.failed_key = commit_fail;
            }
        }
        self.services.host_actions.clear_run(self.run_id);
        if !self.cancelled {
            crate::agent_approvals::run_end_hooks_for_thread(
                self.storage,
                self.events_tx,
                self.thread_id,
                self.last_workspace_root,
                self.failed_key.is_some(),
            )
            .await;
        }
        crate::run_commit::finalize_run_disposition(
            self.storage,
            self.events_tx,
            self.thread_id,
            self.run_id,
            self.run_finalized_in_commit,
            self.cancelled,
            self.failed_key,
            self.incomplete_reason,
            self.step_index,
            self.total_cost,
        );
        (self.current_stream_node_id, self.cancelled)
    }
}
