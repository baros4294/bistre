//! Isolated subagent step loop driven by `AgentRunMachine` with RAII registry cleanup,
//! combined parent/child stop cancellation, boundary steer-interrupts, and transport retries.

use std::{
    sync::Arc,
    sync::atomic::{AtomicBool, Ordering},
    time::{Duration, Instant},
};

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, EngineEvent, GenerationParams, MoneyMicros,
    NodeRecord, NodeRole,
};
use bistre_storage::StorageHandle;
use serde_json::Value;
use tokio::sync::{Notify, broadcast};

use crate::agent::delegate::{HelperConfig, HelperContext, HelperRunOutcome};
use crate::engine::run_machine::interpreter::{
    RunEffectAdapter, compute_retry_backoff, persist_live_status, run_effect_loop,
    wait_persisted_backoff,
};
use crate::engine::run_machine::{
    AgentRunMachine, RunEffect, RunEvent, RunKind, RunMachineConfig, RunMachineState,
    StreamHopResult, ToolBatchResult,
};
use crate::{
    agent_tools::ActiveToolCatalog,
    compaction::format_subagent_task_prompt,
    engine_runs::{StreamServices, reserve_paid_request},
    provider_backoff::ProviderBackoff,
    provider_prefs::{ProviderAdvancedPrefs, ProviderRequestOverrides},
    providers::StreamRequestOptions,
    replay_policy::ReplayContext,
    tool_spill::{err_internal, err_step_limit, err_stream},
    turn_context::PromptBudget,
};

const HELPER_WALL_CLOCK_DEADLINE: Duration = Duration::from_mins(10);
const SUBAGENT_MAX_TRANSPORT_RETRIES: u32 = 2;

pub(crate) struct ChildStopScope<'a> {
    pub(crate) scope: &'a str,
    pub(crate) stop: &'a Arc<AtomicBool>,
    pub(crate) interrupt: &'a Arc<AtomicBool>,
    pub(crate) notify: &'a Arc<Notify>,
    pub(crate) combined: Arc<AtomicBool>,
}

impl ChildStopScope<'_> {
    pub(crate) fn is_interrupted(&self) -> bool {
        self.interrupt.load(Ordering::SeqCst)
    }

    pub(crate) fn take_interrupt(&self) -> bool {
        self.interrupt.swap(false, Ordering::SeqCst)
    }
}

pub(crate) fn cancelled() -> BistreError {
    err_stream("cancelled")
}

/// Immutable execution context for one subagent step loop.
pub(crate) struct Helper<'a> {
    pub(crate) storage: &'a Arc<StorageHandle>,
    pub(crate) services: &'a StreamServices,
    pub(crate) events_tx: &'a broadcast::Sender<EngineEvent>,
    pub(crate) ctx: &'a HelperContext<'a>,
    pub(crate) tools: &'a ActiveToolCatalog,
    pub(crate) cfg: HelperConfig,
    pub(crate) thread_id: &'a str,
    pub(crate) run_id: &'a str,
    pub(crate) sub_run_id: Option<&'a str>,
    pub(crate) child_run_id: String,
    pub(crate) index: usize,
}

type StepEnv = (
    ProviderAdvancedPrefs,
    ProviderRequestOverrides,
    bool,
    Vec<Value>,
    String,
);

