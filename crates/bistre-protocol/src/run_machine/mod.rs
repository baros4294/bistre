//! Pure deterministic `AgentRunMachine` state machine kernel for primary and subagent runs.
//!
//! All state transitions in [`AgentRunMachine::step`] are synchronous, pure, and free of
//! `Instant::now`, `Uuid::now_v7`, SQLite, or HTTP I/O so every lifecycle path can be
//! verified deterministically without async runtimes or wall-clock drift.

pub mod continuation_types;
pub mod recovery;
pub mod replay_types;
pub mod status;
mod step_helpers;
pub mod stream_stitch;
pub mod transitions;
mod types;

use crate::{DiagnosticKey, RunStatus};
pub use continuation_types::{
    ContinuationPlan, ContinuationTier, IncompleteReason, MAX_AUTO_CONTINUATIONS, RunDisposition,
};
pub use recovery::{
    IndeterminateToolEvidence, IntentSettlementPolicy, ReconcileScope, RecoveryAction,
    RunRecoveryDecision, RunRecoveryTransition, collect_replayable_intents, decide_run_recovery,
    find_indeterminate_tool_evidence, is_indeterminate_tool_step,
};
pub use replay_types::{ManualClock, ProviderStreamRequest, RuntimeClock, continuation_tier_label};
pub use status::{
    ACTIVE_RUN_STATUS_SQL_LIST, ALL_RUN_STATUSES, DAEMON_KEEP_ALIVE_RUN_STATUS_SQL_LIST,
    UNREAD_DONE_EXCLUDED_RUN_STATUS_SQL_LIST, WORKTREE_PROTECTED_RUN_STATUS_SQL_LIST,
};
use stream_stitch::{
    canonical_tool_batch_signature, detect_tool_cycle, record_tool_batch_signature,
};
pub use transitions::{RunTransitionError, validate_run_status_transition};
pub use types::{
    HydratedToolBatch, REPLAY_SAFE_TOOLS, RunEffect, RunEvent, RunKind, RunMachineConfig,
    RunMachineState, RunPhase, StreamHopResult, ToolBatchResult, ToolReplaySafety,
    classify_tool_replay_safety, llm_step_idempotency_key,
};

/// Pure deterministic kernel governing primary and subagent run lifecycles.
#[derive(Debug, Clone, Copy, Default)]
pub struct AgentRunMachine;

impl AgentRunMachine {
    /// Pure transition function: `(state, event) -> (next_state, effects)`.
    #[must_use]
    pub fn step(mut state: RunMachineState, event: RunEvent) -> (RunMachineState, Vec<RunEffect>) {
        if state.phase.is_terminal() {
            return (state, Vec::new());
        }
        if state.phase == RunPhase::Finalizing {
            return match event {
                RunEvent::FinalizeCompleted => Self::complete_finalization(state),
                RunEvent::CancelRequested => {
                    state.cancelled = true;
                    (state, Vec::new())
                }
                _ => (state, Vec::new()),
            };
        }
        match event {
            RunEvent::StartStep => Self::on_start_step(state),
            RunEvent::ResumeToolBatch => Self::on_resume_tool_batch(state),
            RunEvent::ResumeBackoff { wait_ms } => Self::on_resume_backoff(state, wait_ms),
            RunEvent::StreamCompleted(hop) => Self::on_stream_completed(state, hop),
            RunEvent::StreamFailed {
                error_key,
                detail_code,
                retryable,
                backoff_ms,
            } => Self::on_stream_failed(state, error_key, detail_code, retryable, backoff_ms),
            RunEvent::StreamInterruptedPartial { reason } => {
                state.incomplete_reason = Some(reason);
                Self::enter_finalizing(state)
            }
            RunEvent::ContextCompacted => Self::on_context_compacted(state),
            RunEvent::StepFailed {
                error_key,
                detail_code,
            } => Self::on_step_failed(state, error_key, detail_code),
            RunEvent::BackoffElapsed => Self::on_backoff_elapsed(state),
            RunEvent::ToolApprovalRequested => Self::transition_phase(
                state,
                RunPhase::WaitingApproval,
                RunStatus::WaitingApproval,
                None,
            ),
            RunEvent::ToolApprovalResolved { cancelled } => {
                if cancelled {
                    state.cancelled = true;
                    Self::enter_finalizing(state)
                } else {
                    Self::transition_phase(
                        state,
                        RunPhase::ExecutingTools,
                        RunStatus::Running,
                        None,
                    )
                }
            }
            RunEvent::ToolBatchCompleted(batch) => Self::on_tool_batch_completed(state, batch),
            RunEvent::WaitingForTasksEntered => Self::transition_phase(
                state,
                RunPhase::WaitingForTasks,
                RunStatus::WaitingForTasks,
                None,
            ),
            RunEvent::TasksWokeUp {
                has_work,
                cancelled,
            } => Self::on_tasks_woke_up(state, has_work, cancelled),
            RunEvent::SteeringResolved {
                has_work,
                cancelled,
                failed_key,
            } => Self::on_steering_resolved(state, has_work, cancelled, failed_key),
            RunEvent::CancelRequested => {
                state.cancelled = true;
                Self::enter_finalizing(state)
            }
            RunEvent::FinalizeCompleted => Self::complete_finalization(state),
        }
    }

    fn on_start_step(mut state: RunMachineState) -> (RunMachineState, Vec<RunEffect>) {
        let mut effects = Vec::new();
        let continuation = state.pending_continuation.take();
        if let Some(ref plan) = continuation
            && plan.tier == ContinuationTier::Tier1DCleanRetry
        {
            state.short_retry_count = state.short_retry_count.saturating_add(1);
        }
        state.run_step_seq = state.run_step_seq.saturating_add(1);
        let key = state.current_llm_idempotency_key();
        state.phase = if continuation.is_some() {
            RunPhase::Continuing
        } else {
            RunPhase::Streaming
        };
        effects.push(RunEffect::InvokeLlm {
            request_id: key.clone(),
            idempotency_key: key,
            step_index: state.step_index,
            continuation,
        });
        (state, effects)
    }

