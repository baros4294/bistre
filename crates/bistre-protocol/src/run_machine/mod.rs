//! Pure deterministic `AgentRunMachine` state machine kernel for primary and subagent runs.
//!
//! All state transitions in [`AgentRunMachine::step`] are synchronous, pure, and free of
//! `Instant::now`, `Uuid::now_v7`, SQLite, or HTTP I/O so every lifecycle path can be
//! verified deterministically without async runtimes or wall-clock drift.

pub mod continuation_types;
pub mod replay_types;
pub mod stream_stitch;
pub mod transitions;
mod types;

use crate::{DiagnosticKey, RunStatus};
pub use continuation_types::{
    ContinuationPlan, ContinuationTier, IncompleteReason, MAX_AUTO_CONTINUATIONS, RunDisposition,
};
pub use replay_types::{ManualClock, ProviderStreamRequest, RuntimeClock, continuation_tier_label};
use stream_stitch::{
    canonical_tool_batch_signature, detect_tool_cycle, record_tool_batch_signature,
};
pub use transitions::{RunTransitionError, validate_run_status_transition};
pub use types::{
    REPLAY_SAFE_TOOLS, RunEffect, RunEvent, RunKind, RunMachineConfig, RunMachineState, RunPhase,
    StreamHopResult, ToolBatchResult, ToolReplaySafety, classify_tool_replay_safety,
    llm_step_idempotency_key,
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
            state.phase = RunPhase::WaitingForTasks;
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

    fn on_backoff_elapsed(mut state: RunMachineState) -> (RunMachineState, Vec<RunEffect>) {
        let from = state.status;
        state.status = RunStatus::Running;
        state.phase = RunPhase::Preparing;
        let effects = if from == RunStatus::Running {
            Vec::new()
        } else {
            vec![RunEffect::TransitionStatus {
                from,
                to: RunStatus::Running,
                error_key: None,
            }]
        };
        (state, effects)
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
            state.phase = RunPhase::WaitingForTasks;
            return (state, vec![RunEffect::ResolveSteering]);
        }
        Self::advance_step_or_finalize(state)
    }

    fn on_steering_resolved(
        mut state: RunMachineState,
        has_work: bool,
        cancelled: bool,
        failed_key: Option<String>,
    ) -> (RunMachineState, Vec<RunEffect>) {
        if cancelled {
            state.cancelled = true;
            return Self::enter_finalizing(state);
        }
        if let Some(key) = failed_key {
            state.failed_key = Some(key);
            return Self::enter_finalizing(state);
        }
        if has_work {
            return Self::advance_step_or_finalize(state);
        }
        Self::enter_finalizing(state)
    }

    fn on_tasks_woke_up(
        mut state: RunMachineState,
        has_work: bool,
        cancelled: bool,
    ) -> (RunMachineState, Vec<RunEffect>) {
        if cancelled {
            state.cancelled = true;
            return Self::enter_finalizing(state);
        }
        let from = state.status;
        state.status = RunStatus::Running;
        let mut effects = Vec::new();
        if from != RunStatus::Running {
            effects.push(RunEffect::TransitionStatus {
                from,
                to: RunStatus::Running,
                error_key: None,
            });
        }
        if has_work {
            state.step_index = state.step_index.saturating_add(1);
            state.phase = RunPhase::Preparing;
            (state, effects)
        } else {
            let (next, fin_effects) = Self::enter_finalizing(state);
            effects.extend(fin_effects);
            (next, effects)
        }
    }

    fn advance_step_or_finalize(mut state: RunMachineState) -> (RunMachineState, Vec<RunEffect>) {
        let next_step = state.step_index.saturating_add(1);
        if state.config.max_steps > 0 && next_step >= state.config.max_steps {
            return Self::fail_step_limit(state);
        }
        state.step_index = next_step;
        state.short_retry_count = 0;
        state.phase = RunPhase::Preparing;
        (state, Vec::new())
    }

    fn fail_step_limit(mut state: RunMachineState) -> (RunMachineState, Vec<RunEffect>) {
        let max_steps = state.config.max_steps;
        state.failed_key = Some(DiagnosticKey::RunStepLimitReached.as_key().to_owned());
        let (next, mut effects) = Self::enter_finalizing(state);
        effects.insert(
            0,
            RunEffect::EmitDiagnostic {
                key: DiagnosticKey::RunStepLimitReached,
                detail_code: Some(format!("max_steps={max_steps}")),
            },
        );
        (next, effects)
    }

    fn transition_phase(
        mut state: RunMachineState,
        phase: RunPhase,
        to: RunStatus,
        error_key: Option<String>,
    ) -> (RunMachineState, Vec<RunEffect>) {
        let from = state.status;
        state.phase = phase;
        state.status = to;
        let effects = if from == to {
            Vec::new()
        } else {
            vec![RunEffect::TransitionStatus {
                from,
                to,
                error_key,
            }]
        };
        (state, effects)
    }

    fn enter_finalizing(mut state: RunMachineState) -> (RunMachineState, Vec<RunEffect>) {
        let disposition = RunDisposition::classify(
            state.cancelled,
            state.failed_key.clone(),
            state.incomplete_reason,
        );
        let final_status = disposition.run_status();
        let error_key = disposition.error_key();
        state.phase = RunPhase::Finalizing;
        let step_index = state.step_index;
        let total_cost = state.total_cost;
        (
            state,
            vec![RunEffect::FinalizeRun {
                final_status,
                error_key,
                step_index,
                total_cost,
            }],
        )
    }

    fn complete_finalization(mut state: RunMachineState) -> (RunMachineState, Vec<RunEffect>) {
        let disposition = RunDisposition::classify(
            state.cancelled,
            state.failed_key.clone(),
            state.incomplete_reason,
        );
        let final_status = disposition.run_status();
        let from = state.status;
        let error_key = disposition.error_key();
        state.status = final_status;
        state.phase = RunPhase::Terminal(final_status);
        let effects = if from == final_status {
            Vec::new()
        } else {
            vec![RunEffect::TransitionStatus {
                from,
                to: final_status,
                error_key,
            }]
        };
        (state, effects)
    }
}

#[cfg(test)]
#[path = "tests.rs"]
mod tests;