impl Helper<'_> {
    /// Runs a fresh subagent task from step 0.
    pub(crate) async fn run_task(self, task: &str) -> HelperRunOutcome {
        let prompt = format_subagent_task_prompt(task, &self.cfg.handoff_ledgers);
        let first = self.node(NodeRole::User, prompt, None);
        self.persist_transcript_node(&first, 0);
        self.run_loop(vec![first], 0).await
    }

    /// Runs from a hydrated transcript history starting at `start_step`.
    pub(crate) async fn run_loop(
        self,
        mut history: Vec<NodeRecord>,
        start_step: u32,
    ) -> HelperRunOutcome {
        let child_scope = self.sub_run_id.unwrap_or(&self.child_run_id).to_owned();
        let sig = self
            .services
            .subagent_registry
            .register_guarded(self.thread_id, &child_scope);
        let stop_scope = ChildStopScope {
            scope: &child_scope,
            stop: &sig.stop,
            interrupt: &sig.interrupt,
            notify: &sig.notify,
            combined: Arc::new(AtomicBool::new(false)),
        };
        let mut total_cost = self.cfg.initial_cost;
        let p = self.ctx.provider;
        let result = match crate::provider_prefs::load_provider_overrides(self.storage, &p.id) {
            Err(e) => Err(e),
            Ok(overrides) => {
                let step_env = (
                    crate::provider_prefs::load_provider_advanced(self.storage, &p.id),
                    overrides,
                    crate::net::is_loopback_url(&p.base_url),
                    self.tools.wire_tools_for_dialect(p.dialect),
                    self.tools.canonical_json(),
                );
                let mut machine = RunMachineState::new(RunMachineConfig {
                    run_id: child_scope.clone(),
                    thread_id: self.thread_id.to_owned(),
                    kind: RunKind::Subagent,
                    max_steps: self.cfg.max_steps.max(start_step.saturating_add(1)),
                    max_transport_retries: SUBAGENT_MAX_TRANSPORT_RETRIES,
                    max_consecutive_tool_failures: 3,
                });
                (machine.step_index, machine.total_cost) = (start_step, total_cost);
                let mut adapter = SubagentAdapter {
                    helper: &self,
                    step_env: &step_env,
                    stop_scope: &stop_scope,
                    history: &mut history,
                    deadline: Instant::now()
                        + self.cfg.deadline.unwrap_or(HELPER_WALL_CLOCK_DEADLINE),
                    retry_started: None,
                    pending_retry_err: None,
                    final_text: None,
                    terminal_err: None,
                };
                run_effect_loop(machine, &mut adapter)
                    .await
                    .and_then(|final_state| {
                        total_cost = final_state.total_cost;
                        adapter.terminal_err.map_or_else(
                            || adapter.final_text.ok_or_else(|| err_step_limit("helper")),
                            Err,
                        )
                    })
            }
        };
        HelperRunOutcome {
            result,
            child_stopped: sig.stop.load(Ordering::SeqCst),
            total_cost,
        }
    }

    pub(crate) fn is_cancelled(&self, stop_scope: &ChildStopScope<'_>) -> bool {
        self.ctx.cancel_flag.load(Ordering::SeqCst) || stop_scope.stop.load(Ordering::SeqCst)
    }

    pub(crate) fn step_machine(
        &self,
        machine: &mut RunMachineState,
        event: RunEvent,
    ) -> Vec<RunEffect> {
        let (next_m, effects) = AgentRunMachine::step(machine.clone(), event);
        *machine = next_m;
        self.apply_machine_effects(&effects);
        effects
    }

    async fn stream_one_step(
        &self,
        env: &StepEnv,
        stop_scope: &ChildStopScope<'_>,
        history: &mut Vec<NodeRecord>,
        step_budget: (u32, u32, Duration),
        total_cost: MoneyMicros,
    ) -> BistreResult<(crate::providers::StreamOutcome, MoneyMicros)> {
        let (adv, overrides, is_local, tools_wire, tools_canonical) = env;
        let (step, max_steps, remaining) = step_budget;
        let (provider, model) = (self.ctx.provider, self.ctx.model);
        self.prepare_step(history, step, total_cost);
        let (reservation, est_in) = if *is_local {
            (None, 0)
        } else {
            let (r, e) = reserve_paid_request(
                self.storage,
                self.services,
                self.thread_id,
                provider,
                adv,
                model,
                PromptBudget::Prompt(&self.cfg.system_prompt),
                history,
                bistre_protocol::SpendPurpose::Helper,
            )
            .await?;
            (Some(r), e)
        };
        if step + 1 == max_steps {
            let fin = "Final step: do not call any more tools. Reply now with your concise factual summary naming exact file paths and line numbers.";
            history.push(self.node(NodeRole::User, fin.to_owned(), None));
        }
        let seed = format!("{}:subagent:{}", self.thread_id, stop_scope.scope);
        let replay_ctx = ReplayContext::new(
            provider.dialect,
            &provider.id,
            model,
            &self.cfg.system_prompt,
            tools_canonical,
            Some(&seed),
        );
        let options = StreamRequestOptions {
            replay_ctx: Some(&replay_ctx),
            tools_wire: (!tools_wire.is_empty()).then_some(tools_wire.as_slice()),
            allow_insecure_http: adv.allow_insecure_http,
            endpoint_path: adv.endpoint_path.as_deref(),
            auth_mode: adv.auth_mode,
            disable_legacy_fallback: !adv.use_legacy_fallback,
            extra_headers: overrides.headers.clone(),
            extra_body_fields: overrides.body_fields.clone(),
            ..StreamRequestOptions::default()
        };
        stop_scope
            .combined
            .store(self.is_cancelled(stop_scope), Ordering::SeqCst);
        let gen_p = GenerationParams {
            reasoning_effort: bistre_protocol::ReasoningEffort::Low,
            ..GenerationParams::default()
        };
        let res = self
            .stream_with_combined_cancel(history, gen_p, &options, stop_scope, remaining)
            .await?;
        let step_cost = match reservation {
            Some(r) => {
                self.settle_helper_reservation(r, adv, &res, (stop_scope.scope, est_in, step))?
            }
            None => MoneyMicros::ZERO,
        };
        Ok((res, step_cost))
    }
}

