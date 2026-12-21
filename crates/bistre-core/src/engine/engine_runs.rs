//! Durable streaming run loop coordinator for `InProcessEngine`.

use std::collections::VecDeque;
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::Instant;

use bistre_protocol::{BistreError, NodeRecord, ThreadMode, lock_or_recover};
use bistre_storage::wal_maintenance::StreamingWalCheckpointer;

use crate::agent_tools::ActiveToolCatalog;
use crate::continuation::{ContinuationSeed, IncompleteReason, RunDisposition};
use crate::engine::continuation_plan::{ContinuationPlan, stream_outcome_from_seed};
use crate::events::{emit, emit_logged, note_write};
use crate::provider_prefs::{ProviderAdvancedPrefs, ProviderRequestOverrides};
use crate::replay_policy::{ReplayContext, StoredToolCall, TurnOriginMeta};
use crate::turn_context::{Steering, finish_run};
pub(crate) use crate::turn_context::{
    StreamServices, UNLIMITED_RUN_STEPS, UnpricedAllowances, load_turn_context,
    reserve_paid_request, utc_day_start_unix_ms, utc_now_unix_ms, with_user_name,
};
use crate::wallet::SpendReservation;
use crate::{
    AgentRunUpdate, Arc, AtomicBool, DiagnosticKey, EngineEvent, GenerationParams, KeyRing,
    MoneyMicros, Ordering, ProviderProfile, StorageHandle, Uuid, agent, broadcast, providers,
    registry,
};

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
    pub(super) extra_reservations: Vec<SpendReservation>,
    pub(super) active_continuation_plan: Option<ContinuationPlan>,
    pub(super) hop_is_continuation: bool,
}

pub(super) enum StepPrep {
    Ready(Box<PreparedStep>),
    RetryLoop,
    Stop,
}

pub(super) enum StreamOkOutcome {
    ContinueLoop,
    Done {
        committed_assistant_id: Option<String>,
        pending_tool_calls: Vec<StoredToolCall>,
        paused_turn: bool,
        abnormal_stop: bool,
    },
}

pub(super) enum StreamErrOutcome {
    RetryLoop,
    Stop,
}

#[expect(
    clippy::struct_excessive_bools,
    reason = "Internal run loop state flags owned exclusively by DurableRun."
)]
pub(super) struct DurableRun<'a> {
    pub(super) storage: &'a Arc<StorageHandle>,
    pub(super) services: &'a StreamServices,
    pub(super) events_tx: &'a broadcast::Sender<EngineEvent>,
    pub(super) cancel_flag: &'a Arc<AtomicBool>,
    pub(super) thread_id: &'a str,
    pub(super) run_id: &'a str,
    pub(super) provider: &'a ProviderProfile,
    pub(super) keys: &'a KeyRing,
    pub(super) model: &'a str,
    pub(super) system_prompt: &'a str,
    pub(super) gen_params: GenerationParams,
    pub(super) stateless_default: bool,
    pub(super) max_steps: u32,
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
    pub(super) step_index: u32,
    pub(super) run_step_seq: u32,
    pub(super) total_cost: MoneyMicros,
    pub(super) cum_in_tokens: u64,
    pub(super) cum_cached_tokens: u64,
    pub(super) cum_out_tokens: u64,
    pub(super) last_ctx_tokens: u64,
    pub(super) any_cost_known: bool,
    pub(super) task_control_offered: bool,
    pub(super) prune_offered: bool,
    pub(super) cancelled: bool,
    pub(super) failed_key: Option<String>,
    pub(super) retry_attempt: u32,
    pub(super) retry_started: Option<Instant>,
    pub(super) compaction_count: u8,
    pub(super) last_compaction_step: Option<u32>,
    pub(super) consecutive_tool_failures: u32,
    pub(super) reactive_wakeups: u32,
    pub(super) auto_continue_count: u32,
    pub(super) short_retry_count: u32,
    pub(super) accumulated_res: Option<providers::StreamOutcome>,
    pub(super) incomplete_reason: Option<IncompleteReason>,
    pub(super) manual_continue_source_id: Option<String>,
    pub(super) disable_chain_next_step: bool,
    pub(super) resume_paused: bool,
    pub(super) last_workspace_root: Option<PathBuf>,
    pub(super) frozen_system_prompt: Option<(ThreadMode, String, u64)>,
    pub(super) tool_batch_history: VecDeque<String>,
    pub(super) wal_ck: Mutex<StreamingWalCheckpointer>,
}

