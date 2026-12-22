//! Isolated subagent step loop with RAII registry cleanup, combined parent/child stop
//! cancellation, wall-clock deadline enforcement, mailbox draining, stop reconciliation,
//! approval-broker routing, and scheduler build environment propagation.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, EngineEvent, GenerationParams, MoneyMicros,
    NodeRecord, NodeRole,
};
use bistre_storage::{AgentRunUpdate, StorageHandle};
use serde_json::{Value, json};
use tokio::sync::broadcast;
use uuid::Uuid;

use crate::agent::delegate::{HelperConfig, HelperContext, HelperRunOutcome};
use crate::agent::subagent::tool_exec::{
    HelperReservationSettlement, execute_subagent_tool_call, settle_helper_reservation,
    stream_with_combined_cancel,
};
use crate::agent_tools::ActiveToolCatalog;
use crate::compaction::{compact_subagent_history_summary, format_subagent_task_prompt};
use crate::engine_runs::StreamServices;
use crate::events::{emit, note_write};
use crate::providers::StreamRequestOptions;
use crate::replay_policy::{ReplayContext, StoredToolCall, StoredToolResult};

const HELPER_WALL_CLOCK_DEADLINE: Duration = Duration::from_mins(10);
const MAX_MAILBOX_DRAIN_PER_STEP: usize = 8;

struct ChildStopScope<'a> {
    scope: &'a str,
    stop: &'a Arc<AtomicBool>,
    notify: &'a Arc<tokio::sync::Notify>,
}

fn cancelled() -> BistreError {
    BistreError::with_detail(DiagnosticKey::ProviderStreamInterrupted, "cancelled")
}

/// Runs a fresh subagent task from step 0.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable run context, catalog, and helper configuration."
)]
pub(crate) async fn run_helper_task(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    events_tx: &broadcast::Sender<EngineEvent>,
    ctx: &HelperContext<'_>,
    tools: &ActiveToolCatalog,
    thread_id: &str,
    run_id: &str,
    sub_run_id: Option<&str>,
    child_run_id: String,
    index: usize,
    cfg: HelperConfig,
    task: &str,
) -> HelperRunOutcome {
    let helper = Helper {
        storage,
        services,
        events_tx,
        ctx,
        tools,
        cfg,
        thread_id,
        run_id,
        sub_run_id,
        child_run_id,
        index,
    };
    let prompt = format_subagent_task_prompt(task, &helper.cfg.handoff_ledgers);
    let first = helper.node(NodeRole::User, prompt, None);
    helper.persist_transcript_node(&first, 0);
    helper.run_loop(vec![first], 0).await
}

/// Entry point used by `ControlCtx::continue_run` to resume a hydrated subagent history.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable run context, catalog, configuration, and hydrated transcript history."
)]
pub(crate) async fn run_helper_with_history(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    events_tx: &broadcast::Sender<EngineEvent>,
    ctx: &HelperContext<'_>,
    tools: &ActiveToolCatalog,
    thread_id: &str,
    run_id: &str,
    sub_run_id: Option<&str>,
    child_run_id: String,
    index: usize,
    cfg: HelperConfig,
    history: Vec<NodeRecord>,
    start_step: u32,
) -> HelperRunOutcome {
    Helper {
        storage,
        services,
        events_tx,
        ctx,
        tools,
        cfg,
        thread_id,
        run_id,
        sub_run_id,
        child_run_id,
        index,
    }
    .run_loop(history, start_step)
    .await
}

struct Helper<'a> {
    storage: &'a Arc<StorageHandle>,
    services: &'a StreamServices,
    events_tx: &'a broadcast::Sender<EngineEvent>,
    ctx: &'a HelperContext<'a>,
    tools: &'a ActiveToolCatalog,
    cfg: HelperConfig,
    thread_id: &'a str,
    run_id: &'a str,
    sub_run_id: Option<&'a str>,
    child_run_id: String,
    index: usize,
}

