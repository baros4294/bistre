//! Deterministic async driver executing [`AgentRunMachine`] against a [`StorageHandle`] and
//! injected [`Clock`], [`IdGen`], [`LlmTransport`], and [`ToolRuntime`] ports.

use std::sync::Arc;

use bistre_protocol::{
    BistreResult, DiagnosticKey, EngineEvent, NodeRecord, NodeRole, RunStatus, RunStepKind,
    ToolRiskTier,
};
use bistre_storage::{AgentRunUpdate, StorageHandle, ToolIntentState, ToolStepSettlement};
use serde_json::json;
use tokio::sync::broadcast;

use bistre_core::run_machine::continuation::{
    ContinuationDispatch, materialize_continuation_dispatch, plan_hop_continuation,
};
use bistre_core::run_machine::transitions::{
    apply_run_metadata_update, transition_agent_run_emitting,
};
use bistre_core::run_machine::{
    AgentRunMachine, ContinuationInputs, ContinuationTier, MAX_AUTO_CONTINUATIONS,
    PostDispatchCommit, RunEffect, RunEvent, RunMachineConfig, RunPhase, StoredToolCall,
    StreamHopResult, StreamOutcome, ToolBatchResult, ToolPreDispatchInput, TurnOriginMeta,
    begin_tool_pre_dispatch, classify_incomplete, finish_tool_post_dispatch, record_hop_segment,
};

use super::driver_types::{DriverLoopState, tier_label};
pub(crate) use super::driver_types::{KernelContinuationConfig, KernelRunReport};
use super::ports::{Clock, IdGen, LlmStepRequest, LlmTransport, ToolRuntime};

/// Deterministic kernel driver parameterized by injected runtime ports.
pub(crate) struct KernelDriver<C, I, L, T> {
    pub storage: Arc<StorageHandle>,
    pub events_tx: broadcast::Sender<EngineEvent>,
    pub clock: C,
    pub id_gen: I,
    pub llm: L,
    pub tools: T,
    pub continuation_cfg: KernelContinuationConfig,
}

impl<C, I, L, T> std::fmt::Debug for KernelDriver<C, I, L, T> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("KernelDriver")
            .field("continuation_cfg", &self.continuation_cfg)
            .finish_non_exhaustive()
    }
}

impl<C: Clock, I: IdGen, L: LlmTransport, T: ToolRuntime> KernelDriver<C, I, L, T> {
    /// Drives a run from initial `Preparing` state to terminal completion using only
    /// [`AgentRunMachine::step`] and the injected ports.
    pub(crate) async fn run(
        &self,
        config: RunMachineConfig,
        initial_parent_id: String,
    ) -> BistreResult<KernelRunReport> {
        let mut st = DriverLoopState::new(config, initial_parent_id);
        st.record_trace();
        while !st.machine.phase.is_terminal() {
            let event = match st.machine.phase {
                RunPhase::Preparing => RunEvent::StartStep,
                RunPhase::Finalizing => RunEvent::FinalizeCompleted,
                _ => break,
            };
            let (next_state, effects) = AgentRunMachine::step(st.machine, event);
            st.machine = next_state;
            st.record_trace();
            self.execute_effects(&mut st, effects).await?;
        }
        Ok(st.into_report())
    }

