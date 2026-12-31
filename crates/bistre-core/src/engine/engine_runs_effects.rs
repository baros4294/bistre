//! Effect adapter and async-offloaded persistence for [`super::engine_runs::DurableRun`].

use bistre_protocol::BistreResult;

use super::engine_runs::{DurableRun, PendingSteering};
use crate::engine::run_machine::{
    RunEffect, RunEvent, RunMachineState, ToolBatchResult,
    interpreter::{LiveRunStepper, RunEffectAdapter, persist_live_status, wait_persisted_backoff},
    transitions::record_step_advance_metadata,
};
use crate::events::{emit_logged, note_write};
use crate::provider_backoff::ProviderBackoff;
use crate::replay_policy::StoredToolCall;
use crate::{EngineEvent, Uuid, agent};

#[derive(serde::Serialize)]
struct LlmStepInput<'a> {
    model: &'a str,
    provider: &'a str,
}

impl DurableRun<'_> {
    pub(super) async fn sync_ui_step(&mut self, step_index: u32) {
        if step_index <= self.last_ui_step_index {
            return;
        }
        self.last_ui_step_index = step_index;
        self.reset_turn_wal();
        self.current_stream_node_id = Uuid::now_v7().to_string();
        let ev = EngineEvent::RunStarted {
            thread_id: self.thread_id.to_owned(),
            node_id: self.current_stream_node_id.clone(),
        };
        let events_tx = self.events_tx.clone();
        let thread_id = self.thread_id.to_owned();
        let res = crate::off_worker::off_worker(self.storage, move |st| {
            emit_logged(st, &events_tx, Some(thread_id), ev);
            Ok(())
        })
        .await;
        note_write("run_started_emit", res);
    }

    pub(super) async fn invoke_llm_effect(
        &mut self,
        state: &RunMachineState,
        request_id: String,
        step_index: u32,
    ) -> RunEvent {
        self.sync_ui_step(step_index).await;
        let mut step = match self.prepare_step().await {
            super::engine_runs::StepPrep::Ready(s) => s,
            super::engine_runs::StepPrep::Cancelled => return RunEvent::CancelRequested,
            super::engine_runs::StepPrep::Fatal(err, detail) => {
                return RunEvent::StepFailed {
                    error_key: err.key,
                    detail_code: detail.or(err.detail_code),
                };
            }
        };
        let input = match serde_json::to_string(&LlmStepInput {
            model: self.model,
            provider: &self.provider.id,
        }) {
            Ok(json) => json,
            Err(err) => {
                tracing::warn!(%err, "failed to serialize llm step input");
                "{}".to_owned()
            }
        };
        let run_id = self.run_id.to_owned();
        let step_seq = state.run_step_seq;
        let model = self.model.to_owned();
        let req_id = request_id.clone();
        let step_rec = note_write(
            "run_step_record",
            crate::off_worker::off_worker(self.storage, move |st| {
                st.record_run_step(
                    run_id,
                    step_seq,
                    crate::RunStepKind::LlmCall,
                    model,
                    crate::ToolRiskTier::Tier0ReadOnly,
                    req_id,
                    bistre_protocol::RunStepStatus::Running,
                    input,
                    "{}".to_owned(),
                    0,
                    None,
                )
            })
            .await,
        );
        let step_id = step_rec.as_ref().map(|s| s.id.as_str());
        let (outcome, ms) = self.stream_one_llm_call(&mut step, &request_id).await;
        match outcome {
            Ok(res) => {
                let ev = self.handle_stream_ok(state, &mut step, (&request_id, step_id, ms), res);
                self.services.host_actions.clear_run(self.run_id);
                ev
            }
            Err(err) => self.handle_stream_err(state, &mut step, (&request_id, step_id, ms), err),
        }
    }

    async fn execute_tool_batch_effect(
        &mut self,
        state: &mut RunMachineState,
        assistant_node_id: String,
        calls: Vec<StoredToolCall>,
    ) -> RunEvent {
        let (tool_catalog, estimated_input_tokens, ctx_window, hydrated_replay) =
            match self.pending_tool_ctx.take() {
                Some((catalog, est, win)) => (catalog, est, win, false),
                None => match self.prepare_hydrated_tool_catalog(state.step_index).await {
                    Ok((catalog, est, ctx_window)) => (catalog, est, ctx_window, true),
                    Err((err, detail)) => {
                        return RunEvent::StepFailed {
                            error_key: err.key,
                            detail_code: detail.or(err.detail_code),
                        };
                    }
                },
            };
        let initial_parent_id = if hydrated_replay {
            self.current_parent_id.as_str()
        } else {
            assistant_node_id.as_str()
        };
        let next_step = state.step_index.saturating_add(1);
        self.record_turn_meter(next_step, estimated_input_tokens, ctx_window, state);
        let mut run_step_seq = state.run_step_seq;
        let (batch, deferred_finalize) = {
            let stepper = LiveRunStepper::new(
                self.storage,
                self.events_tx,
                self.thread_id,
                self.run_id,
                state,
            );
            let helper_ctx = agent::spawn_subagent::HelperContext {
                provider: self.provider,
                keys: self.keys,
                model: self.model,
                cancel_flag: self.stop_signal,
                approval_stop_flag: self.stop_signal,
                run_policy: &self.run_policy,
                run_stepper: Some(&stepper),
            };
            let batch = crate::agent_tools::execute_tool_batch_from_parent(
                self.storage,
                self.services,
                self.events_tx,
                self.stop_signal,
                &tool_catalog,
                self.thread_id,
                self.run_id,
                (&assistant_node_id, initial_parent_id),
                &mut run_step_seq,
                &calls,
                &helper_ctx,
                &self.run_policy,
                None,
            )
            .await;
            (batch, stepper.take_deferred_finalize())
        };
        state.run_step_seq = run_step_seq;
        self.finish_tool_batch_persistence(deferred_finalize, &batch, next_step, state.total_cost)
            .await;
        self.current_parent_id = batch.last_node_id;
        RunEvent::ToolBatchCompleted(ToolBatchResult {
            any_succeeded: batch.any_succeeded,
            all_failed: batch.all_failed,
            cancelled: batch.cancelled,
            waiting_for_user: batch.waiting_for_user,
            steered: batch.steered,
        })
    }

    fn record_turn_meter(
        &self,
        next_step: u32,
        estimated_input_tokens: u64,
        ctx_window: Option<u64>,
        state: &RunMachineState,
    ) {
        let meter = crate::tool_batch::format_turn_meter(
            next_step,
            self.last_ctx_tokens.max(estimated_input_tokens),
            ctx_window,
            self.cum_in_tokens,
            self.cum_cached_tokens,
            self.cum_out_tokens,
            state.total_cost,
            !self.is_local && self.any_cost_known,
            self.run_started.elapsed().as_secs(),
        );
        crate::diag_log::record("debug", "turn_meter", &meter);
    }

    async fn finish_tool_batch_persistence(
        &mut self,
        deferred_finalize: Option<RunEffect>,
        batch: &crate::tool_batch::ToolBatchOutcome,
        next_step: u32,
        total_cost: bistre_protocol::MoneyMicros,
    ) {
        if let Some(RunEffect::FinalizeRun {
            final_status,
            error_key,
            step_index,
            total_cost,
        }) = deferred_finalize
        {
            self.finalize_from_machine(final_status, error_key, step_index, total_cost)
                .await;
        } else if batch.steered {
            self.pending_steering = Some(PendingSteering::ToolSteer);
        } else if !batch.cancelled && !batch.waiting_for_user {
            let run_id = self.run_id.to_owned();
            let res = crate::off_worker::off_worker(self.storage, move |st| {
                record_step_advance_metadata(st, &run_id, next_step, total_cost)
            })
            .await;
            note_write("agent_run_update", res);
        }
    }

    async fn resolve_steering_effect(&mut self, state: &mut RunMachineState) -> RunEvent {
        let Some(pending) = self.pending_steering.take() else {
            return RunEvent::steering(false, false, None);
        };
        match pending {
            PendingSteering::ToolSteer => self.resolve_tool_steer(state),
            PendingSteering::AfterReply {
                committed_assistant_id,
                goal_offered,
                abnormal_stop,
            } => {
                self.resolve_after_reply_steering(
                    state,
                    committed_assistant_id,
                    goal_offered,
                    abnormal_stop,
                )
                .await
            }
        }
    }

    async fn resolve_after_reply_steering(
        &mut self,
        state: &mut RunMachineState,
        committed_assistant_id: Option<String>,
        goal_offered: bool,
        abnormal_stop: bool,
    ) -> RunEvent {
        if self.persistent_mode {
            let events_tx = self.events_tx.clone();
            let thread_id = self.thread_id.to_owned();
            let mut persistent = self.persistent_mode;
            let res = crate::off_worker::off_worker(self.storage, move |st| {
                let still = crate::goal::reconcile_live_persistent_mode(
                    st,
                    &events_tx,
                    &thread_id,
                    &mut persistent,
                );
                Ok(still)
            })
            .await;
            if let Some(still) = note_write("reconcile_persistent_mode", res) {
                self.persistent_mode = still;
            }
        }
        let leaf = committed_assistant_id.unwrap_or_else(|| self.current_parent_id.clone());
        let mut step_idx = state.step_index;
        let total_cost = state.total_cost;
        let (next, wait_cancelled, waited_for_tasks) = {
            let stepper = LiveRunStepper::new(
                self.storage,
                self.events_tx,
                self.thread_id,
                self.run_id,
                state,
            );
            crate::reactive_wakeup::resolve_turn_continuation(
                self.storage,
                self.services,
                self.events_tx,
                self.stop_signal,
                self.thread_id,
                self.run_id,
                leaf,
                &mut step_idx,
                total_cost,
                &mut self.reactive_wakeups,
                goal_offered,
                abnormal_stop,
                self.persistent_mode,
                Some(&stepper),
            )
            .await
        };
        if wait_cancelled {
            return if waited_for_tasks {
                RunEvent::TasksWokeUp {
                    has_work: false,
                    cancelled: true,
                }
            } else {
                RunEvent::steering(false, true, None)
            };
        }
        let ev = self.apply_steering_event(next, state.step_index.saturating_add(1));
        if waited_for_tasks {
            match ev {
                RunEvent::SteeringResolved {
                    has_work,
                    cancelled,
                    failed_key,
                } => {
                    if let Some(key) = failed_key {
                        state.failed_key = Some(key);
                    }
                    RunEvent::TasksWokeUp {
                        has_work,
                        cancelled,
                    }
                }
                other => other,
            }
        } else {
            ev
        }
    }

    async fn persist_transition_status(
        &self,
        to: bistre_protocol::RunStatus,
        error_key: Option<String>,
    ) {
        let events_tx = self.events_tx.clone();
        let thread_id = self.thread_id.to_owned();
        let run_id = self.run_id.to_owned();
        let res = crate::off_worker::off_worker(self.storage, move |st| {
            let tx = Some((&events_tx, Some(thread_id.as_str())));
            persist_live_status(st, tx, &run_id, to, error_key);
            Ok(())
        })
        .await;
        note_write("persist_live_status", res);
    }
}

