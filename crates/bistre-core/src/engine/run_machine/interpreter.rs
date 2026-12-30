//! Shared production `RunEffect` interpreter for primary and subagent [`AgentRunMachine`] runs.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use bistre_protocol::{
    AgentRunRecord, BistreError, BistreResult, DiagnosticKey, EngineEvent, MoneyMicros, RunStatus,
    lock_or_recover,
};
use bistre_storage::{AgentRunUpdate, StorageHandle};
use tokio::sync::broadcast;

use crate::engine::run_machine::transitions::{
    transition_agent_run, transition_agent_run_emitting,
};
use crate::engine::run_machine::{AgentRunMachine, RunEffect, RunEvent, RunMachineState, RunPhase};
use crate::events::emit_logged;
use crate::providers::{AtomicStopSignal, until_cancelled};
use crate::replay_policy::StoredToolCall;
use crate::turn_context::{StreamServices, is_auto_retryable};

/// Initial execution target restored from SQLite when hydrating a durable run worker.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) enum RunResumeTarget {
    #[default]
    StartStep,
    ReplayToolBatch {
        assistant_node_id: String,
        calls: Vec<StoredToolCall>,
    },
    BackoffWait {
        retry_after_ms: i64,
    },
}

/// Hydrated counters and resume target restored from SQLite when resuming an existing durable run.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct RunMachineHydration {
    pub(crate) step_index: u32,
    pub(crate) run_step_seq: u32,
    pub(crate) total_cost: MoneyMicros,
    pub(crate) resume_target: RunResumeTarget,
}

impl RunMachineHydration {
    pub(crate) fn from_run(storage: &StorageHandle, run: &AgentRunRecord) -> BistreResult<Self> {
        Self::from_run_with_target(storage, run, RunResumeTarget::StartStep)
    }

    pub(crate) fn from_run_with_target(
        storage: &StorageHandle,
        run: &AgentRunRecord,
        resume_target: RunResumeTarget,
    ) -> BistreResult<Self> {
        let run_step_seq =
            u32::try_from(storage.list_run_steps(&run.id)?.len()).unwrap_or(u32::MAX);
        Ok(Self {
            step_index: run.step_index,
            run_step_seq,
            total_cost: run.cost_micros,
            resume_target,
        })
    }
}

/// Runtime adapter parameterized for primary (`DurableRun`) and subagent (`Helper`) loops.
pub(crate) trait RunEffectAdapter {
    fn is_cancelled(&self) -> bool;
    fn hydrated_backoff_wait_ms(&self, _state: &RunMachineState) -> Option<u64> {
        None
    }
    async fn handle_effect(
        &mut self,
        state: &mut RunMachineState,
        effect: RunEffect,
    ) -> BistreResult<Option<RunEvent>>;
}

fn is_cancellable_work_effect(effect: &RunEffect) -> bool {
    matches!(
        effect,
        RunEffect::InvokeLlm { .. }
            | RunEffect::ExecuteToolBatch { .. }
            | RunEffect::WaitBackoff { .. }
    )
}

/// Executes [`AgentRunMachine`] from `state` to [`RunPhase::is_terminal`].
pub(crate) async fn run_effect_loop<A: RunEffectAdapter>(
    mut state: RunMachineState,
    adapter: &mut A,
) -> BistreResult<RunMachineState> {
    while !state.phase.is_terminal() {
        let ev = match state.phase {
            RunPhase::Preparing | RunPhase::ExecutingTools | RunPhase::BackoffWait
                if adapter.is_cancelled() =>
            {
                RunEvent::CancelRequested
            }
            RunPhase::Preparing => RunEvent::StartStep,
            RunPhase::ExecutingTools => RunEvent::ResumeToolBatch,
            RunPhase::BackoffWait => match adapter.hydrated_backoff_wait_ms(&state) {
                Some(wait_ms) if wait_ms > 0 => RunEvent::ResumeBackoff { wait_ms },
                _ => RunEvent::BackoffElapsed,
            },
            RunPhase::Finalizing => RunEvent::FinalizeCompleted,
            _ => break,
        };
        let (next, effects) = AgentRunMachine::step(state, ev);
        let mut queue = VecDeque::from(effects);
        state = next;
        while let Some(effect) = queue.pop_front() {
            if state.phase.is_terminal()
                && (is_cancellable_work_effect(&effect)
                    || matches!(effect, RunEffect::ResolveSteering))
            {
                continue;
            }
            if !state.phase.is_terminal()
                && adapter.is_cancelled()
                && is_cancellable_work_effect(&effect)
            {
                queue.retain(|queued| {
                    !is_cancellable_work_effect(queued)
                        && !matches!(queued, RunEffect::ResolveSteering)
                });
                let (next_state, follow) = AgentRunMachine::step(state, RunEvent::CancelRequested);
                state = next_state;
                queue.extend(follow);
                continue;
            }
            if let Some(ev) = adapter.handle_effect(&mut state, effect).await? {
                let (next_state, follow) = AgentRunMachine::step(state, ev);
                state = next_state;
                queue.extend(follow);
            }
        }
    }
    Ok(state)
}

