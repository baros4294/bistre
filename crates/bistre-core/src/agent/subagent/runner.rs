//! Isolated subagent step loop with RAII registry cleanup, combined parent/child stop
//! cancellation, wall-clock deadline enforcement, mailbox draining, stop reconciliation,
//! approval-broker routing, and scheduler build environment propagation.

use std::{
    sync::Arc,
    sync::atomic::{AtomicBool, Ordering},
    time::{Duration, Instant},
};

use bistre_protocol::{
    BistreError, BistreResult, EngineEvent, GenerationParams, MoneyMicros, NodeRecord, NodeRole,
};
use bistre_storage::{AgentRunUpdate, StorageHandle};
use serde_json::{Value, json};
use tokio::sync::{Notify, broadcast};
use uuid::Uuid;

use crate::agent::delegate::{HelperConfig, HelperContext, HelperRunOutcome};
use crate::agent::subagent::journal::{journal_subagent_tool_finish, journal_subagent_tool_start};
use crate::agent::subagent::runtime::persist_run_state;
use crate::engine::run_machine::{
    AgentRunMachine, RunEvent, RunKind, RunMachineConfig, RunMachineState, StreamHopResult,
    ToolBatchResult,
};
use crate::{
    agent_tools::ActiveToolCatalog,
    compaction::{compact_subagent_history_summary, format_subagent_task_prompt},
    engine_runs::{StreamServices, reserve_paid_request},
    events::{emit, note_write},
    provider_prefs::{ProviderAdvancedPrefs, ProviderRequestOverrides},
    providers::StreamRequestOptions,
    replay_policy::{ReplayContext, StoredToolCall, StoredToolResult},
    tool_spill::{err_step_limit, err_stream, spill_off_worker},
    turn_context::PromptBudget,
};

const HELPER_WALL_CLOCK_DEADLINE: Duration = Duration::from_mins(10);
const MAX_MAILBOX_DRAIN_PER_STEP: usize = 8;

