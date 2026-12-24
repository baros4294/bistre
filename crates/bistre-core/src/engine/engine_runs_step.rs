//! Step preparation, continuation materialization, and budget reservation for
//! [`super::engine_runs::DurableRun`].

use bistre_protocol::{
    BistreError, MoneyMicros, NodeRecord, SpendPurpose, ThreadMode, TrustPreset,
};

use super::engine_runs::{DurableRun, PreparedStep, StepPrep};
use crate::agent_tools::ActiveToolCatalog;
use crate::engine::continuation_plan::{ContinuationPlan, ContinuationTier};
use crate::engine::run_machine::RunMachineState;
use crate::engine::run_machine::continuation::ContinuationDispatch;
use crate::engine::run_machine::transitions::apply_run_metadata_update;
use crate::events::note_write;
use crate::provider_prefs::{ProviderAdvancedPrefs, load_provider_overrides};
use crate::replay_policy::{ChainPlan, ReplayContext};
use crate::turn_context::{
    PromptBudget, TurnHistoryOptions, apply_media_fallbacks, history_open_permitted,
    load_thread_mode, near_context_limit, project_turn_history_with_frontier, reserve_paid_request,
    resolve_turn_tool_catalog_strict, utc_day_start_unix_ms, utc_now_unix_ms,
};
use crate::wallet::{SpendReservation, estimate_preflight_surcharge};
use crate::{AgentRunUpdate, compaction};

struct LoadedStep {
    mode: ThreadMode,
    history: Vec<NodeRecord>,
    prompt: String,
    base_tokens: u64,
    overrides: crate::provider_prefs::ProviderRequestOverrides,
}