struct SubagentAdapter<'a, 'b> {
    helper: &'a Helper<'b>,
    step_env: &'a StepEnv,
    stop_scope: &'a ChildStopScope<'a>,
    history: &'a mut Vec<NodeRecord>,
    deadline: Instant,
    retry_started: Option<Instant>,
    pending_retry_err: Option<BistreError>,
    final_text: Option<String>,
    terminal_err: Option<BistreError>,
}

impl SubagentAdapter<'_, '_> {
    async fn invoke_step(
        &mut self,
        state: &RunMachineState,
        step_index: u32,
    ) -> BistreResult<RunEvent> {
        let Some(rem) = self.deadline.checked_duration_since(Instant::now()) else {
            self.helper
                .persist_reconciled_stop(self.history, None, step_index);
            self.terminal_err = Some(err_step_limit("helper_deadline"));
            return Ok(RunEvent::StepFailed {
                error_key: DiagnosticKey::RunStepLimitReached,
                detail_code: Some("helper_deadline".to_owned()),
            });
        };
        let budget = (step_index, state.config.max_steps, rem);
        match self
            .helper
            .stream_one_step(
                self.step_env,
                self.stop_scope,
                self.history,
                budget,
                state.total_cost,
            )
            .await
        {
            Ok((res, cost_delta)) => Ok(self.handle_stream_ok(step_index, res, cost_delta)),
            Err(err) => Ok(self.handle_stream_err(state, step_index, rem, err)),
        }
    }

    fn handle_stream_ok(
        &mut self,
        step_index: u32,
        res: crate::providers::StreamOutcome,
        cost_delta: MoneyMicros,
    ) -> RunEvent {
        let next = step_index.saturating_add(1);
        self.retry_started = None;
        let interrupted = !self.is_cancelled() && self.stop_scope.take_interrupt();
        let cancelled = (res.cancelled && !interrupted) || self.is_cancelled();
        if interrupted {
            self.helper
                .pause_for_interrupt(self.stop_scope, self.history, next);
            return RunEvent::StreamCompleted(StreamHopResult {
                assistant_node_id: Some(format!("{}:asst:{step_index}", self.stop_scope.scope)),
                paused_turn: true,
                cost_delta,
                ..StreamHopResult::default()
            });
        }
        if !cancelled && res.tool_calls.is_empty() {
            let n = self
                .helper
                .node(NodeRole::Assistant, res.full_text.clone(), None);
            self.helper.persist_transcript_node(&n, next);
            self.final_text = Some(res.full_text);
        } else if !cancelled {
            self.helper
                .record_assistant_tool_turn(self.history, &res, next);
        }
        RunEvent::StreamCompleted(StreamHopResult {
            assistant_node_id: Some(format!("{}:asst:{step_index}", self.stop_scope.scope)),
            pending_tool_calls: if cancelled {
                Vec::new()
            } else {
                res.tool_calls
            },
            cancelled,
            cost_delta,
            ..StreamHopResult::default()
        })
    }

