//! Durable streaming run loop coordinator for `InProcessEngine`.

use std::{path::PathBuf, sync::Mutex, sync::atomic::AtomicBool, time::Instant};

use bistre_protocol::{BistreError, BistreResult, NodeRecord, RunStatus, lock_or_recover};
use bistre_storage::wal_maintenance::StreamingWalCheckpointer;

use crate::agent_tools::ActiveToolCatalog;
use crate::engine::run_machine::{
    HydratedToolBatch, RunKind, RunMachineConfig, RunMachineState,
    interpreter::{RunMachineHydration, RunResumeTarget, run_effect_loop, sleep_or_wake},
};
use crate::events::note_write;
use crate::provider_backoff::ProviderBackoff;
use crate::provider_prefs::{ProviderAdvancedPrefs, ProviderRequestOverrides};
use crate::providers::AtomicStopSignal;
use crate::replay_policy::ReplayContext;
pub(crate) use crate::turn_context::{
    StreamServices, UNLIMITED_RUN_STEPS, load_turn_context, utc_day_start_unix_ms, utc_now_unix_ms,
    with_user_name,
};
use crate::wallet::SpendReservation;
use crate::{
    Arc, GenerationParams, KeyRing, ProviderProfile, StorageHandle, agent, broadcast, providers,
    registry,
};
use bistre_protocol::run_machine::RunDisposition;

/// Maximum transport retries per step before abandoning retry backoff.
pub(super) const MAX_TRANSPORT_RETRIES: u32 = 6;

/// Outcome returned when a durable stream worker exits `execute_durable_stream_loop`.
pub(crate) struct RunExitOutcome {
    pub(crate) node_id: String,
    pub(crate) cancelled: bool,
    pub(crate) failed: bool,
    pub(crate) error_key: Option<bistre_protocol::DiagnosticKey>,
}

impl RunExitOutcome {
    pub(crate) const fn new(node_id: String, cancelled: bool, failed: bool) -> Self {
        Self {
            node_id,
            cancelled,
            failed,
            error_key: None,
        }
    }

    pub(crate) const fn failed_with_key(
        node_id: String,
        error_key: bistre_protocol::DiagnosticKey,
    ) -> Self {
        Self {
            node_id,
            cancelled: false,
            failed: true,
            error_key: Some(error_key),
        }
    }
}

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

pub(super) struct StepStreamPrefs {
    pub(super) reply_prefill: Option<String>,
    pub(super) cached_caps: Vec<crate::capability_cache::CachedCapability>,
    pub(super) provider_tools: bool,
    pub(super) spending_capped: bool,
}

pub(super) struct PreparedStep {
    pub(super) prov_adv: ProviderAdvancedPrefs,
    pub(super) prov_overrides: ProviderRequestOverrides,
    pub(super) ctx_window: Option<u64>,
    pub(super) effective_system_prompt: String,
    pub(super) history: Vec<NodeRecord>,
    pub(super) step_gen_params: GenerationParams,
    pub(super) tool_catalog: ActiveToolCatalog,
    pub(super) tools_wire: Vec<crate::agent_tools::WireTool>,
    pub(super) replay_ctx: ReplayContext,
    pub(super) store_enabled: bool,
    pub(super) chain: Option<crate::replay_policy::ChainPlan>,
    pub(super) estimated_input_tokens: u64,
    pub(super) reservation: Option<SpendReservation>,
    pub(super) hop_is_continuation: bool,
    pub(super) stream_prefs: StepStreamPrefs,
    pub(super) step_rec_id: Option<String>,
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

struct RunStartupState {
    initial_adv: ProviderAdvancedPrefs,
    media_pick: crate::media_pick::MediaPick,
    run_policy: agent::RunApprovalPolicy,
    persistent_mode: bool,
}

#[expect(
    clippy::struct_excessive_bools,
    reason = "Runtime adapter state flags owned by DurableRun."
)]
pub(super) struct DurableRun<'a> {
    pub(super) storage: &'a Arc<StorageHandle>,
    pub(super) services: &'a StreamServices,
    pub(super) events_tx: &'a broadcast::Sender<crate::BroadcastEvent>,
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
    pub(super) wal_fallback_in_flight: Arc<AtomicBool>,
    pub(super) pending_tool_ctx: Option<(ActiveToolCatalog, u64, Option<u64>)>,
    #[cfg(feature = "desktop-host")]
    pub(super) pending_speculative_prefetch: Option<agent::tool_prefetch::SpeculativePrefetcher>,
    pub(super) pending_steering: Option<PendingSteering>,
    pub(super) turn_snapshot: Option<TurnStepSnapshot>,
}

