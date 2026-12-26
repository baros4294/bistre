//! Durable streaming run loop coordinator for `InProcessEngine`.

use std::{path::PathBuf, sync::Mutex, time::Instant};

use bistre_protocol::{BistreError, BistreResult, NodeRecord, lock_or_recover};
use bistre_storage::wal_maintenance::StreamingWalCheckpointer;

use crate::agent_tools::ActiveToolCatalog;
use crate::engine::run_machine::{
    RunEffect, RunEvent, RunKind, RunMachineConfig, RunMachineState, ToolBatchResult,
    interpreter::{
        LiveRunStepper, RunEffectAdapter, RunMachineHydration, persist_live_status,
        run_effect_loop, sleep_or_wake, wait_persisted_backoff,
    },
    transitions::record_step_advance_metadata,
};
use crate::events::{emit_logged, note_write};
use crate::provider_backoff::ProviderBackoff;
use crate::provider_prefs::{ProviderAdvancedPrefs, ProviderRequestOverrides};
use crate::providers::AtomicStopSignal;
use crate::replay_policy::{ReplayContext, StoredToolCall};
pub(crate) use crate::turn_context::{
    StreamServices, UNLIMITED_RUN_STEPS, UnpricedAllowances, load_turn_context,
    utc_day_start_unix_ms, utc_now_unix_ms, with_user_name,
};
use crate::wallet::SpendReservation;
use crate::{
    Arc, DiagnosticKey, EngineEvent, GenerationParams, KeyRing, ProviderProfile, StorageHandle,
    Uuid, agent, broadcast, providers, registry,
};
use bistre_protocol::run_machine::RunDisposition;

/// Maximum transport retries per step before abandoning retry backoff.
pub(super) const MAX_TRANSPORT_RETRIES: u32 = 6;

pub(super) struct TurnStepSnapshot {
    pub(super) prov_adv: ProviderAdvancedPrefs,
    pub(super) ctx_window: Option<u64>,
    pub(super) mode: bistre_protocol::ThreadMode,
    pub(super) policy_revision: u64,
    pub(super) overrides: ProviderRequestOverrides,
    pub(super) base_catalog: ActiveToolCatalog,
    pub(super) cached_tools_key: Vec<String>,
    pub(super) cached_tools_canonical: String,
}

pub(super) struct PreparedStep {
    pub(super) prov_adv: ProviderAdvancedPrefs,
    pub(super) prov_overrides: ProviderRequestOverrides,
    pub(super) ctx_window: Option<u64>,
    pub(super) effective_system_prompt: String,
    pub(super) history: Vec<NodeRecord>,
    pub(super) step_gen_params: GenerationParams,
    pub(super) tool_catalog: ActiveToolCatalog,
    pub(super) tools_wire: Vec<serde_json::Value>,
    pub(super) replay_ctx: ReplayContext,
    pub(super) store_enabled: bool,
    pub(super) chain: Option<crate::replay_policy::ChainPlan>,
    pub(super) estimated_input_tokens: u64,
    pub(super) reservation: Option<SpendReservation>,
    pub(super) surcharge_reservation: Option<SpendReservation>,
    pub(super) hop_is_continuation: bool,
}

pub(super) enum StepPrep {
    Ready(Box<PreparedStep>),
    Cancelled,
    Fatal(BistreError, Option<String>),
}

pub(super) enum PendingSteering {
    AfterReply {
        committed_assistant_id: Option<String>,
        goal_offered: bool,
        abnormal_stop: bool,
    },
    ToolSteer,
}

