//! Unified off-worker step preparation for [`super::engine_runs::DurableRun`].

use std::path::PathBuf;
use std::sync::Arc;

use bistre_protocol::{
    BistreError, GenerationParams, NodeRecord, ProviderProfile, ThreadMode, TrustPreset,
};
use bistre_storage::StorageHandle;

use super::engine_runs::{DurableRun, PreparedStep, StepPrep, StepStreamPrefs, TurnStepSnapshot};
use super::engine_runs_step_budget::{lookup_cached_exact_step_tokens, reserve_step_budget_sync};
use super::prefix::FrozenPrefixState;
use crate::agent_tools::ActiveToolCatalog;
use crate::compaction;
use crate::events::{emit_logged, note_write};
use crate::provider_prefs::{
    ProviderAdvancedPrefs, ProviderRequestOverrides, load_provider_overrides,
};
use crate::registry::{CatalogScope, ModalitySet, ModelRates};
use crate::replay_policy::{ChainPlan, ReplayContext};
use crate::turn_context::{
    StreamServices, TurnHistoryOptions, apply_media_fallbacks, history_has_audio_or_video,
    history_open_permitted, load_thread_mode, maybe_fold_active_branch,
    project_turn_history_with_mode, resolve_turn_tool_catalog_strict,
};

pub(super) type StepFatal = (BistreError, Option<String>);

pub(super) struct LoadedStep {
    pub(super) mode: ThreadMode,
    pub(super) history: Vec<NodeRecord>,
    pub(super) prompt: String,
    pub(super) base_tokens: u64,
    pub(super) overrides: ProviderRequestOverrides,
}

pub(super) struct StepPrepInput {
    pub(super) storage: Arc<StorageHandle>,
    pub(super) services: StreamServices,
    pub(super) thread_id: String,
    pub(super) run_id: String,
    pub(super) provider: ProviderProfile,
    pub(super) model: String,
    pub(super) system_prompt: String,
    pub(super) gen_params: GenerationParams,
    pub(super) stateless_default: bool,
    pub(super) is_local: bool,
    pub(super) scope: CatalogScope,
    pub(super) model_rates: Option<ModelRates>,
    pub(super) reads: Option<ModalitySet>,
    pub(super) sandbox: Option<PathBuf>,
    pub(super) resume_paused: bool,
    pub(super) turn_step: u32,
}

struct StepPrepState {
    turn_snapshot: Option<TurnStepSnapshot>,
    frozen_prefix: FrozenPrefixState,
    current_parent_id: String,
    last_workspace_root: Option<PathBuf>,
    task_control_offered: bool,
    prune_offered: bool,
    disable_chain_next_step: bool,
}

struct PendingMediaPrep {
    prov_adv: ProviderAdvancedPrefs,
    ctx_window: Option<u64>,
    base_catalog: ActiveToolCatalog,
    loaded: LoadedStep,
}

enum PrepPhaseOutcome {
    Ready(Box<PreparedStep>),
    NeedsMediaFallback(Box<PendingMediaPrep>),
}

#[derive(serde::Serialize)]
struct LlmStepInput<'a> {
    model: &'a str,
    provider: &'a str,
}

struct LlmStepRecord {
    step_seq: u32,
    request_id: String,
}

struct PreStreamPersist {
    events_tx: crate::broadcast::Sender<crate::BroadcastEvent>,
    run_started: Option<crate::EngineEvent>,
    record_step: LlmStepRecord,
}