impl DurableRun<'_> {
    pub(super) fn reset_turn_wal(&self) {
        *lock_or_recover(&self.wal_ck, "wal_checkpointer") = StreamingWalCheckpointer::default();
    }

    async fn execute(mut self) -> (String, bool) {
        loop {
            let mut step = match self.prepare_step().await {
                StepPrep::Ready(s) => s,
                StepPrep::RetryLoop => continue,
                StepPrep::Stop => break,
            };
            let request_id = if self.auto_continue_count == 0 {
                format!("{}:llm:{}", self.run_id, self.step_index)
            } else {
                format!(
                    "{}:llm:{}:c{}",
                    self.run_id, self.step_index, self.auto_continue_count
                )
            };
            self.run_step_seq = self.run_step_seq.saturating_add(1);
            let step_rec = self.record_llm_step_start();
            let step_rec_id = step_rec.as_ref().map(|s| s.id.as_str());
            let (outcome, elapsed_ms) = self.stream_one_llm_call(&mut step, &request_id).await;

            let (committed_id, pending_tools, paused_turn, abnormal_stop) = match outcome {
                Ok(res) => {
                    match self
                        .handle_stream_ok(&mut step, &request_id, step_rec_id, elapsed_ms, res)
                        .await
                    {
                        StreamOkOutcome::ContinueLoop => continue,
                        StreamOkOutcome::Done {
                            committed_assistant_id,
                            pending_tool_calls,
                            paused_turn,
                            abnormal_stop,
                        } => (
                            committed_assistant_id,
                            pending_tool_calls,
                            paused_turn,
                            abnormal_stop,
                        ),
                    }
                }
                Err(err) => {
                    match self
                        .handle_stream_err(&mut step, &request_id, step_rec_id, elapsed_ms, err)
                        .await
                    {
                        StreamErrOutcome::RetryLoop => continue,
                        StreamErrOutcome::Stop => break,
                    }
                }
            };

            if self.cancelled
                || (self.failed_key.is_some() && pending_tools.is_empty() && !paused_turn)
            {
                break;
            }
            if pending_tools.is_empty()
                && paused_turn
                && let Some(asst_id) = committed_id.clone()
            {
                self.advance_paused_turn(asst_id);
                continue;
            }
            if !pending_tools.is_empty()
                && let Some(asst_id) = committed_id.as_deref()
            {
                if self
                    .execute_pending_tools(&step, asst_id, &pending_tools)
                    .await
                {
                    continue;
                }
                break;
            }
            if !self
                .resolve_after_reply(&step, committed_id, abnormal_stop)
                .await
            {
                break;
            }
        }
        self.finalize().await
    }

    pub(super) fn emit_fatal(&mut self, err: BistreError, detail_override: Option<String>) {
        self.failed_key = Some(err.key.as_key().to_owned());
        emit(
            self.events_tx,
            EngineEvent::DiagnosticRaised {
                key: err.key,
                detail_code: detail_override.or(err.detail_code),
            },
        );
    }

    pub(super) fn record_llm_step_start(&self) -> Option<bistre_protocol::RunStepRecord> {
        let input = serde_json::json!({ "model": self.model, "provider": self.provider.id });
        note_write(
            "run_step_record",
            self.storage.record_run_step(
                self.run_id.to_owned(),
                self.run_step_seq,
                crate::RunStepKind::LlmCall,
                self.model.to_owned(),
                crate::ToolRiskTier::Tier0ReadOnly,
                format!("{}:llm:{}", self.run_id, self.step_index),
                "running".to_owned(),
                input.to_string(),
                "{}".to_owned(),
                0,
                None,
            ),
        )
    }

    fn advance_paused_turn(&mut self, asst_id: String) {
        self.reset_turn_wal();
        self.short_retry_count = 0;
        self.current_parent_id = asst_id;
        self.resume_paused = true;
        self.step_index = self.step_index.saturating_add(1);
        self.current_stream_node_id = Uuid::now_v7().to_string();
        emit_logged(
            self.storage,
            self.events_tx,
            Some(self.thread_id.to_owned()),
            EngineEvent::RunStarted {
                thread_id: self.thread_id.to_owned(),
                node_id: self.current_stream_node_id.clone(),
            },
        );
    }

    async fn execute_pending_tools(
        &mut self,
        step: &PreparedStep,
        asst_id: &str,
        pending_tool_calls: &[StoredToolCall],
    ) -> bool {
        let meter = crate::tool_batch::format_turn_meter(
            self.step_index.saturating_add(1),
            self.last_ctx_tokens.max(step.estimated_input_tokens),
            step.ctx_window,
            self.cum_in_tokens,
            self.cum_cached_tokens,
            self.cum_out_tokens,
            self.total_cost,
            !self.is_local && self.any_cost_known,
            self.run_started.elapsed().as_secs(),
        );
        let batch = crate::agent_tools::execute_tool_batch(
            self.storage,
            self.services,
            self.events_tx,
            self.cancel_flag,
            &step.tool_catalog,
            self.thread_id,
            self.run_id,
            asst_id,
            &mut self.run_step_seq,
            pending_tool_calls,
            &crate::delegate::HelperContext {
                provider: self.provider,
                keys: self.keys,
                model: self.model,
                cancel_flag: self.cancel_flag,
            },
            &self.run_policy,
            Some(&meter),
        )
        .await;
        self.current_parent_id = batch.last_node_id;
        self.cancelled |= batch.cancelled;
        if batch.any_succeeded {
            self.consecutive_tool_failures = 0;
        } else if batch.all_failed {
            self.consecutive_tool_failures = self.consecutive_tool_failures.saturating_add(1);
        }
        if self.consecutive_tool_failures >= crate::agent_tools::MAX_CONSECUTIVE_TOOL_FAILURES {
            self.failed_key = Some(DiagnosticKey::InternalError.as_key().to_owned());
            emit(
                self.events_tx,
                EngineEvent::DiagnosticRaised {
                    key: DiagnosticKey::InternalError,
                    detail_code: Some("tool_failure_breaker".to_owned()),
                },
            );
            return false;
        }
        if self.cancelled || batch.waiting_for_user {
            return false;
        }
        if self.max_steps > 0 && self.step_index >= self.max_steps {
            self.failed_key = Some(DiagnosticKey::RunStepLimitReached.as_key().to_owned());
            emit_logged(
                self.storage,
                self.events_tx,
                Some(self.thread_id.to_owned()),
                EngineEvent::DiagnosticRaised {
                    key: DiagnosticKey::RunStepLimitReached,
                    detail_code: Some(format!("max_steps={}", self.max_steps)),
                },
            );
            return false;
        }
        self.reset_turn_wal();
        self.short_retry_count = 0;
        self.step_index = self.step_index.saturating_add(1);
        self.current_stream_node_id = Uuid::now_v7().to_string();
        emit_logged(
            self.storage,
            self.events_tx,
            Some(self.thread_id.to_owned()),
            EngineEvent::RunStarted {
                thread_id: self.thread_id.to_owned(),
                node_id: self.current_stream_node_id.clone(),
            },
        );
        note_write(
            "agent_run_update",
            self.storage.update_agent_run(
                self.run_id.to_owned(),
                AgentRunUpdate {
                    step_index: Some(self.step_index),
                    partial_text_buffer: Some(String::new()),
                    cost_micros: Some(self.total_cost),
                    ..AgentRunUpdate::default()
                },
            ),
        );
        true
    }

    async fn resolve_after_reply(
        &mut self,
        step: &PreparedStep,
        committed_assistant_id: Option<String>,
        abnormal_stop: bool,
    ) -> bool {
        let _still_persistent = crate::goal::reconcile_live_persistent_mode(
            self.storage,
            self.events_tx,
            self.thread_id,
            &mut self.persistent_mode,
        );
        let goal_offered = crate::goal::tools_wire_has_goal_complete(&step.tools_wire);
        let leaf_id = committed_assistant_id.unwrap_or_else(|| self.current_parent_id.clone());
        let (steering_next, wait_cancelled) = crate::reactive_wakeup::resolve_turn_continuation(
            self.storage,
            self.services,
            self.events_tx,
            self.cancel_flag,
            self.thread_id,
            self.run_id,
            leaf_id,
            &mut self.step_index,
            self.total_cost,
            &mut self.reactive_wakeups,
            goal_offered,
            abnormal_stop,
            self.persistent_mode,
        )
        .await;
        if wait_cancelled {
            self.cancelled = true;
            return false;
        }
        match steering_next {
            Steering::Continue {
                parent_id,
                stream_node_id,
            } => {
                self.reset_turn_wal();
                self.short_retry_count = 0;
                self.current_parent_id = parent_id;
                self.current_stream_node_id = stream_node_id;
                true
            }
            Steering::Done => false,
            Steering::Failed(key) => {
                self.failed_key = key;
                false
            }
        }
    }

    async fn finalize(mut self) -> (String, bool) {
        if let Some(mut partial) = self.accumulated_res.take()
            && (!partial.full_text.trim().is_empty() || !partial.thinking_text.trim().is_empty())
        {
            partial.interrupted = true;
            let origin = partial.origin.clone().unwrap_or_else(|| TurnOriginMeta {
                dialect: self.provider.dialect,
                provider_id: self.provider.id.clone(),
                model_id: self.model.to_owned(),
                system_hash: String::new(),
                tools_hash: String::new(),
            });
            let store_enabled = partial.store_enabled;
            let manual_src = self.manual_continue_source_id.take();
            let mut commit_fail = None;
            let _saved = crate::run_commit::commit_assistant_reply(
                &crate::run_commit::AssistantCommitArgs {
                    storage: self.storage,
                    services: self.services,
                    events_tx: self.events_tx,
                    thread_id: self.thread_id,
                    run_id: self.run_id,
                    parent_id: &self.current_parent_id,
                    provider: self.provider,
                    model: self.model,
                    request_id: &format!("{}:llm:{}:partial", self.run_id, self.step_index),
                    origin,
                    store_enabled,
                    elapsed_ms: i64::try_from(self.run_started.elapsed().as_millis())
                        .unwrap_or(i64::MAX),
                    cost_known: self.any_cost_known,
                    manual_continue_source_id: manual_src.as_deref(),
                    strip_unexecuted_tools: true,
                },
                &mut partial,
                &mut commit_fail,
            );
            if self.failed_key.is_none() {
                self.failed_key = commit_fail;
            }
        }
        self.services.host_actions.clear_run(self.run_id);
        if !self.cancelled {
            crate::agent_approvals::run_end_hooks_for_thread(
                self.storage,
                self.events_tx,
                self.thread_id,
                self.last_workspace_root,
                self.failed_key.is_some(),
            )
            .await;
        }
        let disposition =
            RunDisposition::classify(self.cancelled, self.failed_key, self.incomplete_reason);
        finish_run(
            self.storage,
            self.events_tx,
            self.thread_id,
            self.run_id,
            &disposition,
            self.step_index,
            self.total_cost,
        );
        (self.current_stream_node_id, self.cancelled)
    }

    pub(super) async fn wait_shared_provider_backoff(&mut self) -> bool {
        let scope_key = crate::provider_backoff::ProviderBackoff::scope_key(
            &self.provider.id,
            self.model,
            self.keys.primary(),
        );
        if let Some(wait) = self
            .services
            .provider_backoff
            .remaining(&scope_key, Instant::now())
        {
            tokio::select! {
                biased;
                () = providers::until_cancelled(self.cancel_flag) => {}
                () = tokio::time::sleep(wait) => {}
                () = self.services.wake.notified() => {
                    if !self.cancel_flag.load(Ordering::SeqCst) {
                        self.services.provider_backoff.clear(&scope_key);
                    }
                }
            }
            if self.cancel_flag.load(Ordering::SeqCst) {
                self.cancelled = true;
                return false;
            }
        }
        true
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
    cancel_flag: &Arc<AtomicBool>,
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
    continuation_seed: Option<ContinuationSeed>,
) -> (String, bool) {
    let is_local = crate::net::is_loopback_url(&provider.base_url);
    let initial_adv = crate::provider_prefs::load_provider_advanced(storage, &provider.id);
    let wired = initial_adv.speaking(provider);
    let scope = registry::CatalogScope::of(&wired);
    let raw_rates = services.pricing.rates_for(&scope, model).await;
    let model_rates = initial_adv.resolve_rates(model, raw_rates);
    let wired = crate::media_gen::chat_wire_for(wired, model_rates.as_ref());
    if let Some(media_cancelled) = crate::turn_context::try_run_media_route(
        storage,
        services,
        events_tx,
        cancel_flag,
        thread_id,
        run_id,
        &current_parent_id,
        &wired,
        keys,
        model,
        model_rates.clone(),
    )
    .await
    {
        return (current_stream_node_id, media_cancelled);
    }
    let (accumulated_res, manual_continue_source_id, incomplete_reason) = match continuation_seed {
        Some(seed) => {
            let (out, src, reason) = stream_outcome_from_seed(seed);
            (Some(out), Some(src), Some(reason))
        }
        None => (None, None, None),
    };
    let run = DurableRun {
        storage,
        services,
        events_tx,
        cancel_flag,
        thread_id,
        run_id,
        provider: &wired,
        keys,
        model,
        system_prompt,
        gen_params,
        stateless_default,
        max_steps,
        is_local,
        scope,
        media_out: initial_adv
            .output_modalities(model, model_rates.clone())
            .unwrap_or_default(),
        reads: model_rates.as_ref().and_then(|r| r.input_modalities),
        model_rates,
        catalog_voice: services
            .pricing
            .snapshot()
            .voice(model)
            .map(ToOwned::to_owned),
        media_pick: crate::media_gen::load_media_pick(storage),
        run_policy: agent::RunApprovalPolicy::load(storage, run_id),
        persistent_mode: crate::goal::is_persistent_mode(storage, thread_id),
        run_started: Instant::now(),
        current_parent_id,
        current_stream_node_id,
        step_index: 0,
        run_step_seq: 0,
        total_cost: MoneyMicros::ZERO,
        cum_in_tokens: 0,
        cum_cached_tokens: 0,
        cum_out_tokens: 0,
        last_ctx_tokens: 0,
        any_cost_known: false,
        task_control_offered: false,
        prune_offered: false,
        cancelled: false,
        failed_key: None,
        retry_attempt: 0,
        retry_started: None,
        compaction_count: 0,
        last_compaction_step: None,
        consecutive_tool_failures: 0,
        reactive_wakeups: 0,
        auto_continue_count: 0,
        short_retry_count: 0,
        accumulated_res,
        incomplete_reason,
        manual_continue_source_id,
        disable_chain_next_step: false,
        resume_paused: false,
        last_workspace_root: None,
        frozen_system_prompt: None,
        tool_batch_history: VecDeque::new(),
        wal_ck: Mutex::new(StreamingWalCheckpointer::default()),
    };
    run.execute().await
}