#[expect(
    clippy::struct_excessive_bools,
    reason = "Runtime adapter state flags owned by DurableRun."
)]
pub(super) struct DurableRun<'a> {
    pub(super) storage: &'a Arc<StorageHandle>,
    pub(super) services: &'a StreamServices,
    pub(super) events_tx: &'a broadcast::Sender<EngineEvent>,
    pub(super) stop_signal: &'a Arc<AtomicStopSignal>,
    pub(super) thread_id: &'a str,
    pub(super) run_id: &'a str,
    pub(super) provider: &'a ProviderProfile,
    pub(super) keys: &'a KeyRing,
    pub(super) model: &'a str,
    pub(super) system_prompt: &'a str,
    pub(super) gen_params: GenerationParams,
    pub(super) stateless_default: bool,
    pub(super) is_local: bool,
    pub(super) scope: registry::CatalogScope,
    pub(super) model_rates: Option<registry::ModelRates>,
    pub(super) media_out: registry::ModalitySet,
    pub(super) reads: Option<registry::ModalitySet>,
    pub(super) catalog_voice: Option<String>,
    pub(super) media_pick: crate::media_pick::MediaPick,
    pub(super) run_policy: agent::RunApprovalPolicy,
    pub(super) persistent_mode: bool,
    pub(super) run_started: Instant,
    pub(super) current_parent_id: String,
    pub(super) current_stream_node_id: String,
    pub(super) last_ui_step_index: u32,
    pub(super) cum_in_tokens: u64,
    pub(super) cum_cached_tokens: u64,
    pub(super) cum_out_tokens: u64,
    pub(super) last_ctx_tokens: u64,
    pub(super) any_cost_known: bool,
    pub(super) task_control_offered: bool,
    pub(super) prune_offered: bool,
    pub(super) retry_started: Option<Instant>,
    pub(super) pending_retry_err: Option<BistreError>,
    pub(super) reactive_wakeups: u32,
    pub(super) accumulated_res: Option<providers::StreamOutcome>,
    pub(super) manual_continue_source_id: Option<String>,
    pub(super) disable_chain_next_step: bool,
    pub(super) overflow_compacted_step: Option<u32>,
    pub(super) resume_paused: bool,
    pub(super) last_workspace_root: Option<PathBuf>,
    pub(super) frozen_prefix: super::prefix::FrozenPrefixState,
    pub(super) wal_ck: Mutex<StreamingWalCheckpointer>,
    pub(super) last_wal_backpressure_warn: Mutex<Option<Instant>>,
    pub(super) pending_tool_ctx: Option<(ActiveToolCatalog, u64, Option<u64>)>,
    pub(super) pending_steering: Option<PendingSteering>,
    pub(super) turn_snapshot: Option<TurnStepSnapshot>,
}