pub(crate) struct ChildStopScope<'a> {
    pub(crate) scope: &'a str,
    pub(crate) stop: &'a Arc<AtomicBool>,
    pub(crate) notify: &'a Arc<Notify>,
    pub(crate) combined: Arc<AtomicBool>,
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
        let (stop, notify, _guard) = self
            .services
            .subagent_registry
            .register_guarded(&child_scope);
        let stop_scope = ChildStopScope {
            scope: &child_scope,
            stop: &stop,
            notify: &notify,
            combined: Arc::new(AtomicBool::new(false)),
        };
        let mut total_cost = self.cfg.initial_cost;
        let result = self
            .run_steps_inner(&stop_scope, &mut history, start_step, &mut total_cost)
            .await;
        HelperRunOutcome {
            result,
            child_stopped: stop.load(Ordering::SeqCst),
            total_cost,
        }
    }

    fn node(&self, role: NodeRole, content: String, meta: Option<Value>) -> NodeRecord {
        crate::events::make_node(
            (Uuid::now_v7().to_string(), self.thread_id, None),
            role,
            content,
            meta.map(|m| m.to_string()),
            crate::engine_runs::utc_now_unix_ms(),
        )
    }

    fn persist_transcript_node(&self, node: &NodeRecord, step_index: u32) {
        let Some(sub_id) = self.sub_run_id else {
            return;
        };
        note_write(
            "subagent_transcript_node",
            self.storage.append_subagent_transcript_node(
                sub_id.to_owned(),
                self.thread_id.to_owned(),
                node.role,
                node.content.clone(),
                node.provider_meta_json.clone(),
            ),
        );
        emit(
            self.events_tx,
            EngineEvent::SubagentTranscriptUpdated {
                thread_id: self.thread_id.to_owned(),
                parent_run_id: self.run_id.to_owned(),
                sub_run_id: sub_id.to_owned(),
                role: node.role,
                content: node.content.clone(),
                step_index,
            },
        );
    }

    fn persist_reconciled_stop(
        &self,
        history: &mut Vec<NodeRecord>,
        partial: Option<&str>,
        step: u32,
    ) {
        let (before_len, before_meta) = (
            history.len(),
            history.last().and_then(|n| n.provider_meta_json.clone()),
        );
        crate::agent::subagent::reconcile_stopped_transcript(history, partial);
        if history.len() > before_len {
            for node in history.get(before_len..).unwrap_or_default() {
                self.persist_transcript_node(node, step);
            }
        } else if let Some(sub_id) = self.sub_run_id
            && let Some(last) = history.last()
            && last.provider_meta_json != before_meta
        {
            let upd = self.storage.update_last_subagent_transcript_meta(
                sub_id.to_owned(),
                last.provider_meta_json.clone(),
            );
            note_write("reconcile_stopped_meta", upd);
        }
    }

    fn drain_mailbox(&self, history: &mut Vec<NodeRecord>, step: u32) {
        let Some(sub_id) = self.sub_run_id else {
            return;
        };
        for _ in 0..MAX_MAILBOX_DRAIN_PER_STEP {
            let msg = match self
                .storage
                .consume_next_subagent_mailbox(sub_id.to_owned(), i64::from(step))
            {
                Ok(Some(m)) => m,
                Ok(None) => break,
                Err(err) => {
                    tracing::warn!(key = err.key.as_key(), "subagent mailbox drain failed");
                    break;
                }
            };
            let steer_node = self.node(NodeRole::User, msg.content, None);
            self.persist_transcript_node(&steer_node, step);
            history.push(steer_node);
            emit(
                self.events_tx,
                EngineEvent::SubagentMailboxUpdated {
                    thread_id: self.thread_id.to_owned(),
                    sub_run_id: sub_id.to_owned(),
                    seq: msg.seq,
                    sender: msg.sender,
                    delivery_mode: msg.delivery_mode,
                    consumed: true,
                },
            );
        }
    }

    pub(crate) fn is_cancelled(&self, stop_scope: &ChildStopScope<'_>) -> bool {
        self.ctx.cancel_flag.load(Ordering::SeqCst) || stop_scope.stop.load(Ordering::SeqCst)
    }

    fn prepare_step(&self, history: &mut Vec<NodeRecord>, step: u32, cost: MoneyMicros) {
        self.drain_mailbox(history, step);
        if history.len() > 24 {
            let keep_tail = history.split_off(history.len().saturating_sub(10));
            let summary = compact_subagent_history_summary(history, &self.cfg.handoff_ledgers);
            *history = vec![self.node(NodeRole::User, summary, None)];
            history.extend(keep_tail);
        }
        if let Some(sub_id) = self.sub_run_id {
            let p = AgentRunUpdate {
                step_index: Some(step.saturating_add(1)),
                cost_micros: Some(cost),
                ..AgentRunUpdate::default()
            };
            persist_run_state(self.storage, self.events_tx, sub_id, p, "helper_step");
        }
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
        let (st, svc) = (self.storage, self.services);
        let (reservation, est_in) = if *is_local {
            (None, 0)
        } else {
            let prompt = PromptBudget::Prompt(&self.cfg.system_prompt);
            let purpose = bistre_protocol::SpendPurpose::Helper;
            let (r, e) = reserve_paid_request(
                st,
                svc,
                self.thread_id,
                provider,
                adv,
                model,
                prompt,
                history,
                purpose,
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
            max_transport_retries: 0,
            max_consecutive_tool_failures: 3,
        });

        for step in start_step..max_steps {
            if self.is_cancelled(stop_scope) {
                drop(AgentRunMachine::step(machine, RunEvent::CancelRequested));
                self.persist_reconciled_stop(history, None, step);
                return Err(cancelled());
            }
            machine = AgentRunMachine::step(machine, RunEvent::StartStep).0;
            if machine.phase.is_terminal() {
                break;
            }
            let Some(rem) = deadline.checked_duration_since(Instant::now()) else {
                self.persist_reconciled_stop(history, None, step);
                return Err(err_step_limit("helper_deadline"));
            };
            let next = step.saturating_add(1);
            let sb = (step, max_steps, rem);
            let (res, step_cost) = self
                .stream_one_step(&step_env, stop_scope, history, sb, total_cost)
                .await?;
            let is_stopped = res.cancelled || self.is_cancelled(stop_scope);
            let hop = StreamHopResult {
                assistant_node_id: Some(format!("{}:asst:{step}", stop_scope.scope)),
                pending_tool_calls: res.tool_calls.clone(),
                paused_turn: false,
                cancelled: is_stopped,
                cost_delta: step_cost,
                incomplete_reason: None,
                continuation_plan: None,
            };
            machine = AgentRunMachine::step(machine, RunEvent::StreamCompleted(hop)).0;
            if is_stopped {
                self.persist_reconciled_stop(history, None, next);
                return Err(cancelled());
            }
            if machine.phase.is_terminal() || res.tool_calls.is_empty() {
                let final_node = self.node(NodeRole::Assistant, res.full_text.clone(), None);
                self.persist_transcript_node(&final_node, next);
                return Ok(res.full_text);
            }
            self.record_assistant_tool_turn(history, &res, next);
            let (stopped, any_ok, all_failed) = self
                .append_tool_results(history, res.tool_calls, next, stop_scope)
                .await;
            let batch = ToolBatchResult {
                any_succeeded: any_ok,
                all_failed,
                cancelled: stopped || self.is_cancelled(stop_scope),
                waiting_for_user: false,
            };
            machine = AgentRunMachine::step(machine, RunEvent::ToolBatchCompleted(batch)).0;
            if stopped {
                self.persist_reconciled_stop(history, Some(""), next);
                return Err(cancelled());
            }
        }
        Err(err_step_limit("helper"))
    }

    fn record_assistant_tool_turn(
        &self,
        history: &mut Vec<NodeRecord>,
        res: &crate::providers::StreamOutcome,
        step_index: u32,
    ) {
        let mut meta = json!({ "tool_calls": &res.tool_calls });
        if !res.reasoning_blocks.is_empty()
            && let Some(obj) = meta.as_object_mut()
            && let Ok(blocks) = serde_json::to_value(&res.reasoning_blocks)
        {
            obj.insert("reasoning_blocks".to_owned(), blocks);
        }
        let asst_node = self.node(NodeRole::Assistant, res.full_text.clone(), Some(meta));
        self.persist_transcript_node(&asst_node, step_index);
        history.push(asst_node);
    }

    async fn append_tool_results(
        &self,
        history: &mut Vec<NodeRecord>,
        calls: Vec<StoredToolCall>,
        step_index: u32,
        stop_scope: &ChildStopScope<'_>,
    ) -> (bool, bool, bool) {
        let (mut any_ok, mut any_failed) = (false, false);
        for call in calls {
            if self.is_cancelled(stop_scope) {
                stop_scope.combined.store(true, Ordering::SeqCst);
                return (true, any_ok, any_failed && !any_ok);
            }
            journal_subagent_tool_start(self.storage, self.sub_run_id, step_index, &call);
            let (raw_text, is_error) =
                match self.execute_subagent_tool_call(&call, stop_scope).await {
                    Ok(out) => (out.output_text, !out.ok),
                    Err(err) => (format!("Error: {}", err.key.as_key()), true),
                };
            if is_error {
                any_failed = true;
            } else {
                any_ok = true;
            }
            journal_subagent_tool_finish(self.storage, self.sub_run_id, &call.call_id, is_error);
            let dir = &self.services.data_dir;
            let text = spill_off_worker(dir, self.thread_id, &call.call_id, &raw_text).await;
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
        (false, any_ok, any_failed && !any_ok)
    }
}
