//! Isolated subagent step loop driven by `AgentRunMachine` with RAII registry cleanup,
//! combined parent/child stop cancellation, boundary steer-interrupts, and transport retries.

use std::{
    sync::Arc,
    sync::atomic::{AtomicBool, Ordering},
    time::{Duration, Instant},
};

use bistre_protocol::{
    BistreError, BistreResult, EngineEvent, GenerationParams, MoneyMicros, NodeRecord, NodeRole,
};
use bistre_storage::StorageHandle;
use serde_json::{Value, json};
use tokio::sync::{Notify, broadcast};

use crate::agent::delegate::{HelperConfig, HelperContext, HelperRunOutcome};
use crate::agent::subagent::journal::{journal_subagent_tool_finish, journal_subagent_tool_start};
use crate::engine::run_machine::{
    AgentRunMachine, RunEffect, RunEvent, RunKind, RunMachineConfig, RunMachineState,
    StreamHopResult, ToolBatchResult,
};
use crate::{
    agent_tools::ActiveToolCatalog,
    compaction::format_subagent_task_prompt,
    engine_runs::{StreamServices, reserve_paid_request},
    provider_prefs::{ProviderAdvancedPrefs, ProviderRequestOverrides},
    providers::StreamRequestOptions,
    replay_policy::{ReplayContext, StoredToolCall, StoredToolResult},
    tool_spill::{err_step_limit, err_stream, spill_off_worker},
    turn_context::PromptBudget,
};

const HELPER_WALL_CLOCK_DEADLINE: Duration = Duration::from_mins(10);
const SUBAGENT_MAX_TRANSPORT_RETRIES: u32 = 2;
const SUBAGENT_RETRY_BASE_MS: u64 = 250;
const SUBAGENT_RETRY_CAP_MS: u64 = 2_000;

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

fn subagent_retry_backoff_ms(attempt: u32) -> u64 {
    SUBAGENT_RETRY_BASE_MS
        .saturating_mul(1_u64 << attempt.min(4))
        .min(SUBAGENT_RETRY_CAP_MS)
}

pub(crate) fn cancelled() -> BistreError {
    err_stream("cancelled")
}

