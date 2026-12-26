//! Step preparation and budget reservation for [`super::engine_runs::DurableRun`].

use bistre_protocol::{
    BistreError, MoneyMicros, NodeRecord, SpendPurpose, ThreadMode, TrustPreset,
};

use super::engine_runs::{DurableRun, PreparedStep, StepPrep, TurnStepSnapshot};
use crate::agent_tools::ActiveToolCatalog;
use crate::compaction;
use crate::provider_prefs::{ProviderAdvancedPrefs, load_provider_overrides};
use crate::replay_policy::{ChainPlan, ReplayContext};
use crate::turn_context::{
    PromptBudget, TurnHistoryOptions, apply_media_fallbacks, history_open_permitted,
    load_thread_mode, maybe_fold_active_branch, project_turn_history_with_mode,
    reserve_paid_request, resolve_turn_tool_catalog_strict,
};
use crate::wallet::{SpendReservation, estimate_preflight_surcharge};

struct LoadedStep {
    mode: ThreadMode,
    history: Vec<NodeRecord>,
    prompt: String,
    base_tokens: u64,
    overrides: crate::provider_prefs::ProviderRequestOverrides,
}

impl DurableRun<'_> {
    fn ensure_turn_snapshot(
        &mut self,
    ) -> Result<&mut TurnStepSnapshot, (BistreError, Option<String>)> {
        let mode = self.map_fatal(load_thread_mode(self.storage, self.thread_id), false)?;
        let policy_revision = self.services.broker.current_revision();
        let needs_init = self
            .turn_snapshot
            .as_ref()
            .is_none_or(|s| s.mode != mode || s.policy_revision != policy_revision);
        if needs_init {
            let prov_adv =
                crate::provider_prefs::load_provider_advanced(self.storage, &self.provider.id);
            let snap = self.services.pricing.snapshot();
            let ctx_window = prov_adv
                .context_tokens(self.model, snap.lookup(&self.scope, self.model))
                .map(u64::from);
            let base_catalog = self.map_fatal(
                resolve_turn_tool_catalog_strict(self.storage, self.thread_id, mode),
                false,
            )?;
            let overrides = self.map_fatal(
                load_provider_overrides(self.storage, &self.provider.id),
                false,
            )?;
            self.turn_snapshot = Some(TurnStepSnapshot {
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
        self.turn_snapshot
            .as_mut()
            .ok_or_else(|| (crate::internal_err("turn_snapshot_missing"), None))
    }

    fn cached_tools_canonical(&mut self, tool_catalog: &ActiveToolCatalog) -> String {
        let key: Vec<String> = tool_catalog
            .canonical_schemas
            .iter()
            .filter_map(|s| {
                s.get("name")
                    .and_then(serde_json::Value::as_str)
                    .map(str::to_owned)
            })
            .collect();
        if let Some(snap) = self.turn_snapshot.as_mut() {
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

    pub(super) async fn prepare_step(&mut self) -> StepPrep {
        let (prov_adv, ctx_window, mode, overrides, base_catalog) =
            match self.ensure_turn_snapshot() {
                Ok(s) => (
                    s.prov_adv.clone(),
                    s.ctx_window,
                    s.mode,
                    s.overrides.clone(),
                    s.base_catalog.clone(),
                ),
                Err((err, run_id)) => return StepPrep::Fatal(err, run_id),
            };
        let mut loaded = match self
            .load_step_context(mode, overrides, &base_catalog, ctx_window)
            .await
        {
            Ok(v) => v,
            Err((err, run_id)) => return StepPrep::Fatal(err, run_id),
        };
        let (tool_catalog, tools_wire, (branch_tokens, schema_tokens)) =
            self.prepare_step_tools(base_catalog, &mut loaded, ctx_window);
        if !self.wait_shared_provider_backoff().await {
            return StepPrep::Cancelled;
        }
        let tools_canonical = self.cached_tools_canonical(&tool_catalog);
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
        let chain =
            self.resolve_fresh_chain_plan(&prov_adv, &loaded.history, &replay_ctx, store_enabled);
        let budget_tokens = self
            .cached_exact_step_tokens(
                &prov_adv,
                &loaded,
                &tool_catalog,
                &tools_wire,
                &replay_ctx,
                store_enabled,
            )
            .map_or((branch_tokens, schema_tokens), |exact| (exact, 0));
        let (reservation, surcharge_reservation, estimated_input_tokens) = match self
            .reserve_step_budget(&prov_adv, &loaded.history, &tool_catalog, budget_tokens)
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
            surcharge_reservation,
            hop_is_continuation: false,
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
        mode: ThreadMode,
        overrides: crate::provider_prefs::ProviderRequestOverrides,
        catalog: &ActiveToolCatalog,
        ctx_window: Option<u64>,
    ) -> Result<LoadedStep, (BistreError, Option<String>)> {
        let (st, tid) = (self.storage, self.thread_id);
        let (prompt, base_tokens) =
            self.frozen_prefix
                .resolve_system_prompt(st, tid, self.model, mode, self.system_prompt);
        let fold_res = maybe_fold_active_branch(
            st,
            tid,
            &self.current_parent_id,
            ctx_window,
            base_tokens,
            self.services.now_unix_ms(),
        );
        if let Some(committed_head) = self.map_fatal(fold_res, false)? {
            committed_head
                .to_hex()
                .as_str()
                .clone_into(&mut self.current_parent_id);
        }
        let opts = TurnHistoryOptions {
            keep_assistant_tail: core::mem::take(&mut self.resume_paused),
            history_open_available: None,
            history_open_permitted: Some(history_open_permitted(catalog)),
        };
        let p = project_turn_history_with_mode(st, tid, &self.current_parent_id, mode, opts);
        let mut history = self.map_fatal(p, false)?;
        crate::media_wire::carry_generated_media(&mut history, self.reads);
        apply_media_fallbacks(st, self.services, self.provider, self.reads, &mut history).await;
        Ok(LoadedStep {
            mode,
            history,
            prompt,
            base_tokens,
            overrides,
        })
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

    fn cached_exact_step_tokens(
        &self,
        prov_adv: &ProviderAdvancedPrefs,
        loaded: &LoadedStep,
        tool_catalog: &ActiveToolCatalog,
        tools_wire: &[serde_json::Value],
        replay_ctx: &ReplayContext,
        store_enabled: bool,
    ) -> Option<u64> {
        if self.services.exact_token_cache.is_empty() {
            return None;
        }
        let tools_on = tool_catalog.trust_preset != TrustPreset::Off;
        let capped = crate::turn_context::spending_capped(self.storage, self.thread_id);
        let opts = crate::providers::StreamRequestOptions {
            replay_ctx: Some(replay_ctx),
            tools_wire: (!tools_wire.is_empty()).then_some(tools_wire),
            store: store_enabled,
            private_requests: self.stateless_default,
            allow_insecure_http: prov_adv.allow_insecure_http,
            anthropic_cache_1h: prov_adv.anthropic_cache_1h,
            anthropic_server_compaction: prov_adv.enable_server_compaction,
            endpoint_path: prov_adv.endpoint_path.as_deref(),
            auth_mode: prov_adv.auth_mode,
            extra_headers: loaded.overrides.headers.clone(),
            extra_body_fields: loaded.overrides.body_fields.clone(),
            reads: self.reads,
            provider_tools: crate::turn_context::provider_tools_on(
                self.storage,
                self.thread_id,
                prov_adv,
                tools_on,
            ),
            paid_tools: crate::paid_tools::paid_tools(
                prov_adv,
                self.provider.dialect,
                self.model_rates.as_ref(),
                tools_on,
                capped,
            ),
            model_supports_reasoning: self.model_rates.as_ref().and_then(|r| r.reasoning),
            model_max_output: self.model_rates.as_ref().and_then(|r| r.max_output_tokens),
            ..crate::providers::StreamRequestOptions::default()
        };
        crate::providers::token_count::lookup_cached_input_tokens(
            &self.services.exact_token_cache,
            self.provider,
            self.model,
            &loaded.prompt,
            &loaded.history,
            &self.gen_params,
            Some(&self.services.data_dir),
            &opts,
        )
    }

    pub(super) async fn reserve_step_budget(
        &self,
        prov_adv: &ProviderAdvancedPrefs,
        history: &[NodeRecord],
        tool_catalog: &ActiveToolCatalog,
        (branch_tokens, schema_tokens): (u64, u64),
    ) -> Result<
        (Option<SpendReservation>, Option<SpendReservation>, u64),
        (BistreError, Option<String>),
    > {
        if self.is_local {
            return Ok((None, None, 0));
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
        let surcharge_res =
            self.reserve_preflight_surcharge(prov_adv, tool_catalog, schema_tokens)?;
        Ok((
            Some(base_res),
            surcharge_res,
            base_est.saturating_add(schema_tokens),
        ))
    }

    fn reserve_preflight_surcharge(
        &self,
        prov_adv: &ProviderAdvancedPrefs,
        tool_catalog: &ActiveToolCatalog,
        schema_tokens: u64,
    ) -> Result<Option<SpendReservation>, (BistreError, Option<String>)> {
        let Some(rates) = self.model_rates.as_ref() else {
            return Ok(None);
        };
        let paid_tools = crate::paid_tools::paid_tools(
            prov_adv,
            self.provider.dialect,
            Some(rates),
            tool_catalog.trust_preset != TrustPreset::Off,
            crate::turn_context::spending_capped(self.storage, self.thread_id),
        );
        // `reserve_paid_request` already applied `tier_reserve_bps(service_tier)` to base input tokens.
        let surcharge = estimate_preflight_surcharge(
            rates,
            0,
            schema_tokens,
            paid_tools,
            prov_adv.service_tier,
        );
        if surcharge <= MoneyMicros::ZERO {
            return Ok(None);
        }
        let extra = self.map_fatal(
            SpendReservation::reserve_capped(
                self.storage,
                Some(self.thread_id),
                self.provider.id.clone(),
                self.model.to_owned(),
                Some(surcharge),
                SpendPurpose::Chat,
            ),
            true,
        )?;
        Ok(Some(extra))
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
        let (mut catalog, branch_tokens, schema_tokens, notices) =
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
        let turn_id = format!("{}:turn:{}", self.run_id, self.last_ui_step_index);
        match self.services.broker.mint_turn_capability(
            self.storage,
            &catalog,
            self.thread_id,
            self.run_id,
            turn_id,
            self.services.now_unix_ms(),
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
        (catalog, (branch_tokens, schema_tokens), notices)
    }
}