    async fn execute_effects(
        &self,
        st: &mut DriverLoopState,
        effects: Vec<RunEffect>,
    ) -> BistreResult<()> {
        for effect in effects {
            match effect {
                RunEffect::TransitionStatus { to, error_key, .. } => {
                    self.apply_status(st, to, error_key)?;
                }
                RunEffect::InvokeLlm {
                    request_id,
                    idempotency_key,
                    step_index,
                    continuation,
                } => {
                    self.execute_llm_effect(
                        st,
                        request_id,
                        idempotency_key,
                        step_index,
                        continuation,
                    )
                    .await?;
                }
                RunEffect::ExecuteToolBatch {
                    assistant_node_id,
                    calls,
                } => {
                    self.execute_tools_effect(st, &assistant_node_id, &calls)
                        .await?;
                }
                RunEffect::WaitBackoff { .. } => {
                    let (next, follow_effects) =
                        AgentRunMachine::step(st.machine.clone(), RunEvent::BackoffElapsed);
                    st.machine = next;
                    st.record_trace();
                    Box::pin(self.execute_effects(st, follow_effects)).await?;
                }
                RunEffect::EmitDiagnostic { key, detail_code } => {
                    if let Err(err) = self
                        .events_tx
                        .send(EngineEvent::DiagnosticRaised { key, detail_code })
                    {
                        tracing::debug!(%err, "no diagnostic event subscribers");
                    }
                }
                RunEffect::ResolveSteering => {
                    let (next, follow_effects) = AgentRunMachine::step(
                        st.machine.clone(),
                        RunEvent::SteeringResolved {
                            has_work: false,
                            cancelled: false,
                            failed_key: None,
                        },
                    );
                    st.machine = next;
                    st.record_trace();
                    Box::pin(self.execute_effects(st, follow_effects)).await?;
                }
                RunEffect::FinalizeRun {
                    final_status,
                    error_key,
                    step_index,
                    total_cost,
                } => {
                    let _updated = transition_agent_run_emitting(
                        &self.storage,
                        &self.events_tx,
                        Some(st.machine.config.thread_id.clone()),
                        &st.machine.config.run_id,
                        AgentRunUpdate {
                            status: Some(final_status),
                            step_index: Some(step_index),
                            cost_micros: Some(total_cost),
                            error_key: Some(error_key),
                            ..AgentRunUpdate::default()
                        },
                        true,
                    )?;
                }
            }
        }
        Ok(())
    }

    fn apply_status(
        &self,
        st: &DriverLoopState,
        to: RunStatus,
        error_key: Option<String>,
    ) -> BistreResult<()> {
        if st.machine.phase.is_terminal() {
            return Ok(());
        }
        let _updated = transition_agent_run_emitting(
            &self.storage,
            &self.events_tx,
            Some(st.machine.config.thread_id.clone()),
            &st.machine.config.run_id,
            AgentRunUpdate {
                status: Some(to),
                error_key: error_key.map(Some),
                ..AgentRunUpdate::default()
            },
            true,
        )?;
        Ok(())
    }

    async fn execute_llm_effect(
        &self,
        st: &mut DriverLoopState,
        request_id: String,
        idempotency_key: String,
        _step_index: u32,
        continuation: Option<bistre_core::run_machine::ContinuationPlan>,
    ) -> BistreResult<()> {
        st.request_ids.push(request_id.clone());
        let step_rec = self.storage.record_run_step(
            st.machine.config.run_id.clone(),
            st.machine.run_step_seq,
            RunStepKind::LlmCall,
            self.continuation_cfg.model_id.clone(),
            ToolRiskTier::Tier0ReadOnly,
            idempotency_key,
            "running".to_owned(),
            json!({ "request_id": request_id }).to_string(),
            "{}".to_owned(),
            0,
            None,
        )?;
        let mut history = self.storage.list_nodes(&st.machine.config.thread_id)?;
        let origin = self.turn_origin();
        if let (Some(plan), Some(acc)) = (continuation.as_ref(), st.accumulated.as_ref()) {
            let dispatch = materialize_continuation_dispatch(
                &mut history,
                &st.machine.config.thread_id,
                acc,
                plan,
                &origin,
                self.clock.now_unix_ms(),
            );
            if dispatch == ContinuationDispatch::Tier1DCleanRetry {
                st.accumulated = None;
            }
        }
        let req = LlmStepRequest {
            continuation: continuation.clone(),
        };
        let outcome = self.llm.stream_step(&req).await;
        match outcome {
            Ok(res) => {
                self.handle_llm_ok(st, &step_rec.id, res, continuation.as_ref())
                    .await
            }
            Err(err) => {
                self.storage.complete_run_step(
                    step_rec.id,
                    "retrying".to_owned(),
                    json!({ "error": err.key.as_key() }).to_string(),
                    0,
                )?;
                let retryable = match err.key {
                    DiagnosticKey::ProviderRateLimited
                    | DiagnosticKey::ProviderStreamInterrupted => true,
                    DiagnosticKey::ProviderRequestFailed => {
                        err.detail_code.as_deref().is_some_and(|d| {
                            d == "connect"
                                || d.contains("transient")
                                || d.starts_with("http_5")
                                || d.starts_with("http_408")
                                || d.starts_with("http_409")
                                || d.starts_with("http_425")
                        })
                    }
                    _ => false,
                };
                let (next, follow) = AgentRunMachine::step(
                    st.machine.clone(),
                    RunEvent::StreamFailed {
                        error_key: err.key,
                        detail_code: err.detail_code,
                        retryable,
                        backoff_ms: retryable.then_some(10),
                    },
                );
                st.machine = next;
                st.record_trace();
                Box::pin(self.execute_effects(st, follow)).await
            }
        }
    }