impl DurableRun<'_> {
    pub(super) fn reset_turn_wal(&self) {
        *lock_or_recover(&self.wal_ck, "wal_checkpointer") = StreamingWalCheckpointer::default();
    }

    fn sync_ui_step(&mut self, step_index: u32) {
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
        emit_logged(
            self.storage,
            self.events_tx,
            Some(self.thread_id.to_owned()),
            ev,
        );
    }

    pub(super) async fn wait_shared_provider_backoff(&self) -> bool {
        let scope = ProviderBackoff::scope_key(&self.provider.id, self.model, self.keys.primary());
        match self
            .services
            .provider_backoff
            .remaining(&scope, Instant::now())
        {
            Some(wait) => !sleep_or_wake(self.services, self.stop_signal, &scope, wait).await,
            None => true,
        }
    }

    async fn invoke_llm_effect(
        &mut self,
        state: &RunMachineState,
        request_id: String,
        step_index: u32,
    ) -> RunEvent {
        self.sync_ui_step(step_index);
        let mut step = match self.prepare_step().await {
            StepPrep::Ready(s) => s,
            StepPrep::Cancelled => return RunEvent::CancelRequested,
            StepPrep::Fatal(err, detail) => {
                return RunEvent::StepFailed {
                    error_key: err.key,
                    detail_code: detail.or(err.detail_code),
                };
            }
        };
        let input =
            serde_json::json!({ "model": self.model, "provider": self.provider.id }).to_string();
        let step_rec = note_write(
            "run_step_record",
            self.storage.record_run_step(
                self.run_id.to_owned(),
                state.run_step_seq,
                crate::RunStepKind::LlmCall,
                self.model.to_owned(),
                crate::ToolRiskTier::Tier0ReadOnly,
                request_id.clone(),
                "running".to_owned(),
                input,
                "{}".to_owned(),
                0,
                None,
            ),
        );
        let step_id = step_rec.as_ref().map(|s| s.id.as_str());
        let (outcome, ms) = self.stream_one_llm_call(&mut step, &request_id).await;
        match outcome {
            Ok(res) => self.handle_stream_ok(state, &mut step, (&request_id, step_id, ms), res),
            Err(err) => self.handle_stream_err(state, &mut step, (&request_id, step_id, ms), err),
        }
    }

    async fn execute_tool_batch_effect(
        &mut self,
        state: &mut RunMachineState,
        assistant_node_id: String,
        calls: Vec<StoredToolCall>,
    ) -> RunEvent {
        let Some((tool_catalog, estimated_input_tokens, ctx_window)) = self.pending_tool_ctx.take()
        else {
            return RunEvent::StepFailed {
                error_key: DiagnosticKey::InternalError,
                detail_code: Some("missing_tool_catalog".to_owned()),
            };
        };
        let next_step = state.step_index.saturating_add(1);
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
            let batch = crate::agent_tools::execute_tool_batch(
                self.storage,
                self.services,
                self.events_tx,
                self.stop_signal,
                &tool_catalog,
                self.thread_id,
                self.run_id,
                &assistant_node_id,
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
        self.current_parent_id = batch.last_node_id;
        if let Some(RunEffect::FinalizeRun {
            final_status,
            error_key,
            step_index,
            total_cost,
        }) = deferred_finalize
        {
            self.finalize_from_machine(final_status, error_key, step_index, total_cost);
        } else if batch.steered {
            self.pending_steering = Some(PendingSteering::ToolSteer);
        } else if !batch.cancelled && !batch.waiting_for_user {
            let r = record_step_advance_metadata(
                self.storage,
                self.run_id,
                next_step,
                state.total_cost,
            );
            note_write("agent_run_update", r);
        }
        RunEvent::ToolBatchCompleted(ToolBatchResult {
            any_succeeded: batch.any_succeeded,
            all_failed: batch.all_failed,
            cancelled: batch.cancelled,
            waiting_for_user: batch.waiting_for_user,
            steered: batch.steered,
        })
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
                let _still = crate::goal::reconcile_live_persistent_mode(
                    self.storage,
                    self.events_tx,
                    self.thread_id,
                    &mut self.persistent_mode,
                );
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
        }
    }

    async fn run_or_media(mut self, initial_state: RunMachineState) -> (String, bool, bool) {
        if let Some(rates) = self.model_rates.clone()
            && let Some(route) =
                crate::media_gen::MediaRoute::of(self.provider.dialect, Some(&rates))
        {
            let turn = crate::media_gen::MediaTurn {
                storage: self.storage,
                services: self.services,
                events_tx: self.events_tx,
                cancel_flag: self.stop_signal,
                thread_id: self.thread_id,
                run_id: self.run_id,
                parent_id: &self.current_parent_id,
                provider: self.provider,
                keys: self.keys,
                model: self.model,
                rates,
            };
            let (cancelled, failed_key, cost) = crate::media_gen::run(&turn, route).await;
            let disp = RunDisposition::classify(cancelled, failed_key, None);
            let (st, tx, tid, rid) = (self.storage, self.events_tx, self.thread_id, self.run_id);
            let suspend_paused = self.stop_signal.is_suspend_paused();
            if !(suspend_paused && disp.run_status() != bistre_protocol::RunStatus::Completed) {
                crate::turn_context::finish_run(
                    st,
                    tx,
                    tid,
                    rid,
                    disp.run_status(),
                    disp.error_key(),
                    0,
                    cost,
                );
            }
            if suspend_paused {
                return (self.current_stream_node_id, false, false);
            }
            return (self.current_stream_node_id, cancelled, disp.is_failed());
        }
        let s = match Box::pin(run_effect_loop(initial_state, &mut self)).await {
            Ok(state) => state,
            Err(err) => {
                let run_id = self.run_id;
                tracing::error!(run_id, key = err.key.as_key(), "run interpreter error");
                self.emit_diagnostic_logged(err.key, err.detail_code);
                return (self.current_stream_node_id, false, true);
            }
        };
        let (c, f, r) = (s.cancelled, s.failed_key, s.incomplete_reason);
        let disp = RunDisposition::classify(c, f, r);
        if self.stop_signal.is_suspend_paused() {
            return (self.current_stream_node_id, false, false);
        }
        (self.current_stream_node_id, c, disp.is_failed())
    }
}