impl DurableRun<'_> {
    pub(super) fn step_prep_input(&self, turn_step: u32) -> StepPrepInput {
        StepPrepInput {
            storage: Arc::clone(self.storage),
            services: self.services.clone(),
            thread_id: self.thread_id.to_owned(),
            run_id: self.run_id.to_owned(),
            provider: self.provider.clone(),
            model: self.model.to_owned(),
            system_prompt: self.system_prompt.to_owned(),
            gen_params: self.gen_params.clone(),
            stateless_default: self.stateless_default,
            is_local: self.is_local,
            scope: self.scope.clone(),
            model_rates: self.model_rates.clone(),
            reads: self.reads,
            sandbox: self.run_policy.sandbox.clone(),
            resume_paused: self.resume_paused,
            turn_step,
        }
    }

    fn take_prep_state(&mut self) -> StepPrepState {
        StepPrepState {
            turn_snapshot: self.turn_snapshot.take(),
            frozen_prefix: std::mem::take(&mut self.frozen_prefix),
            current_parent_id: std::mem::take(&mut self.current_parent_id),
            last_workspace_root: self.last_workspace_root.take(),
            task_control_offered: self.task_control_offered,
            prune_offered: self.prune_offered,
            disable_chain_next_step: self.disable_chain_next_step,
        }
    }

    fn restore_prep_state(&mut self, state: StepPrepState) {
        self.turn_snapshot = state.turn_snapshot;
        self.frozen_prefix = state.frozen_prefix;
        self.current_parent_id = state.current_parent_id;
        self.last_workspace_root = state.last_workspace_root;
        self.task_control_offered = state.task_control_offered;
        self.prune_offered = state.prune_offered;
        self.disable_chain_next_step = state.disable_chain_next_step;
    }

    fn advance_ui_step(&mut self, step_index: u32) -> Option<crate::EngineEvent> {
        if step_index <= self.last_ui_step_index {
            return None;
        }
        self.last_ui_step_index = step_index;
        self.reset_turn_wal();
        self.current_stream_node_id = crate::Uuid::now_v7().to_string();
        Some(crate::EngineEvent::RunStarted {
            thread_id: self.thread_id.to_owned(),
            node_id: self.current_stream_node_id.clone(),
        })
    }

    pub(super) async fn prepare_llm_step(
        &mut self,
        step_index: u32,
        step_seq: u32,
        request_id: String,
    ) -> StepPrep {
        let run_started = self.advance_ui_step(step_index);
        self.prepare_step_inner(Some(PreStreamPersist {
            events_tx: self.events_tx.clone(),
            run_started,
            record_step: LlmStepRecord {
                step_seq,
                request_id,
            },
        }))
        .await
    }

    #[cfg(test)]
    pub(super) async fn prepare_step(&mut self) -> StepPrep {
        self.prepare_step_inner(None).await
    }

    async fn prepare_step_inner(&mut self, mut persist: Option<PreStreamPersist>) -> StepPrep {
        if !self.wait_shared_provider_backoff().await {
            return StepPrep::Cancelled;
        }
        let input = self.step_prep_input(self.last_ui_step_index);
        let mut state = self.take_prep_state();
        let joined = crate::off_worker::blocking(move || {
            if let Some(p) = persist.as_mut()
                && let Some(ev) = p.run_started.take()
            {
                emit_logged(
                    &input.storage,
                    &p.events_tx,
                    Some(input.thread_id.clone()),
                    ev,
                );
            }
            let mut outcome = run_with_step_thread_id(&input.thread_id, || {
                prepare_step_blocking(&input, &mut state)
            });
            if let Ok(PrepPhaseOutcome::Ready(step)) = &mut outcome
                && let Some(p) = persist.take()
            {
                step.step_rec_id = record_llm_step_sync(&input, p.record_step);
            }
            Ok((outcome, state, input, persist))
        })
        .await;
        let (outcome, state, input, persist) = match joined {
            Ok(v) => v,
            Err(err) => return StepPrep::Fatal(err, None),
        };
        self.restore_prep_state(state);
        let mut pending = match outcome {
            Ok(PrepPhaseOutcome::Ready(step)) => return StepPrep::Ready(step),
            Ok(PrepPhaseOutcome::NeedsMediaFallback(pending)) => pending,
            Err((err, run_id)) => return StepPrep::Fatal(err, run_id),
        };
        apply_media_fallbacks(
            self.storage,
            self.services,
            self.provider,
            self.reads,
            &mut pending.loaded.history,
        )
        .await;
        let mut state = self.take_prep_state();
        let joined = crate::off_worker::blocking(move || {
            let mut outcome = run_with_step_thread_id(&input.thread_id, || {
                finish_prepare_step_sync(&input, &mut state, *pending)
            });
            if let Ok(step) = &mut outcome
                && let Some(p) = persist
            {
                step.step_rec_id = record_llm_step_sync(&input, p.record_step);
            }
            Ok((outcome, state))
        })
        .await;
        let (outcome, state) = match joined {
            Ok(v) => v,
            Err(err) => return StepPrep::Fatal(err, None),
        };
        self.restore_prep_state(state);
        match outcome {
            Ok(step) => StepPrep::Ready(Box::new(step)),
            Err((err, run_id)) => StepPrep::Fatal(err, run_id),
        }
    }

    pub(super) async fn prepare_hydrated_tool_catalog(
        &mut self,
        turn_step: u32,
    ) -> Result<(ActiveToolCatalog, u64, Option<u64>), StepFatal> {
        let input = self.step_prep_input(turn_step);
        let mut state = self.take_prep_state();
        let joined = crate::off_worker::blocking(move || {
            let res = run_with_step_thread_id(&input.thread_id, || {
                prepare_hydrated_catalog_sync(&input, &mut state)
            });
            Ok((res, state))
        })
        .await;
        let (res, state) = joined.map_err(|err| (err, None))?;
        self.restore_prep_state(state);
        res
    }
}