    fn on_stream_completed(
        mut state: RunMachineState,
        hop: StreamHopResult,
    ) -> (RunMachineState, Vec<RunEffect>) {
        state.retry_attempt = 0;
        state.total_cost = state.total_cost.saturating_add(hop.cost_delta);
        if hop.cancelled {
            state.cancelled = true;
            return Self::enter_finalizing(state);
        }
        if let Some(fail_key) = hop.commit_failed_key {
            state.failed_key = Some(fail_key);
            return Self::enter_finalizing(state);
        }
        if let Some(plan) = hop.continuation_plan
            && plan.tier != ContinuationTier::Stop
        {
            state.auto_continue_count = state.auto_continue_count.saturating_add(1);
            state.incomplete_reason = hop.incomplete_reason;
            state.pending_continuation = Some(plan);
            state.phase = RunPhase::Preparing;
            return (state, Vec::new());
        }
        state.auto_continue_count = 0;
        state.short_retry_count = 0;
        state.incomplete_reason = hop.incomplete_reason;
        if hop.pending_tool_calls.is_empty() && hop.paused_turn {
            return Self::advance_step_or_finalize(state);
        }
        if !hop.pending_tool_calls.is_empty() {
            if state.config.max_steps > 0 && state.step_index >= state.config.max_steps {
                return Self::fail_step_limit(state);
            }
            let sig = canonical_tool_batch_signature(&hop.pending_tool_calls);
            if detect_tool_cycle(&state.tool_batch_history, &sig) {
                return Self::on_step_failed(
                    state,
                    DiagnosticKey::InternalError,
                    Some("tool_loop_breaker".to_owned()),
                );
            }
            if let Some(asst_id) = hop.assistant_node_id {
                record_tool_batch_signature(&mut state.tool_batch_history, sig);
                state.phase = RunPhase::ExecutingTools;
                return (
                    state,
                    vec![RunEffect::ExecuteToolBatch {
                        assistant_node_id: asst_id,
                        calls: hop.pending_tool_calls,
                    }],
                );
            }
        }
        if hop.check_steering && state.failed_key.is_none() {
            return (state, vec![RunEffect::ResolveSteering]);
        }
        Self::enter_finalizing(state)
    }

    fn on_context_compacted(mut state: RunMachineState) -> (RunMachineState, Vec<RunEffect>) {
        state.auto_continue_count = 0;
        state.short_retry_count = 0;
        state.retry_attempt = 0;
        state.incomplete_reason = None;
        state.pending_continuation = None;
        state.phase = RunPhase::Preparing;
        (state, Vec::new())
    }

    fn on_step_failed(
        mut state: RunMachineState,
        error_key: DiagnosticKey,
        detail_code: Option<String>,
    ) -> (RunMachineState, Vec<RunEffect>) {
        state.failed_key = Some(error_key.as_key().to_owned());
        let (next, mut effects) = Self::enter_finalizing(state);
        effects.insert(
            0,
            RunEffect::EmitDiagnostic {
                key: error_key,
                detail_code,
            },
        );
        (next, effects)
    }

    fn on_stream_failed(
        mut state: RunMachineState,
        error_key: DiagnosticKey,
        detail_code: Option<String>,
        retryable: bool,
        backoff_ms: Option<u64>,
    ) -> (RunMachineState, Vec<RunEffect>) {
        if retryable
            && state.retry_attempt < state.config.max_transport_retries
            && let Some(wait_ms) = backoff_ms
        {
            state.retry_attempt = state.retry_attempt.saturating_add(1);
            let from = state.status;
            state.status = RunStatus::BackoffWait;
            state.phase = RunPhase::BackoffWait;
            let effects = vec![
                RunEffect::TransitionStatus {
                    from,
                    to: RunStatus::BackoffWait,
                    error_key: None,
                },
                RunEffect::WaitBackoff {
                    wait_ms,
                    retry_attempt: state.retry_attempt,
                },
            ];
            return (state, effects);
        }
        Self::on_step_failed(state, error_key, detail_code)
    }

    fn on_tool_batch_completed(
        mut state: RunMachineState,
        batch: ToolBatchResult,
    ) -> (RunMachineState, Vec<RunEffect>) {
        state.cancelled |= batch.cancelled;
        if batch.any_succeeded {
            state.consecutive_tool_failures = 0;
        } else if batch.all_failed {
            state.consecutive_tool_failures = state.consecutive_tool_failures.saturating_add(1);
        }
        if state.consecutive_tool_failures >= state.config.max_consecutive_tool_failures {
            state.failed_key = Some(DiagnosticKey::InternalError.as_key().to_owned());
            let (next, mut effects) = Self::enter_finalizing(state);
            effects.insert(
                0,
                RunEffect::EmitDiagnostic {
                    key: DiagnosticKey::InternalError,
                    detail_code: Some("tool_failure_breaker".to_owned()),
                },
            );
            return (next, effects);
        }
        if state.cancelled || batch.waiting_for_user {
            return Self::enter_finalizing(state);
        }
        if batch.steered {
            let next_step = state.step_index.saturating_add(1);
            if state.config.max_steps > 0 && next_step >= state.config.max_steps {
                return Self::fail_step_limit(state);
            }
            return (state, vec![RunEffect::ResolveSteering]);
        }
        Self::advance_step_or_finalize(state)
    }
}

#[cfg(test)]
#[path = "tests.rs"]
mod tests;