impl DurableRun<'_> {
    pub(super) async fn prepare_step(
        &mut self,
        state: &RunMachineState,
        pending_continuation: Option<ContinuationPlan>,
    ) -> StepPrep {
        let prov_adv =
            crate::provider_prefs::load_provider_advanced(self.storage, &self.provider.id);
        let snap = self.services.pricing.snapshot();
        let ctx_window = prov_adv
            .context_tokens(self.model, snap.lookup(&self.scope, self.model))
            .map(u64::from);
        let (mut loaded, base_catalog) = match self.load_step_context(ctx_window).await {
            Ok(v) => v,
            Err((err, run_id)) => return StepPrep::Fatal(err, run_id),
        };
        let (tool_catalog, tools_wire, (mut branch_tokens, schema_tokens)) =
            self.prepare_step_tools(base_catalog, &mut loaded, ctx_window);
        let total_tokens = branch_tokens.saturating_add(schema_tokens);
        if self.accumulated_res.is_none()
            && self.maybe_precompact(state.step_index, ctx_window, total_tokens)
        {
            return StepPrep::PreCompacted;
        }
        if !self.wait_shared_provider_backoff().await {
            return StepPrep::Cancelled;
        }
        let tools_canonical = tool_catalog.canonical_json();
        let replay_ctx = ReplayContext::new(
            self.provider.dialect,
            &self.provider.id,
            self.model,
            &loaded.prompt,
            &tools_canonical,
            Some(self.thread_id),
        );
        let store_enabled = crate::provider_prefs::stores_on_server(
            self.stateless_default,
            self.provider.use_server_state_cache,
        );
        let (active_continuation_plan, continuation_dispatch, hop_is_continuation, chain) = self
            .plan_and_resolve_chain(
                state,
                pending_continuation,
                &prov_adv,
                ctx_window,
                &mut loaded.history,
                (&mut branch_tokens, schema_tokens),
                &replay_ctx,
                store_enabled,
            );
        let (reservation, extra_reservations, estimated_input_tokens) = match self
            .reserve_step_budget(
                &prov_adv,
                &loaded.history,
                &tool_catalog,
                (branch_tokens, schema_tokens),
            )
            .await
        {
            Ok(v) => v,
            Err((err, run_id)) => return StepPrep::Fatal(err, run_id),
        };
        StepPrep::Ready(Box::new(PreparedStep {
            prov_adv,
            prov_overrides: loaded.overrides,
            ctx_window,
            effective_system_prompt: loaded.prompt,
            history: loaded.history,
            step_gen_params: self.gen_params.clone(),
            tool_catalog,
            tools_wire,
            replay_ctx,
            store_enabled,
            chain,
            estimated_input_tokens,
            reservation,
            extra_reservations,
            active_continuation_plan,
            continuation_dispatch,
            hop_is_continuation,
        }))
    }

    fn prepare_step_tools(
        &mut self,
        base_catalog: ActiveToolCatalog,
        loaded: &mut LoadedStep,
        ctx_window: Option<u64>,
    ) -> (ActiveToolCatalog, Vec<serde_json::Value>, (u64, u64)) {
        let (tool_catalog, (mut branch_tokens, schema_tokens), tool_notices) =
            self.build_tool_catalog(base_catalog, loaded, ctx_window);
        let tools_wire = tool_catalog.wire_tools_for_dialect(self.provider.dialect);
        let delta = self.frozen_prefix.inject_trailing_context(
            self.storage,
            self.thread_id,
            self.model,
            &tool_notices,
            &mut loaded.history,
        );
        branch_tokens = branch_tokens.saturating_add(delta);
        self.inject_step_goal_reminder(
            loaded,
            tool_catalog.trust_preset,
            &tools_wire,
            &mut branch_tokens,
        );
        (tool_catalog, tools_wire, (branch_tokens, schema_tokens))
    }

    fn map_fatal<T>(
        &self,
        res: bistre_protocol::BistreResult<T>,
        with_run_id: bool,
    ) -> Result<T, (BistreError, Option<String>)> {
        res.map_err(|err| (err, with_run_id.then(|| self.run_id.to_owned())))
    }

    fn cache_ratio_permille(&self) -> u64 {
        crate::registry::effective_cache_ratio_permille(self.model_rates.as_ref(), self.is_local)
    }

    fn inject_step_goal_reminder(
        &self,
        loaded: &mut LoadedStep,
        trust_preset: TrustPreset,
        tools_wire: &[serde_json::Value],
        branch_tokens: &mut u64,
    ) {
        let len_before = loaded.history.len();
        let replaced_tokens = loaded
            .history
            .last()
            .filter(|n| crate::goal::is_goal_reminder(n))
            .map(|n| compaction::estimate_node_tokens_for_model(n, Some(self.model)));
        if !crate::goal::inject_goal_reminder(
            self.storage,
            self.thread_id,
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
            let delta = compaction::estimate_history_tokens_for_model(added, Some(self.model));
            *branch_tokens = branch_tokens.saturating_add(delta);
        } else if let (Some(old), Some(last)) = (replaced_tokens, loaded.history.last()) {
            let new_t = compaction::estimate_node_tokens_for_model(last, Some(self.model));
            *branch_tokens = branch_tokens.saturating_sub(old).saturating_add(new_t);
        }
    }

    async fn load_step_context(
        &mut self,
        ctx_window: Option<u64>,
    ) -> Result<(LoadedStep, ActiveToolCatalog), (BistreError, Option<String>)> {
        let (st, tid) = (self.storage, self.thread_id);
        let mode = self.map_fatal(load_thread_mode(st, tid), false)?;
        let catalog = self.map_fatal(resolve_turn_tool_catalog_strict(st, tid, mode), false)?;
        let overrides = self.map_fatal(load_provider_overrides(st, &self.provider.id), false)?;
        let r = self
            .frozen_prefix
            .resolve_system_prompt(st, tid, mode, self.system_prompt);
        let (prompt, base_tokens) = self.map_fatal(r, false)?;
        let opts = TurnHistoryOptions {
            keep_assistant_tail: core::mem::take(&mut self.resume_paused),
            is_continuing: self.accumulated_res.is_some(),
            ctx_window,
            base_tokens,
            cache_ratio_permille: self.cache_ratio_permille(),
            history_open_available: None,
            history_open_permitted: Some(history_open_permitted(&catalog)),
        };
        let p = project_turn_history_with_frontier(
            st,
            tid,
            &self.current_parent_id,
            mode,
            opts,
            &mut self.compaction_frontier,
        );
        let mut history = self.map_fatal(p, false)?;
        crate::media_wire::carry_generated_media(&mut history, self.reads);
        apply_media_fallbacks(st, self.services, self.provider, self.reads, &mut history).await;
        let loaded = LoadedStep {
            mode,
            history,
            prompt,
            base_tokens,
            overrides,
        };
        Ok((loaded, catalog))
    }

    #[expect(
        clippy::too_many_arguments,
        reason = "Evaluates ContinuationPlan strictly before chain_plan_guarded."
    )]
    fn plan_and_resolve_chain(
        &mut self,
        state: &RunMachineState,
        pending: Option<ContinuationPlan>,
        prov_adv: &ProviderAdvancedPrefs,
        ctx_window: Option<u64>,
        history: &mut Vec<NodeRecord>,
        (branch_tokens, schema_tokens): (&mut u64, u64),
        replay_ctx: &ReplayContext,
        store_enabled: bool,
    ) -> (
        Option<ContinuationPlan>,
        ContinuationDispatch,
        bool,
        Option<ChainPlan>,
    ) {
        if let Some(ref acc) = self.accumulated_res {
            let fallback = crate::run_commit::fallback_origin(
                self.provider,
                self.model,
                replay_ctx.system_hash.clone(),
                replay_ctx.tools_hash.clone(),
            );
            let reason = state
                .incomplete_reason
                .unwrap_or(crate::continuation::IncompleteReason::StreamInterrupted);
            let can_chain = prov_adv.use_stateful_chaining
                && !self.disable_chain_next_step
                && acc.origin.as_ref().is_none_or(|o| *o == fallback);
            let rem = ctx_window
                .map(|win| win.saturating_sub(branch_tokens.saturating_add(schema_tokens)));
            let inputs = self.continuation_inputs(
                state,
                acc,
                reason,
                prov_adv,
                (
                    state.auto_continue_count.saturating_sub(1),
                    store_enabled,
                    rem,
                    can_chain,
                ),
            );
            let (plan, dispatch, hop_is_continuation, tier_chain, delta) =
                crate::engine::run_machine::continuation::resolve_accumulated_continuation(
                    &inputs,
                    pending,
                    &fallback,
                    self.thread_id,
                    utc_now_unix_ms(),
                    history,
                );
            if plan.tier == ContinuationTier::Tier1DCleanRetry {
                self.clear_abandoned_wal_retry();
                return (Some(plan), dispatch, false, None);
            }
            *branch_tokens = branch_tokens.saturating_add(delta);
            return (Some(plan), dispatch, hop_is_continuation, tier_chain);
        }
        let chain = self.resolve_fresh_chain_plan(prov_adv, history, replay_ctx, store_enabled);
        (None, ContinuationDispatch::None, false, chain)
    }

    fn resolve_fresh_chain_plan(
        &mut self,
        prov_adv: &ProviderAdvancedPrefs,
        history: &[NodeRecord],
        replay_ctx: &ReplayContext,
        store_enabled: bool,
    ) -> Option<ChainPlan> {
        let allow_chain =
            !core::mem::take(&mut self.disable_chain_next_step) && prov_adv.use_stateful_chaining;
        let last_asst_ms = history
            .iter()
            .rev()
            .find(|n| n.role == bistre_protocol::NodeRole::Assistant)
            .map_or(0, |n| n.created_at_ms);
        let filtered = crate::turn_context::history_has_client_filter(self.storage, self.thread_id)
            || crate::goal::has_goal_chain_drift(self.storage, self.thread_id, last_asst_ms);
        allow_chain
            .then(|| {
                crate::replay_policy::chain_plan_guarded(
                    history,
                    replay_ctx,
                    store_enabled,
                    filtered,
                )
            })
            .flatten()
    }

    pub(super) fn can_compact(&self, step_index: u32) -> bool {
        self.compaction_count < 3
            && self
                .last_compaction_step
                .is_none_or(|last| step_index.saturating_sub(last) >= 2)
    }

    pub(super) fn record_compaction(&mut self, step_index: u32) {
        self.compaction_count = self.compaction_count.saturating_add(1);
        self.last_compaction_step = Some(step_index);
    }

    fn clear_abandoned_wal_retry(&mut self) {
        self.reset_turn_wal();
        let patch = AgentRunUpdate {
            partial_text_buffer: Some(String::new()),
            ..AgentRunUpdate::default()
        };
        let r = apply_run_metadata_update(self.storage, self.run_id, patch);
        note_write("agent_run_clear_abandoned_wal", r);
        self.accumulated_res = None;
    }

    pub(super) fn compact_branch_auto(&mut self, ctx_window: Option<u64>, warn_ctx: &str) -> bool {
        let req = compaction::CompactionRequest::auto(
            self.thread_id,
            &self.current_parent_id,
            ctx_window,
            self.cache_ratio_permille(),
            self.events_tx,
        );
        let Some(summary) = crate::events::ok_or_warn(
            compaction::CompactionService::compact(self.storage, req),
            warn_ctx,
        ) else {
            return false;
        };
        self.compaction_frontier = None;
        self.current_parent_id = summary.id;
        true
    }

    pub(super) fn maybe_precompact(
        &mut self,
        step_index: u32,
        ctx_window: Option<u64>,
        estimated_tokens: u64,
    ) -> bool {
        let Some(ctx_limit) = ctx_window.filter(|_| self.can_compact(step_index)) else {
            return false;
        };
        let est = estimated_tokens.max(self.last_ctx_tokens);
        if !near_context_limit(self.storage, est, ctx_limit) {
            return false;
        }
        if !self.compact_branch_auto(Some(ctx_limit), "proactive compaction skipped") {
            return false;
        }
        self.record_compaction(step_index);
        self.last_ctx_tokens = 0;
        true
    }

    async fn reserve_step_budget(
        &self,
        prov_adv: &ProviderAdvancedPrefs,
        history: &[NodeRecord],
        tool_catalog: &ActiveToolCatalog,
        (branch_tokens, schema_tokens): (u64, u64),
    ) -> Result<(Option<SpendReservation>, Vec<SpendReservation>, u64), (BistreError, Option<String>)>
    {
        if self.is_local {
            return Ok((None, Vec::new(), 0));
        }
        let res = reserve_paid_request(
            self.storage,
            self.services,
            self.thread_id,
            self.provider,
            prov_adv,
            self.model,
            PromptBudget::Tokens(branch_tokens),
            history,
            SpendPurpose::Chat,
        )
        .await;
        let (base_res, base_est) = self.map_fatal(res, true)?;
        let extra =
            self.reserve_preflight_surcharge(prov_adv, tool_catalog, base_est, schema_tokens)?;
        Ok((
            Some(base_res),
            extra,
            base_est.saturating_add(schema_tokens),
        ))
    }

    fn reserve_preflight_surcharge(
        &self,
        prov_adv: &ProviderAdvancedPrefs,
        tool_catalog: &ActiveToolCatalog,
        base_est: u64,
        schema_tokens: u64,
    ) -> Result<Vec<SpendReservation>, (BistreError, Option<String>)> {
        let Some(rates) = self.model_rates.as_ref() else {
            return Ok(Vec::new());
        };
        let paid_tools = crate::paid_tools::paid_tools(
            prov_adv,
            self.provider.dialect,
            Some(rates),
            tool_catalog.trust_preset != TrustPreset::Off,
            crate::turn_context::spending_capped(self.storage, self.thread_id),
        );
        let surcharge = estimate_preflight_surcharge(
            rates,
            base_est,
            schema_tokens,
            paid_tools,
            prov_adv.service_tier,
        );
        if surcharge <= MoneyMicros::ZERO {
            return Ok(Vec::new());
        }
        let ceiling = self
            .map_fatal(self.storage.load_settings(), true)?
            .wallet_daily_ceiling_micros;
        let extra = self.map_fatal(
            SpendReservation::reserve(
                self.storage,
                Some(self.thread_id.to_owned()),
                self.provider.id.clone(),
                self.model.to_owned(),
                surcharge,
                ceiling,
                utc_day_start_unix_ms(),
            ),
            true,
        )?;
        Ok(vec![extra])
    }

    fn build_tool_catalog(
        &mut self,
        mut live_catalog: ActiveToolCatalog,
        loaded: &LoadedStep,
        ctx_window: Option<u64>,
    ) -> (ActiveToolCatalog, (u64, u64), Vec<String>) {
        if let Some(root) = &self.run_policy.sandbox {
            live_catalog.workspace_root = Some(root.clone());
            live_catalog.workspace_roots = vec![root.clone()];
        }
        if live_catalog.workspace_root.is_some() {
            self.last_workspace_root
                .clone_from(&live_catalog.workspace_root);
        }
        let (catalog, branch_tokens, schema_tokens, notices) =
            self.frozen_prefix.build_step_tool_catalog(
                self.storage,
                &self.services.bg_tasks,
                self.thread_id,
                self.model,
                loaded.mode,
                &loaded.history,
                loaded.base_tokens,
                ctx_window,
                live_catalog,
                &mut self.task_control_offered,
                &mut self.prune_offered,
            );
        (catalog, (branch_tokens, schema_tokens), notices)
    }
}