    fn handle_stream_err(
        &mut self,
        state: &RunMachineState,
        step_index: u32,
        rem: Duration,
        err: BistreError,
    ) -> RunEvent {
        if self.is_cancelled() {
            self.helper
                .persist_reconciled_stop(self.history, None, step_index);
            self.terminal_err = Some(cancelled());
            return RunEvent::CancelRequested;
        }
        if self.stop_scope.take_interrupt() {
            self.helper
                .pause_for_interrupt(self.stop_scope, self.history, step_index);
            return RunEvent::StreamCompleted(StreamHopResult {
                paused_turn: true,
                ..StreamHopResult::default()
            });
        }
        let wait = compute_retry_backoff(
            &err,
            state.retry_attempt,
            state.config.max_transport_retries,
            &mut self.retry_started,
            self.stop_scope.scope,
        )
        .map(|ms| ms.min(u64::try_from(rem.as_millis()).unwrap_or(u64::MAX)));
        *(if wait.is_some() {
            &mut self.pending_retry_err
        } else {
            &mut self.terminal_err
        }) = Some(err.clone());
        RunEvent::stream_failed(err.key, err.detail_code, wait)
    }
    async fn wait_backoff(&mut self, wait_ms: u64, retry_attempt: u32) -> RunEvent {
        self.stop_scope
            .combined
            .store(self.is_cancelled(), Ordering::SeqCst);
        let h = self.helper;
        let scope =
            ProviderBackoff::scope_key(&h.ctx.provider.id, h.ctx.model, h.ctx.keys.primary());
        let err = self.pending_retry_err.take();
        tokio::select! {
            ev = wait_persisted_backoff(
                h.storage,
                h.services,
                h.events_tx,
                &self.stop_scope.combined,
                (h.thread_id, h.sub_run_id, scope.as_str(), false),
                (err.as_ref(), wait_ms, retry_attempt),
            ) => ev,
            () = h.wait_stop_or_interrupt(self.stop_scope) => {
                if self.is_cancelled() {
                    self.stop_scope.combined.store(true, Ordering::SeqCst);
                    RunEvent::CancelRequested
                } else {
                    RunEvent::BackoffElapsed
                }
            }
        }
    }
}

impl RunEffectAdapter for SubagentAdapter<'_, '_> {
    fn is_cancelled(&self) -> bool {
        self.helper.is_cancelled(self.stop_scope)
    }

    async fn handle_effect(
        &mut self,
        state: &mut RunMachineState,
        effect: RunEffect,
    ) -> BistreResult<Option<RunEvent>> {
        match effect {
            RunEffect::TransitionStatus { to, error_key, .. } => {
                if !state.phase.is_terminal()
                    && let Some(id) = self.helper.sub_run_id
                {
                    persist_live_status(self.helper.storage, None, id, to, error_key);
                }
                Ok(None)
            }
            RunEffect::InvokeLlm { step_index, .. } => {
                self.invoke_step(state, step_index).await.map(Some)
            }
            RunEffect::ExecuteToolBatch { calls, .. } => {
                let next = state.step_index.saturating_add(1);
                let (stopped, interrupted_tool, any_succeeded, all_failed) = self
                    .helper
                    .append_tool_results(state, self.history, calls, next, self.stop_scope)
                    .await;
                if stopped {
                    self.helper
                        .persist_reconciled_stop(self.history, Some(""), next);
                } else if interrupted_tool {
                    self.stop_scope.combined.store(false, Ordering::SeqCst);
                    self.helper.drain_mailbox(self.history, next);
                }
                Ok(Some(RunEvent::ToolBatchCompleted(ToolBatchResult {
                    any_succeeded,
                    all_failed,
                    cancelled: stopped || self.is_cancelled(),
                    steered: interrupted_tool,
                    ..ToolBatchResult::default()
                })))
            }
            RunEffect::WaitBackoff {
                wait_ms,
                retry_attempt,
            } => Ok(Some(self.wait_backoff(wait_ms, retry_attempt).await)),
            RunEffect::EmitDiagnostic { key, detail_code } => {
                crate::events::emit_diag(self.helper.events_tx, key, detail_code);
                Ok(None)
            }
            RunEffect::ResolveSteering => Ok(Some(RunEvent::steering(false, false, None))),
            RunEffect::FinalizeRun {
                error_key,
                step_index,
                ..
            } => {
                if self.terminal_err.is_none() {
                    if state.cancelled {
                        self.helper
                            .persist_reconciled_stop(self.history, None, step_index);
                        self.terminal_err = Some(cancelled());
                    } else if let Some(key) = error_key {
                        let step_lim = key == DiagnosticKey::RunStepLimitReached.as_key();
                        self.terminal_err = Some(if step_lim {
                            err_step_limit("helper")
                        } else {
                            err_internal("tool_failure_breaker")
                        });
                    }
                }
                Ok(None)
            }
        }
    }
}
