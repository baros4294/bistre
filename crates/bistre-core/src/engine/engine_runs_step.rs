//! Step preparation, continuation materialization, and budget reservation for
//! [`super::engine_runs::DurableRun`].

use bistre_protocol::{MoneyMicros, NodeRecord, SpendPurpose, ThreadMode, TrustPreset};

use super::engine_runs::{DurableRun, PreparedStep, StepPrep};
use crate::agent_tools::ActiveToolCatalog;
use crate::continuation::{IncompleteReason, MAX_AUTO_CONTINUATIONS};
use crate::engine::continuation_plan::{ContinuationInputs, ContinuationPlan, ContinuationTier};
use crate::engine::run_machine::continuation::{
    ContinuationDispatch, materialize_continuation_dispatch, plan_hop_continuation,
};
use crate::events::note_write;
use crate::provider_prefs::ProviderAdvancedPrefs;
use crate::replay_policy::{ChainPlan, ReplayContext, TurnOriginMeta};
use crate::turn_context::{
    PromptBudget, TurnHistoryOptions, build_frozen_system_prompt, compact_before_send,
    history_open_permitted, load_thread_mode, near_context_limit, project_turn_history_with_mode,
    reserve_paid_request, resolve_turn_tool_catalog_strict, utc_day_start_unix_ms, utc_now_unix_ms,
};
use crate::wallet::{SpendReservation, estimate_preflight_tool_and_tier_surcharge};
use crate::{AgentRunUpdate, compaction};

#[derive(Clone, Copy)]
struct StepTokenEstimate {
    branch_tokens: u64,
    schema_tokens: u64,
}

impl StepTokenEstimate {
    const fn total(self) -> u64 {
        self.branch_tokens.saturating_add(self.schema_tokens)
    }
}

struct LoadedStep {
    mode: ThreadMode,
    history: Vec<NodeRecord>,
    prompt: String,
    base_tokens: u64,
    overrides: crate::provider_prefs::ProviderRequestOverrides,
}