fn stream_hop(
    assistant_node_id: Option<String>,
    pending_tool_calls: Vec<StoredToolCall>,
    paused_turn: bool,
    cancelled: bool,
    cost_delta: MoneyMicros,
) -> StreamHopResult {
    StreamHopResult {
        assistant_node_id,
        pending_tool_calls,
        paused_turn,
        cancelled,
        cost_delta,
        incomplete_reason: None,
        continuation_plan: None,
    }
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
        let result = self
            .run_steps_inner(&stop_scope, &mut history, start_step, &mut total_cost)
            .await;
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
        total_cost: &mut MoneyMicros,
    ) -> BistreResult<(crate::providers::StreamOutcome, MoneyMicros)> {
        let (adv, overrides, is_local, tools_wire, tools_canonical) = env;
        let (step, max_steps, remaining) = step_budget;
        let (provider, model) = (self.ctx.provider, self.ctx.model);
        self.prepare_step(history, step, *total_cost);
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
        *total_cost = total_cost.saturating_add(step_cost);
        Ok((res, step_cost))
    }

    async fn wait_retry_backoff(
        &self,
        wait_ms: u64,
        stop_scope: &ChildStopScope<'_>,
        deadline: Instant,
    ) -> BistreResult<()> {
        let Some(rem) = deadline.checked_duration_since(Instant::now()) else {
            return Err(err_step_limit("helper_deadline"));
        };
        tokio::select! {
            () = tokio::time::sleep(Duration::from_millis(wait_ms).min(rem)) => Ok(()),
            () = self.wait_stop_or_interrupt(stop_scope) => {
                if self.is_cancelled(stop_scope) { Err(cancelled()) } else { Ok(()) }
            }
        }
    }

    fn pause_for_interrupt(
        &self,
        stop_scope: &ChildStopScope<'_>,
        history: &mut Vec<NodeRecord>,
        step: u32,
    ) {
        stop_scope.combined.store(false, Ordering::SeqCst);
        self.persist_reconciled_stop(history, None, step);
        self.drain_mailbox(history, step);
    }

    async fn handle_stream_error(
        &self,
        machine: &mut RunMachineState,
        err: BistreError,
        stop_scope: &ChildStopScope<'_>,
        history: &mut Vec<NodeRecord>,
        deadline: Instant,
    ) -> BistreResult<bool> {
        let step = machine.step_index;
        if self.is_cancelled(stop_scope) {
            self.step_machine(machine, RunEvent::CancelRequested);
            self.persist_reconciled_stop(history, None, step);
            return Err(cancelled());
        }
        if stop_scope.take_interrupt() {
            let hop = stream_hop(None, Vec::new(), true, false, MoneyMicros::ZERO);
            self.step_machine(machine, RunEvent::StreamCompleted(hop));
            self.pause_for_interrupt(stop_scope, history, step);
            return Ok(true);
        }
        let retryable = crate::context::turn_context::is_auto_retryable(&err);
        let backoff_ms = retryable.then(|| subagent_retry_backoff_ms(machine.retry_attempt));
        let effects = self.step_machine(
            machine,
            RunEvent::StreamFailed {
                error_key: err.key,
                retryable,
                backoff_ms,
            },
        );
        let Some(wait_ms) = effects.iter().find_map(|e| match e {
            RunEffect::WaitBackoff { wait_ms, .. } => Some(*wait_ms),
            _ => None,
        }) else {
            return Err(err);
        };
        self.wait_retry_backoff(wait_ms, stop_scope, deadline)
            .await?;
        self.step_machine(machine, RunEvent::BackoffElapsed);
        Ok(true)
    }

    async fn run_steps_inner(
        &self,
        stop_scope: &ChildStopScope<'_>,
        history: &mut Vec<NodeRecord>,
        start_step: u32,
        total_cost: &mut MoneyMicros,
    ) -> BistreResult<String> {
        let p = self.ctx.provider;
        let step_env = (
            crate::provider_prefs::load_provider_advanced(self.storage, &p.id),
            crate::provider_prefs::load_provider_overrides(self.storage, &p.id)?,
            crate::net::is_loopback_url(&p.base_url),
            self.tools.wire_tools_for_dialect(p.dialect),
            self.tools.canonical_json(),
        );
        let max_steps = self.cfg.max_steps.max(start_step.saturating_add(1));
        let deadline = Instant::now() + self.cfg.deadline.unwrap_or(HELPER_WALL_CLOCK_DEADLINE);
        let mut machine = RunMachineState::new(RunMachineConfig {
            run_id: stop_scope.scope.to_owned(),
            thread_id: self.thread_id.to_owned(),
            kind: RunKind::Subagent,
            max_steps,
            max_transport_retries: SUBAGENT_MAX_TRANSPORT_RETRIES,
            max_consecutive_tool_failures: 3,
        });
        machine.step_index = start_step;

        while !machine.phase.is_terminal() && machine.step_index < max_steps {
            if self.is_cancelled(stop_scope) {
                self.step_machine(&mut machine, RunEvent::CancelRequested);
                self.persist_reconciled_stop(history, None, start_step);
                return Err(cancelled());
            }
            let Some(step) = self
                .step_machine(&mut machine, RunEvent::StartStep)
                .into_iter()
                .find_map(|e| match e {
                    RunEffect::InvokeLlm { step_index, .. } => Some(step_index),
                    _ => None,
                })
            else {
                break;
            };
            let Some(rem) = deadline.checked_duration_since(Instant::now()) else {
                self.persist_reconciled_stop(history, None, step);
                return Err(err_step_limit("helper_deadline"));
            };
            let (res, step_cost) = match self
                .stream_one_step(
                    &step_env,
                    stop_scope,
                    history,
                    (step, max_steps, rem),
                    total_cost,
                )
                .await
            {
                Ok(pair) => pair,
                Err(err) => {
                    if self
                        .handle_stream_error(&mut machine, err, stop_scope, history, deadline)
                        .await?
                    {
                        continue;
                    }
                    return Err(err_step_limit("helper"));
                }
            };
            let next = step.saturating_add(1);
            let interrupted = !self.is_cancelled(stop_scope) && stop_scope.take_interrupt();
            let is_stopped = (res.cancelled && !interrupted) || self.is_cancelled(stop_scope);
            let pending = if interrupted {
                Vec::new()
            } else {
                res.tool_calls.clone()
            };
            let hop = stream_hop(
                Some(format!("{}:asst:{step}", stop_scope.scope)),
                pending,
                interrupted,
                is_stopped,
                step_cost,
            );
            let hop_effects = self.step_machine(&mut machine, RunEvent::StreamCompleted(hop));
            if is_stopped {
                self.persist_reconciled_stop(history, None, next);
                return Err(cancelled());
            }
            if interrupted {
                self.pause_for_interrupt(stop_scope, history, next);
                continue;
            }
            let Some(calls) = hop_effects.into_iter().find_map(|e| match e {
                RunEffect::ExecuteToolBatch { calls, .. } => Some(calls),
                _ => None,
            }) else {
                let final_node = self.node(NodeRole::Assistant, res.full_text.clone(), None);
                self.persist_transcript_node(&final_node, next);
                return Ok(res.full_text);
            };
            self.record_assistant_tool_turn(history, &res, next);
            let (stopped, interrupted_tool, any_ok, all_failed) = self
                .append_tool_results(&mut machine, history, calls, next, stop_scope)
                .await;
            let batch = ToolBatchResult {
                any_succeeded: any_ok,
                all_failed,
                cancelled: stopped || self.is_cancelled(stop_scope),
                waiting_for_user: false,
            };
            self.step_machine(&mut machine, RunEvent::ToolBatchCompleted(batch));
            if stopped || self.is_cancelled(stop_scope) {
                return Err(cancelled());
            }
            if interrupted_tool {
                stop_scope.combined.store(false, Ordering::SeqCst);
                self.drain_mailbox(history, next);
            }
        }
        Err(err_step_limit("helper"))
    }

    fn take_boundary_stop(
        &self,
        stop_scope: &ChildStopScope<'_>,
        history: &mut Vec<NodeRecord>,
        call: StoredToolCall,
        iter: impl Iterator<Item = StoredToolCall>,
        step_index: u32,
    ) -> Option<(bool, bool)> {
        if !self.is_cancelled(stop_scope) && !stop_scope.take_interrupt() {
            return None;
        }
        let stopped = self.is_cancelled(stop_scope);
        if stopped {
            stop_scope.combined.store(true, Ordering::SeqCst);
        }
        self.tombstone_remaining(history, call, iter, step_index);
        Some((stopped, !stopped))
    }

    async fn append_tool_results(
        &self,
        machine: &mut RunMachineState,
        history: &mut Vec<NodeRecord>,
        calls: Vec<StoredToolCall>,
        step_index: u32,
        stop_scope: &ChildStopScope<'_>,
    ) -> (bool, bool, bool, bool) {
        let (mut any_ok, mut any_failed, mut stopped, mut interrupted) =
            (false, false, false, false);
        let mut iter = calls.into_iter();
        while let Some(call) = iter.next() {
            if let Some((s, i)) =
                self.take_boundary_stop(stop_scope, history, call.clone(), iter.clone(), step_index)
            {
                (stopped, interrupted) = (s, i);
                break;
            }
            journal_subagent_tool_start(self.storage, self.sub_run_id, step_index, &call);
            let (raw_text, is_error) = match self
                .execute_subagent_tool_call(machine, &call, stop_scope)
                .await
            {
                Ok(out) => (out.output_text, !out.ok),
                Err(err) => (format!("Error: {}", err.key.as_key()), true),
            };
            journal_subagent_tool_finish(self.storage, self.sub_run_id, &call.call_id, is_error);
            if let Some((s, i)) =
                self.take_boundary_stop(stop_scope, history, call.clone(), iter.clone(), step_index)
            {
                (stopped, interrupted) = (s, i);
                break;
            }
            if is_error {
                any_failed = true;
            } else {
                any_ok = true;
            }
            let text = spill_off_worker(
                &self.services.data_dir,
                self.thread_id,
                &call.call_id,
                &raw_text,
            )
            .await;
            let result = StoredToolResult {
                call_id: call.call_id,
                name: call.name,
                is_error,
                media_attachments: Vec::new(),
            };
            let tool_node = self.node(NodeRole::Tool, text, Some(json!({ "tool_result": result })));
            self.persist_transcript_node(&tool_node, step_index);
            history.push(tool_node);
        }
        (stopped, interrupted, any_ok, any_failed && !any_ok)
    }
}