    async fn handle_llm_ok(
        &self,
        st: &mut DriverLoopState,
        step_rec_id: &str,
        res: StreamOutcome,
        active_plan: Option<&bistre_core::run_machine::ContinuationPlan>,
    ) -> BistreResult<()> {
        self.storage.complete_run_step(
            step_rec_id.to_owned(),
            "completed".to_owned(),
            json!({ "output_tokens": res.usage.output_tokens }).to_string(),
            0,
        )?;
        let cost_delta = res.usage.estimated_cost_micros;
        let combined = record_hop_segment(
            &mut st.accumulated,
            res,
            self.turn_origin(),
            self.continuation_cfg.store_enabled,
            active_plan,
            self.clock.now_unix_ms(),
        );
        let step_incomplete = classify_incomplete(&combined);
        let next_plan = if let Some(reason) = step_incomplete
            && self.continuation_cfg.persistent_mode
            && !combined.cancelled
        {
            st.continuation_plan_calls = st.continuation_plan_calls.saturating_add(1);
            let plan = plan_hop_continuation(&ContinuationInputs {
                dialect: self.continuation_cfg.dialect,
                is_openrouter: false,
                store_enabled: self.continuation_cfg.store_enabled,
                background_long_decode: self.continuation_cfg.background_long_decode,
                acc: &combined,
                reason,
                auto_continue_count: st.machine.auto_continue_count,
                max_auto_continuations: MAX_AUTO_CONTINUATIONS,
                short_retry_count: st.machine.short_retry_count,
                remaining_context_tokens: Some(32_000),
                can_use_server_chain: self.continuation_cfg.use_stateful_chaining,
                server_id: combined.provider_response_id.as_deref(),
            });
            st.continuation_tiers
                .push(tier_label(&plan.tier).to_owned());
            if plan.tier == ContinuationTier::Stop {
                None
            } else {
                st.accumulated = Some(combined.clone());
                Some(plan)
            }
        } else {
            None
        };
        let assistant_node_id = if next_plan.is_none() {
            let node = self.commit_assistant_node(st, &combined)?;
            st.final_assistant_text = combined.full_text.clone();
            Some(node.id)
        } else {
            None
        };
        let hop = StreamHopResult {
            assistant_node_id,
            pending_tool_calls: if next_plan.is_none() {
                combined.tool_calls
            } else {
                Vec::new()
            },
            paused_turn: false,
            cancelled: combined.cancelled,
            cost_delta,
            incomplete_reason: step_incomplete,
            continuation_plan: next_plan,
            check_steering: false,
        };
        let (next, follow) =
            AgentRunMachine::step(st.machine.clone(), RunEvent::StreamCompleted(hop));
        st.machine = next;
        st.record_trace();
        Box::pin(self.execute_effects(st, follow)).await
    }