impl RunEffectAdapter for DurableRun<'_> {
    fn is_cancelled(&self) -> bool {
        self.stop_signal.is_stopped()
    }

    async fn handle_effect(
        &mut self,
        state: &mut RunMachineState,
        effect: RunEffect,
    ) -> BistreResult<Option<RunEvent>> {
        match effect {
            RunEffect::TransitionStatus { to, error_key, .. } => {
                if !state.phase.is_terminal() {
                    let tx = Some((self.events_tx, Some(self.thread_id)));
                    persist_live_status(self.storage, tx, self.run_id, to, error_key);
                }
                Ok(None)
            }
            RunEffect::InvokeLlm {
                request_id,
                step_index,
                ..
            } => Ok(Some(
                self.invoke_llm_effect(state, request_id, step_index).await,
            )),
            RunEffect::ExecuteToolBatch {
                assistant_node_id,
                calls,
            } => Ok(Some(
                self.execute_tool_batch_effect(state, assistant_node_id, calls)
                    .await,
            )),
            RunEffect::WaitBackoff {
                wait_ms,
                retry_attempt,
            } => {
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
            }
            RunEffect::EmitDiagnostic { key, detail_code } => {
                self.emit_diagnostic_logged(key, detail_code);
                Ok(None)
            }
            RunEffect::ResolveSteering => Ok(Some(self.resolve_steering_effect(state).await)),
            RunEffect::FinalizeRun {
                final_status,
                error_key,
                step_index,
                total_cost,
            } => {
                self.finalize_from_machine(final_status, error_key, step_index, total_cost);
                Ok(None)
            }
        }
    }
}

#[expect(
    clippy::too_many_arguments,
    reason = "Entrypoint constructing DurableRun from engine spawn state."
)]
pub(crate) async fn execute_durable_stream_loop(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    events_tx: &broadcast::Sender<EngineEvent>,
    stop_signal: &Arc<AtomicStopSignal>,
    thread_id: &str,
    run_id: &str,
    current_parent_id: String,
    current_stream_node_id: String,
    provider: &ProviderProfile,
    keys: &KeyRing,
    model: &str,
    system_prompt: &str,
    gen_params: GenerationParams,
    stateless_default: bool,
    max_steps: u32,
    hydration: RunMachineHydration,
) -> (String, bool, bool) {
    let initial_adv = crate::provider_prefs::load_provider_advanced(storage, &provider.id);
    let wired = initial_adv.speaking(provider);
    let scope = registry::CatalogScope::of(&wired);
    let model_rates =
        initial_adv.resolve_rates(model, services.pricing.rates_for(&scope, model).await);
    let wired = crate::media_gen::chat_wire_for(wired, model_rates.as_ref());
    let mut initial_state = RunMachineState::new(RunMachineConfig {
        run_id: run_id.to_owned(),
        thread_id: thread_id.to_owned(),
        kind: RunKind::Primary,
        max_steps,
        max_transport_retries: MAX_TRANSPORT_RETRIES,
        max_consecutive_tool_failures: crate::agent_tools::MAX_CONSECUTIVE_TOOL_FAILURES,
    });
    initial_state.step_index = hydration.step_index;
    initial_state.run_step_seq = hydration.run_step_seq;
    initial_state.total_cost = hydration.total_cost;
    let media_out = initial_adv
        .output_modalities(model, model_rates.clone())
        .unwrap_or_default();
    let snap = services.pricing.snapshot();
    let run = DurableRun {
        storage,
        services,
        events_tx,
        stop_signal,
        thread_id,
        run_id,
        provider: &wired,
        keys,
        model,
        system_prompt,
        gen_params,
        stateless_default,
        is_local: crate::net::is_loopback_url(&provider.base_url),
        scope,
        media_out,
        reads: model_rates.as_ref().and_then(|r| r.input_modalities),
        model_rates,
        catalog_voice: snap.voice(model).map(ToOwned::to_owned),
        media_pick: crate::media_gen::load_media_pick(storage),
        run_policy: agent::RunApprovalPolicy::load(storage, run_id),
        persistent_mode: crate::goal::is_persistent_mode(storage, thread_id),
        run_started: Instant::now(),
        current_parent_id,
        current_stream_node_id,
        last_ui_step_index: hydration.step_index,
        cum_in_tokens: 0,
        cum_cached_tokens: 0,
        cum_out_tokens: 0,
        last_ctx_tokens: 0,
        any_cost_known: false,
        task_control_offered: false,
        prune_offered: false,
        retry_started: None,
        pending_retry_err: None,
        reactive_wakeups: 0,
        accumulated_res: None,
        manual_continue_source_id: None,
        disable_chain_next_step: false,
        overflow_compacted_step: None,
        resume_paused: false,
        last_workspace_root: None,
        frozen_prefix: super::prefix::FrozenPrefixState::default(),
        wal_ck: Mutex::new(StreamingWalCheckpointer::default()),
        last_wal_backpressure_warn: Mutex::new(None),
        pending_tool_ctx: None,
        pending_steering: None,
        turn_snapshot: None,
    };
    run.run_or_media(initial_state).await
}