impl RunEffectAdapter for DurableRun<'_> {
    fn is_cancelled(&self) -> bool {
        self.stop_signal.is_stopped()
    }

    fn hydrated_backoff_wait_ms(&self, state: &RunMachineState) -> Option<u64> {
        let retry_after_ms = state.pending_backoff_until_ms?;
        let remaining = retry_after_ms.saturating_sub(self.services.now_unix_ms());
        Some(u64::try_from(remaining.max(0)).unwrap_or(0))
    }

    #[inline(never)]
    async fn handle_effect(
        &mut self,
        state: &mut RunMachineState,
        effect: RunEffect,
    ) -> BistreResult<Option<RunEvent>> {
        let fut: crate::BoxFuture<'_, BistreResult<Option<RunEvent>>> = match effect {
            RunEffect::TransitionStatus { to, error_key, .. } => Box::pin(async move {
                if !state.phase.is_terminal() {
                    self.persist_transition_status(to, error_key).await;
                }
                Ok(None)
            }),
            RunEffect::InvokeLlm {
                request_id,
                step_index,
                ..
            } => Box::pin(async move {
                Ok(Some(
                    self.invoke_llm_effect(state, request_id, step_index).await,
                ))
            }),
            RunEffect::ExecuteToolBatch {
                assistant_node_id,
                calls,
            } => Box::pin(async move {
                Ok(Some(
                    self.execute_tool_batch_effect(state, assistant_node_id, calls)
                        .await,
                ))
            }),
            RunEffect::WaitBackoff {
                wait_ms,
                retry_attempt,
            } => Box::pin(async move {
                let scope =
                    ProviderBackoff::scope_key(&self.provider.id, self.model, self.keys.primary());
                let err = self.pending_retry_err.take();
                let target = (self.thread_id, Some(self.run_id), scope.as_str(), true);
                let retry = (err.as_ref(), wait_ms, retry_attempt);
                let ev = wait_persisted_backoff(
                    self.storage,
                    self.services,
                    self.events_tx,
                    self.stop_signal,
                    target,
                    retry,
                )
                .await;
                Ok(Some(ev))
            }),
            RunEffect::EmitDiagnostic { key, detail_code } => Box::pin(async move {
                self.emit_diagnostic_logged_async(key, detail_code).await;
                Ok(None)
            }),
            RunEffect::ResolveSteering => {
                Box::pin(async move { Ok(Some(self.resolve_steering_effect(state).await)) })
            }
            RunEffect::FinalizeRun {
                final_status,
                error_key,
                step_index,
                total_cost,
            } => Box::pin(async move {
                self.finalize_from_machine(final_status, error_key, step_index, total_cost)
                    .await;
                Ok(None)
            }),
        };
        fut.await
    }
}