    async fn execute_tools_effect(
        &self,
        st: &mut DriverLoopState,
        assistant_node_id: &str,
        calls: &[StoredToolCall],
    ) -> BistreResult<()> {
        let mut parent_id = assistant_node_id.to_owned();
        let mut any_succeeded = false;
        let mut all_failed = !calls.is_empty();
        for call in calls {
            let (next_parent, ok) = self.execute_single_tool(st, &parent_id, call).await?;
            parent_id = next_parent;
            if ok {
                any_succeeded = true;
                all_failed = false;
            }
        }
        st.parent_id = parent_id;
        let _updated = apply_run_metadata_update(
            &self.storage,
            &st.machine.config.run_id,
            AgentRunUpdate {
                step_index: Some(st.machine.step_index.saturating_add(1)),
                cost_micros: Some(st.machine.total_cost),
                ..AgentRunUpdate::default()
            },
        )?;
        let (next, follow) = AgentRunMachine::step(
            st.machine.clone(),
            RunEvent::ToolBatchCompleted(ToolBatchResult {
                any_succeeded,
                all_failed,
                cancelled: false,
                waiting_for_user: false,
                steered: false,
            }),
        );
        st.machine = next;
        st.record_trace();
        Box::pin(self.execute_effects(st, follow)).await
    }

    async fn execute_single_tool(
        &self,
        st: &mut DriverLoopState,
        parent_id: &str,
        call: &StoredToolCall,
    ) -> BistreResult<(String, bool)> {
        st.machine.run_step_seq = st.machine.run_step_seq.saturating_add(1);
        let risk = bistre_core::classify_tool_risk(&call.name, &json!({}));
        let pre = begin_tool_pre_dispatch(
            &self.storage,
            &ToolPreDispatchInput {
                run_id: &st.machine.config.run_id,
                step_index: st.machine.run_step_seq,
                call_id: &call.call_id,
                tool_name: &call.name,
                risk_tier: risk,
                arguments_json: &call.arguments_json,
                now_ms: self.clock.now_unix_ms(),
            },
        )?;
        let out = self
            .tools
            .execute_tool(
                &st.machine.config.run_id,
                &st.machine.config.thread_id,
                call,
            )
            .await;
        let (output_text, ok, intent_state, status) = match out {
            Ok(res) if res.ok => (
                res.output_text,
                true,
                ToolIntentState::Completed,
                "completed",
            ),
            Ok(res) => (res.output_text, false, ToolIntentState::Failed, "failed"),
            Err(err) => (
                format!("Tool `{}` failed: {err}", call.name),
                false,
                ToolIntentState::Failed,
                "failed",
            ),
        };
        st.tool_outputs.push(output_text.clone());
        let step = pre.step_id.map_or(ToolStepSettlement::Skip, |step_id| {
            ToolStepSettlement::UpdateExisting {
                step_id,
                status: status.to_owned(),
                output_json: json!({ "ok": ok }).to_string(),
                duration_ms: 0,
            }
        });
        let next_parent = finish_tool_post_dispatch(
            &self.storage,
            &self.events_tx,
            PostDispatchCommit {
                thread_id: &st.machine.config.thread_id,
                run_id: &st.machine.config.run_id,
                parent_id,
                call,
                risk_tier: risk,
                intent_state: Some(intent_state),
                step,
                output_text: &output_text,
                is_error: !ok,
                media_attachments: Vec::new(),
                diff_text: None,
                checkpoint_id: None,
                duration_ms: 0,
            },
        );
        Ok((next_parent, ok))
    }

    fn commit_assistant_node(
        &self,
        st: &mut DriverLoopState,
        outcome: &StreamOutcome,
    ) -> BistreResult<NodeRecord> {
        let _node_seq_id = self.id_gen.next_id();
        let meta = if outcome.tool_calls.is_empty() {
            None
        } else {
            Some(json!({ "tool_calls": outcome.tool_calls }).to_string())
        };
        let node = self.storage.append_node(
            st.machine.config.thread_id.clone(),
            Some(st.parent_id.clone()),
            NodeRole::Assistant,
            outcome.full_text.clone(),
            meta,
        )?;
        st.parent_id.clone_from(&node.id);
        Ok(node)
    }

    fn turn_origin(&self) -> TurnOriginMeta {
        TurnOriginMeta {
            dialect: self.continuation_cfg.dialect,
            provider_id: self.continuation_cfg.provider_id.clone(),
            model_id: self.continuation_cfg.model_id.clone(),
            system_hash: "eval-sys".to_owned(),
            tools_hash: "eval-tools".to_owned(),
        }
    }
}