impl Helper<'_> {
    fn node(&self, role: NodeRole, content: String, meta: Option<Value>) -> NodeRecord {
        NodeRecord {
            id: Uuid::now_v7().to_string(),
            thread_id: self.thread_id.to_owned(),
            parent_id: None,
            role,
            content,
            provider_meta_json: meta.map(|m| m.to_string()),
            created_at_ms: crate::engine_runs::utc_now_unix_ms(),
        }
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

    fn reconcile_and_persist_stop(
        &self,
        history: &mut Vec<NodeRecord>,
        partial_tool_output: Option<&str>,
        step_index: u32,
    ) {
        let before_len = history.len();
        let before_last_meta = history.last().and_then(|n| n.provider_meta_json.clone());
        crate::agent::subagent::reconcile_stopped_transcript(history, partial_tool_output);
        if history.len() > before_len {
            if let Some(added) = history.get(before_len..) {
                for node in added {
                    self.persist_transcript_node(node, step_index);
                }
            }
        } else if let Some(sub_id) = self.sub_run_id
            && let Some(last) = history.last()
            && last.provider_meta_json != before_last_meta
        {
            note_write(
                "reconcile_stopped_meta",
                self.storage.update_last_subagent_transcript_meta(
                    sub_id.to_owned(),
                    last.provider_meta_json.clone(),
                ),
            );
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

    async fn run_loop(&self, mut history: Vec<NodeRecord>, start_step: u32) -> HelperRunOutcome {
        let child_scope = self.sub_run_id.unwrap_or(&self.child_run_id).to_owned();
        let (child_stop, child_stop_notify, _registry_guard) = self
            .services
            .subagent_registry
            .register_guarded(&child_scope);
        let stop_scope = ChildStopScope {
            scope: &child_scope,
            stop: &child_stop,
            notify: &child_stop_notify,
        };
        let mut total_cost = self.cfg.initial_cost;
        let result = self
            .run_steps_inner(&stop_scope, &mut history, start_step, &mut total_cost)
            .await;
        HelperRunOutcome {
            result,
            child_stopped: child_stop.load(Ordering::SeqCst),
            total_cost,
        }
    }

    #[expect(
        clippy::too_many_lines,
        reason = "Step loop coordinating mailbox drain, deadline, combined stream cancellation, and tool dispatch."
    )]
    async fn run_steps_inner(
        &self,
        stop_scope: &ChildStopScope<'_>,
        history: &mut Vec<NodeRecord>,
        start_step: u32,
        total_cost: &mut MoneyMicros,
    ) -> BistreResult<String> {
        let (child_scope, child_stop, child_stop_notify) =
            (stop_scope.scope, stop_scope.stop, stop_scope.notify);
        let (provider, model) = (self.ctx.provider, self.ctx.model);
        let adv = crate::provider_prefs::load_provider_advanced(self.storage, &provider.id);
        let overrides = crate::provider_prefs::load_provider_overrides(self.storage, &provider.id)?;
        let is_local = crate::net::is_loopback_url(&provider.base_url);
        let tools_wire = self.tools.wire_tools_for_dialect(provider.dialect);
        let tools_canonical = self.tools.canonical_json();
        let system_prompt = self.cfg.system_prompt.as_str();
        let max_steps = self.cfg.max_steps.max(start_step.saturating_add(1));
        let deadline = Instant::now() + self.cfg.deadline.unwrap_or(HELPER_WALL_CLOCK_DEADLINE);

        for step in start_step..max_steps {
            if self.ctx.cancel_flag.load(Ordering::SeqCst) || child_stop.load(Ordering::SeqCst) {
                self.reconcile_and_persist_stop(history, None, step);
                return Err(cancelled());
            }
            let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
                self.reconcile_and_persist_stop(history, None, step);
                return Err(BistreError::with_detail(
                    DiagnosticKey::RunStepLimitReached,
                    "helper_deadline",
                ));
            };
            self.drain_mailbox(history, step);
            if history.len() > 24 {
                let keep_tail = history.split_off(history.len().saturating_sub(10));
                let summary = compact_subagent_history_summary(history, &self.cfg.handoff_ledgers);
                *history = vec![self.node(NodeRole::User, summary, None)];
                history.extend(keep_tail);
            }
            if let Some(sub_id) = self.sub_run_id
                && let Some(run) = note_write(
                    "helper_step_progress",
                    self.storage.update_agent_run(
                        sub_id.to_owned(),
                        AgentRunUpdate {
                            step_index: Some(step.saturating_add(1)),
                            cost_micros: Some(*total_cost),
                            ..AgentRunUpdate::default()
                        },
                    ),
                )
            {
                emit(self.events_tx, EngineEvent::RunStateChanged { run });
            }
            let last = step + 1 == max_steps;
            let (reservation, estimated_input) = if is_local {
                (None, 0)
            } else {
                let (r, est) = crate::engine_runs::reserve_paid_request(
                    self.storage,
                    self.services,
                    self.thread_id,
                    provider,
                    &adv,
                    model,
                    crate::turn_context::PromptBudget::Prompt(system_prompt),
                    history,
                    bistre_protocol::SpendPurpose::Helper,
                )
                .await?;
                (Some(r), est)
            };
            let cache_seed = format!("{}:subagent:{child_scope}", self.thread_id);
            let replay_ctx = ReplayContext::new(
                provider.dialect,
                &provider.id,
                model,
                system_prompt,
                &tools_canonical,
                Some(&cache_seed),
            );
            if last {
                history.push(self.node(
                    NodeRole::User,
                    "Final step: do not call any more tools. Reply now with your concise factual summary naming exact file paths and line numbers.".to_owned(),
                    None,
                ));
            }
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
            let helper_gen = GenerationParams {
                reasoning_effort: bistre_protocol::ReasoningEffort::Low,
                ..GenerationParams::default()
            };
            let combined_cancel = Arc::new(AtomicBool::new(
                self.ctx.cancel_flag.load(Ordering::SeqCst) || child_stop.load(Ordering::SeqCst),
            ));
            let res = stream_with_combined_cancel(
                self.services,
                provider,
                self.ctx.keys,
                model,
                system_prompt,
                history,
                helper_gen,
                &options,
                self.ctx.cancel_flag,
                &combined_cancel,
                child_stop,
                child_stop_notify,
                remaining,
            )
            .await?;
            if let Some(r) = reservation {
                let cost = settle_helper_reservation(
                    r,
                    &HelperReservationSettlement {
                        services: self.services,
                        provider,
                        model,
                        helper_scope: child_scope,
                        adv: &adv,
                        res: &res,
                        estimated_input,
                        step,
                    },
                )?;
                *total_cost = total_cost.saturating_add(cost);
            }
            if res.cancelled
                || self.ctx.cancel_flag.load(Ordering::SeqCst)
                || child_stop.load(Ordering::SeqCst)
            {
                self.reconcile_and_persist_stop(history, None, step.saturating_add(1));
                return Err(cancelled());
            }
            if res.tool_calls.is_empty() {
                let final_node = self.node(NodeRole::Assistant, res.full_text.clone(), None);
                self.persist_transcript_node(&final_node, step.saturating_add(1));
                return Ok(res.full_text);
            }
            let calls = res.tool_calls.clone();
            let mut meta = json!({ "tool_calls": calls });
            if !res.reasoning_blocks.is_empty()
                && let Some(obj) = meta.as_object_mut()
                && let Ok(blocks) = serde_json::to_value(&res.reasoning_blocks)
            {
                obj.insert("reasoning_blocks".to_owned(), blocks);
            }
            let asst_node = self.node(NodeRole::Assistant, res.full_text, Some(meta));
            self.persist_transcript_node(&asst_node, step.saturating_add(1));
            history.push(asst_node);
            if self
                .append_tool_results(
                    history,
                    calls,
                    step.saturating_add(1),
                    &combined_cancel,
                    child_stop,
                )
                .await
            {
                self.reconcile_and_persist_stop(history, Some(""), step.saturating_add(1));
                return Err(cancelled());
            }
        }
        Err(BistreError::with_detail(
            DiagnosticKey::RunStepLimitReached,
            "helper",
        ))
    }

    async fn append_tool_results(
        &self,
        history: &mut Vec<NodeRecord>,
        calls: Vec<StoredToolCall>,
        step_index: u32,
        combined_cancel: &Arc<AtomicBool>,
        child_stop: &Arc<AtomicBool>,
    ) -> bool {
        for call in calls {
            if self.ctx.cancel_flag.load(Ordering::SeqCst) || child_stop.load(Ordering::SeqCst) {
                combined_cancel.store(true, Ordering::SeqCst);
                return true;
            }
            let output = execute_subagent_tool_call(
                self.storage,
                self.services,
                self.events_tx,
                self.tools,
                self.thread_id,
                self.sub_run_id,
                &self.child_run_id,
                self.index,
                self.cfg.build_env.as_ref(),
                &call.call_id,
                &call.name,
                &call.arguments_json,
                combined_cancel,
                child_stop,
            )
            .await;
            let (raw_text, is_error) = match output {
                Ok(out) => (out.output_text, !out.ok),
                Err(err) => (format!("Error: {}", err.key.as_key()), true),
            };
            let text = crate::tools::tool_spill::spill_off_worker(
                &self.services.data_dir,
                self.thread_id,
                &call.call_id,
                &raw_text,
            )
            .await;
            let result = StoredToolResult {
                call_id: call.call_id.clone(),
                name: call.name.clone(),
                is_error,
                media_attachments: Vec::new(),
            };
            let tool_node = self.node(NodeRole::Tool, text, Some(json!({ "tool_result": result })));
            self.persist_transcript_node(&tool_node, step_index);
            history.push(tool_node);
        }
        false
    }
}