#[cfg(test)]
fn run_with_step_thread_id<T>(thread_id: &str, f: impl FnOnce() -> T) -> T {
    super::engine_runs_step_tests::with_catalog_thread_id(thread_id, f)
}

#[cfg(not(test))]
fn run_with_step_thread_id<T>(_thread_id: &str, f: impl FnOnce() -> T) -> T {
    f()
}

fn ensure_turn_snapshot_sync<'a>(
    input: &StepPrepInput,
    slot: &'a mut Option<TurnStepSnapshot>,
) -> Result<&'a mut TurnStepSnapshot, StepFatal> {
    let policy_revision = input.services.broker.current_revision();
    let mode = load_thread_mode(&input.storage, &input.thread_id).map_err(|e| (e, None))?;
    let hit = slot
        .as_ref()
        .is_some_and(|s| s.mode == mode && s.policy_revision == policy_revision);
    if !hit {
        let prov_adv =
            crate::provider_prefs::load_provider_advanced(&input.storage, &input.provider.id);
        let snap = input.services.pricing.snapshot();
        let ctx_window = prov_adv
            .context_tokens(&input.model, snap.lookup(&input.scope, &input.model))
            .map(u64::from);
        let base_catalog = resolve_turn_tool_catalog_strict(&input.storage, &input.thread_id, mode)
            .map_err(|e| (e, None))?;
        let overrides =
            load_provider_overrides(&input.storage, &input.provider.id).map_err(|e| (e, None))?;
        *slot = Some(TurnStepSnapshot {
            prov_adv,
            ctx_window,
            mode,
            policy_revision,
            overrides,
            base_catalog,
            cached_tools_key: Vec::new(),
            cached_tools_canonical: String::new(),
        });
    }
    slot.as_mut()
        .ok_or_else(|| (crate::internal_err("turn_snapshot_missing"), None))
}