/// Computes retry backoff milliseconds for an auto-retryable transport error.
pub(crate) fn compute_retry_backoff(
    err: &BistreError,
    attempt: u32,
    max_retries: u32,
    started: &mut Option<Instant>,
    seed: &str,
) -> Option<u64> {
    if !is_auto_retryable(err) || attempt >= max_retries {
        return None;
    }
    let hint = err
        .retry_meta
        .as_ref()
        .and_then(|m| m.retry_after_ms)
        .map(|ms| ms.div_ceil(1000));
    let waited = started.get_or_insert_with(Instant::now).elapsed().as_secs();
    let max_wait = crate::agent::RETRY_WATCHDOG_MAX_WAIT_SECS;
    let jitter = crate::agent::jitter_seed(seed);
    crate::agent::compute_backoff_wait_ms(attempt, hint, waited, max_wait, jitter)
}

pub(crate) fn persist_status_patch(
    st: &StorageHandle,
    tx: Option<(
        &broadcast::Sender<crate::BroadcastEvent>,
        Option<&str>,
        bool,
    )>,
    run_id: &str,
    patch: AgentRunUpdate,
) {
    let res = match tx {
        Some((tx, tid, logged)) => {
            transition_agent_run_emitting(st, tx, tid.map(ToOwned::to_owned), run_id, patch, logged)
        }
        None => transition_agent_run(st, run_id, patch),
    };
    if let Err(err) = res {
        tracing::warn!(run_id, key = err.key.as_key(), "run status update failed");
    }
}

/// Persists a live non-backoff `RunStatus` transition on `agent_runs` via `transition_agent_run`.
pub(crate) fn persist_live_status(
    st: &StorageHandle,
    tx: Option<(&broadcast::Sender<crate::BroadcastEvent>, Option<&str>)>,
    run_id: &str,
    to: RunStatus,
    error_key: Option<String>,
) {
    if to == RunStatus::BackoffWait {
        return;
    }
    let patch = AgentRunUpdate {
        status: Some(to),
        retry_after_ms: (to == RunStatus::Running).then_some(None),
        error_key: error_key.map(Some),
        ..AgentRunUpdate::default()
    };
    let tx = tx.map(|(tx, tid)| (tx, tid, tid.is_some()));
    persist_status_patch(st, tx, run_id, patch);
}

/// Synchronously steps wait-state [`RunEvent`]s through [`AgentRunMachine::step`] and persists
/// emitted [`RunEffect::TransitionStatus`] effects via [`persist_live_status`].
pub(crate) struct LiveRunStepper<'a> {
    storage: &'a StorageHandle,
    events_tx: &'a broadcast::Sender<crate::BroadcastEvent>,
    thread_id: &'a str,
    run_id: &'a str,
    state: Mutex<&'a mut RunMachineState>,
    deferred_finalize: Mutex<Option<RunEffect>>,
}

impl<'a> LiveRunStepper<'a> {
    pub(crate) fn new(
        storage: &'a StorageHandle,
        events_tx: &'a broadcast::Sender<crate::BroadcastEvent>,
        thread_id: &'a str,
        run_id: &'a str,
        state: &'a mut RunMachineState,
    ) -> Self {
        Self {
            storage,
            events_tx,
            thread_id,
            run_id,
            state: Mutex::new(state),
            deferred_finalize: Mutex::new(None),
        }
    }

