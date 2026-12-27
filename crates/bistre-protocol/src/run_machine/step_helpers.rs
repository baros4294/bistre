//! Pure transition helpers extracted from [`super::AgentRunMachine`] to keep `mod.rs` concise.

use super::AgentRunMachine;
use super::continuation_types::RunDisposition;
use super::stream_stitch::{canonical_tool_batch_signature, record_tool_batch_signature};
use super::types::{RunEffect, RunMachineState, RunPhase};
use crate::{DiagnosticKey, RunStatus};

impl AgentRunMachine {
    pub(super) fn on_resume_tool_batch(
        mut state: RunMachineState,
    ) -> (RunMachineState, Vec<RunEffect>) {
        let Some(batch) = state.pending_tool_batch.take() else {
            state.phase = RunPhase::Preparing;
            return (state, Vec::new());
        };
        if batch.calls.is_empty() {
            state.phase = RunPhase::Preparing;
            return (state, Vec::new());
        }
        let sig = canonical_tool_batch_signature(&batch.calls);
        record_tool_batch_signature(&mut state.tool_batch_history, sig);
        state.phase = RunPhase::ExecutingTools;
        state.status = RunStatus::Running;
        (
            state,
            vec![RunEffect::ExecuteToolBatch {
                assistant_node_id: batch.assistant_node_id,
                calls: batch.calls,
            }],
        )
    }

    pub(super) fn on_resume_backoff(
        mut state: RunMachineState,
        wait_ms: u64,
    ) -> (RunMachineState, Vec<RunEffect>) {
        state.pending_backoff_until_ms = None;
        if wait_ms == 0 {
            return Self::on_backoff_elapsed(state);
        }
        state.status = RunStatus::BackoffWait;
        state.phase = RunPhase::BackoffWait;
        let retry_attempt = state.retry_attempt;
        (
            state,
            vec![RunEffect::WaitBackoff {
                wait_ms,
                retry_attempt,
            }],
        )
    }

    pub(super) fn on_backoff_elapsed(
        mut state: RunMachineState,
    ) -> (RunMachineState, Vec<RunEffect>) {
        state.pending_backoff_until_ms = None;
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

    pub(super) fn on_steering_resolved(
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

    pub(super) fn on_tasks_woke_up(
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

    pub(super) fn advance_step_or_finalize(
        mut state: RunMachineState,
    ) -> (RunMachineState, Vec<RunEffect>) {
        let next_step = state.step_index.saturating_add(1);
        if state.config.max_steps > 0 && next_step >= state.config.max_steps {
            return Self::fail_step_limit(state);
        }
        state.step_index = next_step;
        state.short_retry_count = 0;
        state.phase = RunPhase::Preparing;
        (state, Vec::new())
    }

    pub(super) fn fail_step_limit(mut state: RunMachineState) -> (RunMachineState, Vec<RunEffect>) {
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

    pub(super) fn transition_phase(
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

    pub(super) fn enter_finalizing(
        mut state: RunMachineState,
    ) -> (RunMachineState, Vec<RunEffect>) {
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

    pub(super) fn complete_finalization(
        mut state: RunMachineState,
    ) -> (RunMachineState, Vec<RunEffect>) {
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