fn load_step_base_sync(
    input: &StepPrepInput,
    state: &mut StepPrepState,
    keep_assistant_tail: bool,
    allow_fold: bool,
) -> Result<PendingMediaPrep, StepFatal> {
    let (prov_adv, ctx_window, mode, overrides, base_catalog) = {
        let snap = ensure_turn_snapshot_sync(input, &mut state.turn_snapshot)?;
        (
            snap.prov_adv.clone(),
            snap.ctx_window,
            snap.mode,
            snap.overrides.clone(),
            snap.base_catalog.clone(),
        )
    };
    let (prompt, base_tokens) = state.frozen_prefix.resolve_system_prompt(
        &input.storage,
        &input.thread_id,
        &input.model,
        mode,
        &input.system_prompt,
    );
    if allow_fold
        && let Some(committed_head) = maybe_fold_active_branch(
            &input.storage,
            &input.thread_id,
            &state.current_parent_id,
            ctx_window,
            base_tokens,
            input.services.now_unix_ms(),
        )
        .map_err(|e| (e, None))?
    {
        committed_head
            .to_hex()
            .as_str()
            .clone_into(&mut state.current_parent_id);
    }
    let opts = TurnHistoryOptions {
        keep_assistant_tail,
        history_open_available: None,
        history_open_permitted: Some(history_open_permitted(&base_catalog)),
    };
    let history = project_turn_history_with_mode(
        &input.storage,
        &input.thread_id,
        &state.current_parent_id,
        mode,
        opts,
    )
    .map_err(|e| (e, None))?;
    Ok(PendingMediaPrep {
        prov_adv,
        ctx_window,
        base_catalog,
        loaded: LoadedStep {
            mode,
            history,
            prompt,
            base_tokens,
            overrides,
        },
    })
}

fn prepare_step_blocking(
    input: &StepPrepInput,
    state: &mut StepPrepState,
) -> Result<PrepPhaseOutcome, StepFatal> {
    let mut pending = load_step_base_sync(input, state, input.resume_paused, true)?;
    crate::media_wire::carry_generated_media(&mut pending.loaded.history, input.reads);
    if history_has_audio_or_video(&pending.loaded.history) {
        return Ok(PrepPhaseOutcome::NeedsMediaFallback(Box::new(pending)));
    }
    let step = finish_prepare_step_sync(input, state, pending)?;
    Ok(PrepPhaseOutcome::Ready(Box::new(step)))
}

fn prepare_hydrated_catalog_sync(
    input: &StepPrepInput,
    state: &mut StepPrepState,
) -> Result<(ActiveToolCatalog, u64, Option<u64>), StepFatal> {
    let pending = load_step_base_sync(input, state, true, false)?;
    let (catalog, (branch_tokens, _schema_tokens), _notices) = build_tool_catalog_sync(
        input,
        state,
        pending.base_catalog,
        pending.loaded.mode,
        &pending.loaded.history,
        pending.loaded.base_tokens,
        pending.ctx_window,
    );
    Ok((catalog, branch_tokens, pending.ctx_window))
}

fn finish_prepare_step_sync(
    input: &StepPrepInput,
    state: &mut StepPrepState,
    mut pending: PendingMediaPrep,
) -> Result<PreparedStep, StepFatal> {
    let (tool_catalog, (mut branch_tokens, schema_tokens), tool_notices) = build_tool_catalog_sync(
        input,
        state,
        pending.base_catalog,
        pending.loaded.mode,
        &pending.loaded.history,
        pending.loaded.base_tokens,
        pending.ctx_window,
    );
    let tools_wire = tool_catalog.wire_tools_for_dialect(input.provider.dialect);
    let delta = state.frozen_prefix.inject_trailing_context(
        &input.storage,
        &input.thread_id,
        &input.model,
        &tool_notices,
        &mut pending.loaded.history,
    );
    branch_tokens = branch_tokens.saturating_add(delta);
    inject_step_goal_reminder_sync(
        input,
        &mut pending.loaded,
        tool_catalog.trust_preset,
        &tools_wire,
        &mut branch_tokens,
    );
    let tools_canonical = cached_tools_canonical_sync(&mut state.turn_snapshot, &tool_catalog);
    let replay_ctx = ReplayContext::new(
        input.provider.dialect,
        &input.provider.id,
        &input.model,
        &pending.loaded.prompt,
        &tools_canonical,
        Some(&input.thread_id),
    );
    let store_enabled = crate::provider_prefs::stores_on_server(
        input.stateless_default,
        input.provider.use_server_state_cache,
    );
    let chain = resolve_fresh_chain_plan_sync(
        input,
        &mut state.disable_chain_next_step,
        &pending.prov_adv,
        &pending.loaded.history,
        &replay_ctx,
        store_enabled,
    );
    let tools_enabled = tool_catalog.trust_preset != TrustPreset::Off;
    let stream_prefs = load_step_stream_prefs_sync(input, &pending.prov_adv, tools_enabled);
    let budget_tokens = lookup_cached_exact_step_tokens(
        input,
        &pending.prov_adv,
        &pending.loaded,
        &tool_catalog,
        &tools_wire,
        &replay_ctx,
        store_enabled,
        &stream_prefs,
    )
    .map_or((branch_tokens, schema_tokens), |exact| (exact, 0));
    let (reservation, surcharge_reservation, estimated_input_tokens) = reserve_step_budget_sync(
        input,
        &pending.prov_adv,
        &pending.loaded.history,
        &tool_catalog,
        budget_tokens,
        stream_prefs.spending_capped,
    )?;
    Ok(PreparedStep {
        prov_adv: pending.prov_adv,
        prov_overrides: pending.loaded.overrides,
        ctx_window: pending.ctx_window,
        effective_system_prompt: pending.loaded.prompt,
        history: pending.loaded.history,
        step_gen_params: input.gen_params.clone(),
        tool_catalog,
        tools_wire,
        replay_ctx,
        store_enabled,
        chain,
        estimated_input_tokens,
        reservation,
        surcharge_reservation,
        hop_is_continuation: false,
        stream_prefs,
        step_rec_id: None,
    })
}