    pub(crate) fn step_event(&self, event: RunEvent) {
        let (effects, is_terminal) = {
            let mut guard = lock_or_recover(&self.state, "live_run_stepper");
            let placeholder = RunMachineState::new(guard.config.clone());
            let prev = std::mem::replace(&mut **guard, placeholder);
            let (next, effects) = AgentRunMachine::step(prev, event);
            let is_terminal = next.phase.is_terminal();
            **guard = next;
            (effects, is_terminal)
        };
        for effect in effects {
            match effect {
                RunEffect::TransitionStatus { to, error_key, .. } => {
                    if !is_terminal {
                        let tx = Some((self.events_tx, Some(self.thread_id)));
                        persist_live_status(self.storage, tx, self.run_id, to, error_key);
                    }
                }
                fin @ RunEffect::FinalizeRun { .. } => {
                    *lock_or_recover(&self.deferred_finalize, "deferred_finalize") = Some(fin);
                }
                RunEffect::EmitDiagnostic { key, detail_code } => {
                    crate::events::emit_diag_logged(
                        self.storage,
                        self.events_tx,
                        Some(self.thread_id.to_owned()),
                        key,
                        detail_code,
                    );
                }
                RunEffect::InvokeLlm { .. }
                | RunEffect::ExecuteToolBatch { .. }
                | RunEffect::WaitBackoff { .. }
                | RunEffect::ResolveSteering => {}
            }
        }
    }

    pub(crate) fn take_deferred_finalize(&self) -> Option<RunEffect> {
        lock_or_recover(&self.deferred_finalize, "deferred_finalize").take()
    }
}

/// Waits reactively until `wait` elapses, `cancel` fires, or `svc.wake` is notified.
pub(crate) async fn sleep_or_wake(
    svc: &StreamServices,
    cancel: &Arc<AtomicStopSignal>,
    scope: &str,
    wait: Duration,
) -> bool {
    tokio::select! {
        biased;
        () = until_cancelled(cancel) => {}
        () = tokio::time::sleep(wait) => {}
        () = svc.wake.notified() => if !cancel.is_stopped() {
            svc.provider_backoff.clear(scope);
        }
    }
    cancel.is_stopped()
}

/// Persists `RunStatus::BackoffWait` + `retry_after_ms`, emits `RunBackoffWaiting`, and waits.
pub(crate) async fn wait_persisted_backoff(
    st: &StorageHandle,
    svc: &StreamServices,
    tx: &broadcast::Sender<crate::BroadcastEvent>,
    cancel: &Arc<AtomicStopSignal>,
    target: (&str, Option<&str>, &str, bool),
    retry: (Option<&BistreError>, u64, u32),
) -> RunEvent {
    let ((tid, run_id, scope, logged), (err, wait_ms, attempt)) = (target, retry);
    let until = svc
        .now_unix_ms()
        .saturating_add(i64::try_from(wait_ms).unwrap_or(i64::MAX));
    if let Some(id) = run_id {
        let patch = AgentRunUpdate {
            status: Some(RunStatus::BackoffWait),
            retry_after_ms: Some(Some(until)),
            ..AgentRunUpdate::default()
        };
        persist_status_patch(st, Some((tx, Some(tid), logged)), id, patch);
    }
    if let Some(err) = err {
        let d = err.detail_code.as_deref().filter(|s| !s.trim().is_empty());
        let suffix = d.map_or_default(|s| format!(";detail={s}"));
        let key = err.key.as_key();
        let detail = format!("retry_in_ms={wait_ms};attempt={attempt};reason={key}{suffix}");
        let ev = EngineEvent::DiagnosticRaised {
            key: DiagnosticKey::RunBackoffWaiting,
            detail_code: Some(detail),
        };
        emit_logged(st, tx, Some(tid.to_owned()), ev);
    }
    if svc.advance_replay_clock(i64::try_from(wait_ms).unwrap_or(0)) {
        return if cancel.is_stopped() {
            RunEvent::CancelRequested
        } else {
            RunEvent::BackoffElapsed
        };
    }
    let wait = Duration::from_millis(wait_ms);
    svc.provider_backoff.note(scope, Instant::now(), wait);
    if sleep_or_wake(svc, cancel, scope, wait).await {
        RunEvent::CancelRequested
    } else {
        RunEvent::BackoffElapsed
    }
}

#[cfg(test)]
#[path = "interpreter_tests.rs"]
mod tests;