impl DurableRun<'_> {
    pub(super) async fn prepare_step(&mut self) -> StepPrep {
        let prov_adv =
            crate::provider_prefs::load_provider_advanced(self.storage, &self.provider.id);
        let snap = self.services.pricing.snapshot();
        let ctx_window = prov_adv
            .context_tokens(self.model, snap.lookup(&self.scope, self.model))
            .map(u64::from);
        let Some((mut loaded, base_catalog)) = self.load_step_context(ctx_window).await else {
            return StepPrep::Stop;
        };
        let (tool_catalog, mut token_est) =
            self.build_tool_catalog(base_catalog, &loaded, ctx_window);
        let tools_wire = tool_catalog.wire_tools_for_dialect(self.provider.dialect);
        let tools_canonical = tool_catalog.canonical_json();
        // Inject dynamic `[Goal for this chat]` OUTSIDE `frozen_system_prompt` so `system_hash`
        // and provider KV prefixes remain immutable (`PM-P1-12`, `D4-4`).
        self.inject_step_goal_reminder(
            &mut loaded,
            tool_catalog.trust_preset,
            &tools_wire,
            &mut token_est,
        );
        if self.accumulated_res.is_none() && self.maybe_precompact(ctx_window, token_est.total()) {
            return StepPrep::RetryLoop;
        }
        if !self.wait_shared_provider_backoff().await {
            return StepPrep::Stop;
        }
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
                &prov_adv,
                ctx_window,
                &mut loaded.history,
                &mut token_est,
                &replay_ctx,
                store_enabled,
            );
        let Some((reservation, extra_reservations, estimated_input_tokens)) = self
            .reserve_step_budget(&prov_adv, &loaded.history, &tool_catalog, token_est)
            .await
        else {
            return StepPrep::Stop;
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

    fn ok_or_fatal<T>(
        &mut self,
        res: bistre_protocol::BistreResult<T>,
        with_run_id: bool,
    ) -> Option<T> {
        match res {
            Ok(v) => Some(v),
            Err(err) => {
                let run_id = with_run_id.then(|| self.run_id.to_owned());
                self.emit_fatal(err, run_id);
                None
            }
        }
    }

    fn inject_step_goal_reminder(
        &self,
        loaded: &mut LoadedStep,
        trust_preset: TrustPreset,
        tools_wire: &[serde_json::Value],
        token_est: &mut StepTokenEstimate,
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
            token_est.branch_tokens = token_est.branch_tokens.saturating_add(delta);
        } else if let (Some(old), Some(last)) = (replaced_tokens, loaded.history.last()) {
            let new_t = compaction::estimate_node_tokens_for_model(last, Some(self.model));
            token_est.branch_tokens = token_est
                .branch_tokens
                .saturating_sub(old)
                .saturating_add(new_t);
        }
    }

    async fn load_step_context(
        &mut self,
        ctx_window: Option<u64>,
    ) -> Option<(LoadedStep, ActiveToolCatalog)> {
        let mode = self.ok_or_fatal(load_thread_mode(self.storage, self.thread_id), false)?;
        let catalog = self.ok_or_fatal(
            resolve_turn_tool_catalog_strict(self.storage, self.thread_id, mode),
            false,
        )?;
        let overrides = self.ok_or_fatal(
            crate::provider_prefs::load_provider_overrides(self.storage, &self.provider.id),
            false,
        )?;
        let (prompt, base_tokens) = match &self.frozen_system_prompt {
            Some((m, cached, tokens)) if *m == mode => (cached.clone(), *tokens),
            _ => {
                let prompt = self.ok_or_fatal(
                    build_frozen_system_prompt(
                        self.storage,
                        self.thread_id,
                        mode,
                        self.system_prompt,
                    ),
                    false,
                )?;
                let base_tokens = compaction::estimate_tokens_for_text(&prompt);
                self.frozen_system_prompt = Some((mode, prompt.clone(), base_tokens));
                (prompt, base_tokens)
            }
        };
        let opts = TurnHistoryOptions {
            keep_assistant_tail: core::mem::take(&mut self.resume_paused),
            is_continuing: self.accumulated_res.is_some(),
            ctx_window,
            base_tokens,
            cache_ratio_permille: 100,
            history_open_available: None,
            history_open_permitted: Some(history_open_permitted(&catalog)),
        };
        let mut history = self.ok_or_fatal(
            project_turn_history_with_mode(
                self.storage,
                self.thread_id,
                &self.current_parent_id,
                mode,
                opts,
            ),
            false,
        )?;
        crate::media_wire::carry_generated_media(&mut history, self.reads);
        crate::turn_context::apply_media_fallbacks(
            self.storage,
            self.services,
            self.provider,
            self.reads,
            &mut history,
        )
        .await;
        let loaded = LoadedStep {
            mode,
            history,
            prompt,
            base_tokens,
            overrides,
        };
        Some((loaded, catalog))
    }

    #[expect(
        clippy::too_many_arguments,
        reason = "Evaluates ContinuationPlan strictly before chain_plan_guarded."
    )]
    fn plan_and_resolve_chain(
        &mut self,
        prov_adv: &ProviderAdvancedPrefs,
        ctx_window: Option<u64>,
        history: &mut Vec<NodeRecord>,
        token_est: &mut StepTokenEstimate,
        replay_ctx: &ReplayContext,
        store_enabled: bool,
    ) -> (
        Option<ContinuationPlan>,
        ContinuationDispatch,
        bool,
        Option<ChainPlan>,
    ) {
        if let Some(ref acc) = self.accumulated_res {
            let remaining_context_tokens =
                ctx_window.map(|win| win.saturating_sub(token_est.total()));
            let fallback_origin = TurnOriginMeta {
                dialect: self.provider.dialect,
                provider_id: self.provider.id.clone(),
                model_id: self.model.to_owned(),
                system_hash: replay_ctx.system_hash.clone(),
                tools_hash: replay_ctx.tools_hash.clone(),
            };
            let plan = self.pending_continuation_plan.take().unwrap_or_else(|| {
                plan_hop_continuation(&ContinuationInputs {
                    dialect: self.provider.dialect,
                    is_openrouter: bistre_protocol::dialect::is_openrouter_base(
                        &self.provider.base_url,
                    ),
                    store_enabled,
                    background_long_decode: prov_adv.background_long_decode,
                    acc,
                    reason: self
                        .incomplete_reason
                        .unwrap_or(IncompleteReason::StreamInterrupted),
                    auto_continue_count: self.auto_continue_count.saturating_sub(1),
                    max_auto_continuations: MAX_AUTO_CONTINUATIONS,
                    short_retry_count: self.short_retry_count,
                    remaining_context_tokens,
                    can_use_server_chain: prov_adv.use_stateful_chaining
                        && !self.disable_chain_next_step
                        && acc.origin.as_ref().is_none_or(|o| *o == fallback_origin),
                    server_id: acc.provider_response_id.as_deref(),
                })
            });
            if plan.tier == ContinuationTier::Tier1DCleanRetry {
                self.clear_abandoned_wal_retry();
                return (
                    Some(plan),
                    ContinuationDispatch::Tier1DCleanRetry,
                    false,
                    None,
                );
            }
            let len_before = history.len();
            let dispatch = materialize_continuation_dispatch(
                history,
                self.thread_id,
                acc,
                &plan,
                &fallback_origin,
                utc_now_unix_ms(),
            );
            if let Some(added) = history.get(len_before..) {
                let delta = compaction::estimate_history_tokens_for_model(added, Some(self.model));
                token_est.branch_tokens = token_est.branch_tokens.saturating_add(delta);
            }
            let hop_is_continuation = dispatch.is_continuation_hop();
            let tier_chain = dispatch.clone().into_chain_plan();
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

    pub(super) fn can_compact(&self) -> bool {
        const MAX_RUN_COMPACTIONS: u8 = 3;
        const MIN_COMPACTION_STEP_SPACING: u32 = 2;
        if self.compaction_count >= MAX_RUN_COMPACTIONS {
            return false;
        }
        if let Some(last) = self.last_compaction_step
            && self.step_index.saturating_sub(last) < MIN_COMPACTION_STEP_SPACING
        {
            return false;
        }
        true
    }

    pub(super) fn record_compaction(&mut self) {
        self.compaction_count = self.compaction_count.saturating_add(1);
        self.last_compaction_step = Some(self.step_index);
    }

    fn clear_abandoned_wal_retry(&mut self) {
        self.short_retry_count = self.short_retry_count.saturating_add(1);
        self.reset_turn_wal();
        let patch = AgentRunUpdate {
            partial_text_buffer: Some(String::new()),
            ..AgentRunUpdate::default()
        };
        note_write(
            "agent_run_clear_abandoned_wal",
            crate::engine::run_machine::transitions::apply_run_metadata_update(
                self.storage,
                self.run_id,
                patch,
            ),
        );
        self.accumulated_res = None;
    }

    fn maybe_precompact(&mut self, ctx_window: Option<u64>, estimated_tokens: u64) -> bool {
        if !self.can_compact() {
            return false;
        }
        let Some(ctx_limit) = ctx_window else {
            return false;
        };
        let est = estimated_tokens.max(self.last_ctx_tokens);
        if !near_context_limit(self.storage, est, ctx_limit) {
            return false;
        }
        self.record_compaction();
        let Some(id) = compact_before_send(
            self.storage,
            self.events_tx,
            self.thread_id,
            &self.current_parent_id,
        ) else {
            return false;
        };
        self.current_parent_id = id;
        true
    }

    async fn reserve_step_budget(
        &mut self,
        prov_adv: &ProviderAdvancedPrefs,
        history: &[NodeRecord],
        tool_catalog: &ActiveToolCatalog,
        token_est: StepTokenEstimate,
    ) -> Option<(Option<SpendReservation>, Vec<SpendReservation>, u64)> {
        if self.is_local {
            return Some((None, Vec::new(), 0));
        }
        let res = reserve_paid_request(
            self.storage,
            self.services,
            self.thread_id,
            self.provider,
            prov_adv,
            self.model,
            PromptBudget::Tokens(token_est.branch_tokens),
            history,
            SpendPurpose::Chat,
        )
        .await;
        let (base_res, base_est) = self.ok_or_fatal(res, true)?;
        let extra = self.reserve_preflight_surcharge(
            prov_adv,
            tool_catalog,
            base_est,
            token_est.schema_tokens,
        )?;
        let total = base_est.saturating_add(token_est.schema_tokens);
        Some((Some(base_res), extra, total))
    }

    fn reserve_preflight_surcharge(
        &mut self,
        prov_adv: &ProviderAdvancedPrefs,
        tool_catalog: &ActiveToolCatalog,
        base_est: u64,
        schema_tokens: u64,
    ) -> Option<Vec<SpendReservation>> {
        let Some(rates) = self.model_rates.as_ref() else {
            return Some(Vec::new());
        };
        let paid_tools = crate::paid_tools::paid_tools(
            prov_adv,
            self.provider.dialect,
            Some(rates),
            tool_catalog.trust_preset != TrustPreset::Off,
            crate::turn_context::spending_capped(self.storage, self.thread_id),
        );
        let surcharge = estimate_preflight_tool_and_tier_surcharge(
            rates,
            base_est,
            schema_tokens,
            paid_tools,
            prov_adv.service_tier,
        );
        if surcharge <= MoneyMicros::ZERO {
            return Some(Vec::new());
        }
        let ceiling = self
            .ok_or_fatal(self.storage.load_settings(), true)?
            .wallet_daily_ceiling_micros;
        let extra = self.ok_or_fatal(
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
        Some(vec![extra])
    }

    fn build_tool_catalog(
        &mut self,
        mut catalog: ActiveToolCatalog,
        loaded: &LoadedStep,
        ctx_window: Option<u64>,
    ) -> (ActiveToolCatalog, StepTokenEstimate) {
        if let Some(root) = &self.run_policy.sandbox {
            catalog.workspace_root = Some(root.clone());
            catalog.workspace_roots = vec![root.clone()];
        }
        if catalog.workspace_root.is_some() {
            self.last_workspace_root.clone_from(&catalog.workspace_root);
        }
        crate::agent_tools::offer_turn_tools(
            &mut catalog,
            self.storage,
            self.thread_id,
            loaded.mode,
            &loaded.history,
        );
        let hist_tokens =
            compaction::estimate_history_tokens_for_model(&loaded.history, Some(self.model));
        let mut token_est = StepTokenEstimate {
            branch_tokens: loaded.base_tokens.saturating_add(hist_tokens),
            schema_tokens: catalog.schema_tokens(Some(self.model)),
        };
        let schemas_before = catalog.canonical_schemas.len();
        crate::agent_tools::offer_dynamic_turn_tools(
            &mut catalog,
            &self.services.bg_tasks,
            self.thread_id,
            loaded.mode,
            token_est.total(),
            ctx_window,
            &mut self.task_control_offered,
            &mut self.prune_offered,
        );
        let added = catalog
            .canonical_schemas
            .get(schemas_before..)
            .unwrap_or_default();
        token_est.schema_tokens = added.iter().fold(token_est.schema_tokens, |acc, s| {
            acc.saturating_add(crate::context_breakdown::tool_schema_tokens(
                s,
                Some(self.model),
            ))
        });
        (catalog, token_est)
    }
}