fn record_llm_step_sync(input: &StepPrepInput, rec: LlmStepRecord) -> Option<String> {
    let payload = match serde_json::to_string(&LlmStepInput {
        model: &input.model,
        provider: &input.provider.id,
    }) {
        Ok(json) => json,
        Err(err) => {
            tracing::warn!(%err, "failed to serialize llm step input");
            "{}".to_owned()
        }
    };
    let step = note_write(
        "run_step_record",
        input.storage.record_run_step(
            input.run_id.clone(),
            rec.step_seq,
            crate::RunStepKind::LlmCall,
            input.model.clone(),
            crate::ToolRiskTier::Tier0ReadOnly,
            rec.request_id,
            bistre_protocol::RunStepStatus::Running,
            payload,
            "{}".to_owned(),
            0,
            None,
        ),
    );
    step.map(|s| s.id)
}

fn load_step_stream_prefs_sync(
    input: &StepPrepInput,
    prov_adv: &ProviderAdvancedPrefs,
    tools_enabled: bool,
) -> StepStreamPrefs {
    let reply_prefill =
        crate::provider_prefs::load_thread_reply_prefill(&input.storage, &input.thread_id);
    let cached_caps = crate::capability_cache::active_capabilities(
        &input.storage,
        input.provider.dialect,
        &input.provider.base_url,
        &input.model,
        input.services.now_unix_ms(),
    );
    let spending_capped = crate::turn_context::spending_capped(&input.storage, &input.thread_id);
    let provider_tools = prov_adv.provider_tools && tools_enabled && !spending_capped;
    StepStreamPrefs {
        reply_prefill,
        cached_caps,
        provider_tools,
        spending_capped,
    }
}

fn cached_tools_canonical_sync(
    turn_snapshot: &mut Option<TurnStepSnapshot>,
    tool_catalog: &ActiveToolCatalog,
) -> String {
    let key: Vec<String> = tool_catalog
        .canonical_schemas
        .iter()
        .map(|s| s.name.as_ref().to_owned())
        .collect();
    if let Some(snap) = turn_snapshot.as_mut() {
        if snap.cached_tools_key == key && !snap.cached_tools_canonical.is_empty() {
            return snap.cached_tools_canonical.clone();
        }
        let canonical = tool_catalog.canonical_json();
        snap.cached_tools_key = key;
        snap.cached_tools_canonical.clone_from(&canonical);
        return canonical;
    }
    tool_catalog.canonical_json()
}