impl DurableRun<'_> {
    pub(super) fn reset_turn_wal(&self) {
        *lock_or_recover(&self.wal_ck, "wal_checkpointer") = StreamingWalCheckpointer::default();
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

    #[inline(never)]
    async fn run_media_turn(
        self,
        rates: registry::ModelRates,
        route: crate::media_gen::MediaRoute,
    ) -> RunExitOutcome {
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
        let (cancelled, failed_key, cost) = Box::pin(crate::media_gen::run(&turn, route)).await;
        let disp = RunDisposition::classify(cancelled, failed_key, None);
        let suspend_paused = self.stop_signal.is_suspend_paused();
        if !(suspend_paused && disp.run_status() != RunStatus::Completed) {
            let events_tx = self.events_tx.clone();
            let thread_id = self.thread_id.to_owned();
            let run_id = self.run_id.to_owned();
            let status = disp.run_status();
            let error_key = disp.error_key();
            let res = crate::off_worker::off_worker(self.storage, move |st| {
                crate::turn_context::finish_run(
                    st, &events_tx, &thread_id, &run_id, status, error_key, 0, cost,
                );
                Ok(())
            })
            .await;
            note_write("finish_media_run", res);
        }
        if suspend_paused {
            return RunExitOutcome::new(self.current_stream_node_id, false, false);
        }
        RunExitOutcome::new(self.current_stream_node_id, cancelled, disp.is_failed())
    }

    #[inline(never)]
    async fn run_or_media(mut self, initial_state: RunMachineState) -> RunExitOutcome {
        if let Some(rates) = self.model_rates.clone()
            && let Some(route) =
                crate::media_gen::MediaRoute::of(self.provider.dialect, Some(&rates))
        {
            return Box::pin(self.run_media_turn(rates, route)).await;
        }
        let s = match Box::pin(run_effect_loop(initial_state, &mut self)).await {
            Ok(state) => state,
            Err(err) => {
                let run_id = self.run_id;
                tracing::error!(run_id, key = err.key.as_key(), "run interpreter error");
                Box::pin(self.emit_diagnostic_logged_async(err.key, err.detail_code)).await;
                return RunExitOutcome::failed_with_key(self.current_stream_node_id, err.key);
            }
        };
        let (c, f, r) = (s.cancelled, s.failed_key, s.incomplete_reason);
        let disp = RunDisposition::classify(c, f, r);
        if self.stop_signal.is_suspend_paused() {
            return RunExitOutcome::new(self.current_stream_node_id, false, false);
        }
        RunExitOutcome::new(self.current_stream_node_id, c, disp.is_failed())
    }
}

async fn load_run_startup_state(
    storage: &Arc<StorageHandle>,
    provider_id: &str,
    run_id: &str,
    thread_id: &str,
) -> BistreResult<RunStartupState> {
    let storage = Arc::clone(storage);
    let provider_id = provider_id.to_owned();
    let run_id = run_id.to_owned();
    let thread_id = thread_id.to_owned();
    crate::off_worker::blocking(move || {
        Ok(RunStartupState {
            initial_adv: crate::provider_prefs::load_provider_advanced(&storage, &provider_id),
            media_pick: crate::media_gen::load_media_pick(&storage),
            run_policy: agent::RunApprovalPolicy::load(&storage, &run_id),
            persistent_mode: crate::goal::is_persistent_mode(&storage, &thread_id),
        })
    })
    .await
}

fn build_initial_machine_state(
    run_id: &str,
    thread_id: &str,
    max_steps: u32,
    hydration: &RunMachineHydration,
) -> RunMachineState {
    let mut state = RunMachineState::new(RunMachineConfig {
        run_id: run_id.to_owned(),
        thread_id: thread_id.to_owned(),
        kind: RunKind::Primary,
        max_steps,
        max_transport_retries: MAX_TRANSPORT_RETRIES,
        max_consecutive_tool_failures: crate::agent_tools::MAX_CONSECUTIVE_TOOL_FAILURES,
    });
    state.step_index = hydration.step_index;
    state.run_step_seq = hydration.run_step_seq;
    state.total_cost = hydration.total_cost;
    match &hydration.resume_target {
        RunResumeTarget::StartStep => {}
        RunResumeTarget::ReplayToolBatch {
            assistant_node_id,
            calls,
        } => {
            state.hydrate_tool_batch(HydratedToolBatch {
                assistant_node_id: assistant_node_id.clone(),
                calls: calls.clone(),
            });
        }
        RunResumeTarget::BackoffWait { retry_after_ms } => {
            state.hydrate_backoff_wait(*retry_after_ms);
        }
    }
    state
}

pub(crate) async fn execute_durable_stream_loop(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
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
) -> RunExitOutcome {
    let startup = match load_run_startup_state(storage, &provider.id, run_id, thread_id).await {
        Ok(s) => s,
        Err(err) => {
            tracing::error!(run_id, key = err.key.as_key(), "run startup offload failed");
            crate::events::emit_diag(events_tx, err.key, err.detail_code);
            return RunExitOutcome::failed_with_key(current_stream_node_id, err.key);
        }
    };
    let wired = startup.initial_adv.speaking(provider);
    let scope = registry::CatalogScope::of(&wired);
    let model_rates = startup
        .initial_adv
        .resolve_rates(model, services.pricing.rates_for(&scope, model).await);
    let wired = crate::media_gen::chat_wire_for(wired, model_rates.as_ref());
    let initial_state = build_initial_machine_state(run_id, thread_id, max_steps, &hydration);
    let media_out = startup
        .initial_adv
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
        is_local: bistre_platform::net::is_loopback_url(&provider.base_url),
        scope,
        media_out,
        reads: model_rates.as_ref().and_then(|r| r.input_modalities),
        model_rates,
        catalog_voice: snap.voice(model).map(ToOwned::to_owned),
        media_pick: startup.media_pick,
        run_policy: startup.run_policy,
        persistent_mode: startup.persistent_mode,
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
        wal_fallback_in_flight: Arc::new(AtomicBool::new(false)),
        pending_tool_ctx: None,
        #[cfg(feature = "desktop-host")]
        pending_speculative_prefetch: None,
        pending_steering: None,
        turn_snapshot: None,
    };
    Box::pin(run.run_or_media(initial_state)).await
}