fn inject_step_goal_reminder_sync(
    input: &StepPrepInput,
    loaded: &mut LoadedStep,
    trust_preset: TrustPreset,
    tools_wire: &[crate::agent_tools::WireTool],
    branch_tokens: &mut u64,
) {
    let len_before = loaded.history.len();
    let replaced_tokens = loaded
        .history
        .last()
        .filter(|n| crate::goal::is_goal_reminder(n))
        .map(|n| compaction::estimate_node_tokens_for_model(n, Some(&input.model)));
    if !crate::goal::inject_goal_reminder(
        &input.storage,
        &input.thread_id,
        loaded.mode,
        trust_preset,
        tools_wire,
        &mut loaded.history,
    ) {
        return;
    }
    if let Some(added) = loaded.history.get(len_before..)
        && !added.is_empty()
    {
        let delta = compaction::estimate_history_tokens_for_model(added, Some(&input.model));
        *branch_tokens = branch_tokens.saturating_add(delta);
    } else if let (Some(old), Some(last)) = (replaced_tokens, loaded.history.last()) {
        let new_t = compaction::estimate_node_tokens_for_model(last, Some(&input.model));
        *branch_tokens = branch_tokens.saturating_sub(old).saturating_add(new_t);
    }
}

fn resolve_fresh_chain_plan_sync(
    input: &StepPrepInput,
    disable_chain_next_step: &mut bool,
    prov_adv: &ProviderAdvancedPrefs,
    history: &[NodeRecord],
    replay_ctx: &ReplayContext,
    store_enabled: bool,
) -> Option<ChainPlan> {
    let allow_chain = !core::mem::take(disable_chain_next_step) && prov_adv.use_stateful_chaining;
    let last_asst_ms = history
        .iter()
        .rev()
        .find(|n| n.role == bistre_protocol::NodeRole::Assistant)
        .map_or(0, |n| n.created_at_ms);
    let filtered = crate::turn_context::history_has_client_filter(&input.storage, &input.thread_id)
        || crate::goal::has_goal_chain_drift(&input.storage, &input.thread_id, last_asst_ms);
    allow_chain
        .then(|| {
            crate::replay_policy::chain_plan_guarded(history, replay_ctx, store_enabled, filtered)
        })
        .flatten()
}

fn build_tool_catalog_sync(
    input: &StepPrepInput,
    state: &mut StepPrepState,
    mut live_catalog: ActiveToolCatalog,
    mode: ThreadMode,
    history: &[NodeRecord],
    base_tokens: u64,
    ctx_window: Option<u64>,
) -> (ActiveToolCatalog, (u64, u64), Vec<String>) {
    if let Some(root) = &input.sandbox {
        live_catalog.workspace_root = Some(root.clone());
        live_catalog.workspace_roots = vec![root.clone()];
    }
    if live_catalog.workspace_root.is_some() {
        state
            .last_workspace_root
            .clone_from(&live_catalog.workspace_root);
    }
    let (mut catalog, branch_tokens, schema_tokens, notices) =
        state.frozen_prefix.build_step_tool_catalog(
            &input.storage,
            #[cfg(feature = "desktop-host")]
            &input.services.bg_tasks,
            &input.thread_id,
            &input.model,
            mode,
            history,
            base_tokens,
            ctx_window,
            live_catalog,
            &mut state.task_control_offered,
            &mut state.prune_offered,
        );
    mint_catalog_capability_sync(input, &mut catalog);
    (catalog, (branch_tokens, schema_tokens), notices)
}

fn mint_catalog_capability_sync(input: &StepPrepInput, catalog: &mut ActiveToolCatalog) {
    let turn_id = format!("{}:turn:{}", input.run_id, input.turn_step);
    match input.services.broker.mint_turn_capability(
        &input.storage,
        catalog,
        &input.thread_id,
        &input.run_id,
        turn_id,
        input.services.now_unix_ms(),
    ) {
        Ok(token) => catalog.capability_token = Some(token),
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "turn capability mint failed; tool execution will fail closed"
            );
            catalog.capability_token = None;
        }
    }
}
