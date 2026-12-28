//! Step preparation and budget reservation for [`super::engine_runs::DurableRun`].

use bistre_protocol::{BistreError, NodeRecord, ThreadMode, TrustPreset};

use super::engine_runs::{DurableRun, PreparedStep, StepPrep, StepStreamPrefs, TurnStepSnapshot};
use crate::agent_tools::ActiveToolCatalog;
use crate::compaction;
use crate::provider_prefs::{ProviderAdvancedPrefs, load_provider_overrides};
use crate::replay_policy::{ChainPlan, ReplayContext};
use crate::turn_context::{
    TurnHistoryOptions, apply_media_fallbacks, history_open_permitted, load_thread_mode,
    maybe_fold_active_branch, project_turn_history_with_mode, resolve_turn_tool_catalog_strict,
};

pub(super) struct LoadedStep {
    pub(super) mode: ThreadMode,
    pub(super) history: Vec<NodeRecord>,
    pub(super) prompt: String,
    pub(super) base_tokens: u64,
    pub(super) overrides: crate::provider_prefs::ProviderRequestOverrides,
}

impl DurableRun<'_> {
    pub(super) async fn ensure_turn_snapshot(
        &mut self,
    ) -> Result<&mut TurnStepSnapshot, (BistreError, Option<String>)> {
        let policy_revision = self.services.broker.current_revision();
        let cached_key = self
            .turn_snapshot
            .as_ref()
            .map(|s| (s.mode, s.policy_revision));
        let storage = std::sync::Arc::clone(self.storage);
        let pricing = std::sync::Arc::clone(&self.services.pricing);
        let thread_id = self.thread_id.to_owned();
        let provider_id = self.provider.id.clone();
        let model = self.model.to_owned();
        let scope = self.scope.clone();
        let refreshed = crate::off_worker::blocking(move || {
            let mode = load_thread_mode(&storage, &thread_id)?;
            if cached_key == Some((mode, policy_revision)) {
                return Ok(None);
            }
            let prov_adv = crate::provider_prefs::load_provider_advanced(&storage, &provider_id);
            let snap = pricing.snapshot();
            let ctx_window = prov_adv
                .context_tokens(&model, snap.lookup(&scope, &model))
                .map(u64::from);
            #[cfg(test)]
            let base_catalog =
                super::engine_runs_step_tests::with_catalog_thread_id(&thread_id, || {
                    resolve_turn_tool_catalog_strict(&storage, &thread_id, mode)
                })?;
            #[cfg(not(test))]
            let base_catalog = resolve_turn_tool_catalog_strict(&storage, &thread_id, mode)?;
            let overrides = load_provider_overrides(&storage, &provider_id)?;
            Ok(Some(TurnStepSnapshot {
                prov_adv,
                ctx_window,
                mode,
                policy_revision,
                overrides,
                base_catalog,
                cached_tools_key: Vec::new(),
                cached_tools_canonical: String::new(),
            }))
        })
        .await;
        if let Some(fresh) = self.map_fatal(refreshed, false)? {
            self.turn_snapshot = Some(fresh);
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
            match self.ensure_turn_snapshot().await {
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
        let tools_enabled = tool_catalog.trust_preset != TrustPreset::Off;
        let stream_prefs = match self.load_step_stream_prefs(&prov_adv, tools_enabled).await {
            Ok(v) => v,
            Err((err, run_id)) => return StepPrep::Fatal(err, run_id),
        };
        let budget_tokens = self
            .cached_exact_step_tokens(
                &prov_adv,
                &loaded,
                &tool_catalog,
                &tools_wire,
                &replay_ctx,
                store_enabled,
                &stream_prefs,
            )
            .map_or((branch_tokens, schema_tokens), |exact| (exact, 0));
        let (reservation, surcharge_reservation, estimated_input_tokens) = match self
            .reserve_step_budget(
                &prov_adv,
                &loaded.history,
                &tool_catalog,
                budget_tokens,
                stream_prefs.spending_capped,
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
            surcharge_reservation,
            hop_is_continuation: false,
            stream_prefs,
        }))
    }

    async fn load_step_stream_prefs(
        &self,
        prov_adv: &ProviderAdvancedPrefs,
        tools_enabled: bool,
    ) -> Result<StepStreamPrefs, (BistreError, Option<String>)> {
        let storage = std::sync::Arc::clone(self.storage);
        let thread_id = self.thread_id.to_owned();
        let dialect = self.provider.dialect;
        let base_url = self.provider.base_url.clone();
        let model = self.model.to_owned();
        let now_ms = self.services.now_unix_ms();
        let prov_tools_flag = prov_adv.provider_tools;
        let res = crate::off_worker::blocking(move || {
            let reply_prefill =
                crate::provider_prefs::load_thread_reply_prefill(&storage, &thread_id);
            let cached_caps = crate::capability_cache::active_capabilities(
                &storage, dialect, &base_url, &model, now_ms,
            );
            let spending_capped = crate::turn_context::spending_capped(&storage, &thread_id);
            let provider_tools = prov_tools_flag && tools_enabled && !spending_capped;
            Ok(StepStreamPrefs {
                reply_prefill,
                cached_caps,
                provider_tools,
                spending_capped,
            })
        })
        .await;
        self.map_fatal(res, false)
    }

    fn prepare_step_tools(
        &mut self,
        base_catalog: ActiveToolCatalog,
        loaded: &mut LoadedStep,
        ctx_window: Option<u64>,
    ) -> (
        ActiveToolCatalog,
        Vec<crate::agent_tools::WireTool>,
        (u64, u64),
    ) {
        let (tool_catalog, (mut branch_tokens, schema_tokens), tool_notices) = self
            .build_tool_catalog(
                base_catalog,
                loaded.mode,
                &loaded.history,
                loaded.base_tokens,
                ctx_window,
                self.last_ui_step_index,
            );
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

    pub(super) fn map_fatal<T>(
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
        tools_wire: &[crate::agent_tools::WireTool],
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
        let resolved = self
            .frozen_prefix
            .resolve_system_prompt(st, tid, self.model, mode, self.system_prompt)
            .await;
        let (prompt, base_tokens) = self.map_fatal(resolved, false)?;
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
            keep_assistant_tail: self.resume_paused,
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

    pub(super) async fn prepare_hydrated_tool_catalog(
        &mut self,
        turn_step: u32,
    ) -> Result<(ActiveToolCatalog, u64, Option<u64>), (BistreError, Option<String>)> {
        let (mode, base_catalog, ctx_window) = {
            let snap = self.ensure_turn_snapshot().await?;
            (snap.mode, snap.base_catalog.clone(), snap.ctx_window)
        };
        let resolved = self
            .frozen_prefix
            .resolve_system_prompt(
                self.storage,
                self.thread_id,
                self.model,
                mode,
                self.system_prompt,
            )
            .await;
        let (_prompt, base_tokens) = self.map_fatal(resolved, false)?;
        let storage = std::sync::Arc::clone(self.storage);
        let thread_id = self.thread_id.to_owned();
        let parent_id = self.current_parent_id.clone();
        let history_open_ok = history_open_permitted(&base_catalog);
        let history_res = crate::off_worker::blocking(move || {
            let opts = TurnHistoryOptions {
                keep_assistant_tail: true,
                history_open_available: None,
                history_open_permitted: Some(history_open_ok),
            };
            project_turn_history_with_mode(&storage, &thread_id, &parent_id, mode, opts)
        })
        .await;
        let history = self.map_fatal(history_res, false)?;
        let (catalog, (branch_tokens, _schema_tokens), _notices) = self.build_tool_catalog(
            base_catalog,
            mode,
            &history,
            base_tokens,
            ctx_window,
            turn_step,
        );
        Ok((catalog, branch_tokens, ctx_window))
    }

    fn build_tool_catalog(
        &mut self,
        mut live_catalog: ActiveToolCatalog,
        mode: ThreadMode,
        history: &[NodeRecord],
        base_tokens: u64,
        ctx_window: Option<u64>,
        turn_step: u32,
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
                #[cfg(feature = "desktop-host")]
                &self.services.bg_tasks,
                self.thread_id,
                self.model,
                mode,
                history,
                base_tokens,
                ctx_window,
                live_catalog,
                &mut self.task_control_offered,
                &mut self.prune_offered,
            );
        self.mint_catalog_capability(&mut catalog, turn_step);
        (catalog, (branch_tokens, schema_tokens), notices)
    }

    fn mint_catalog_capability(&self, catalog: &mut ActiveToolCatalog, turn_step: u32) {
        let turn_id = format!("{}:turn:{turn_step}", self.run_id);
        match self.services.broker.mint_turn_capability(
            self.storage,
            catalog,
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
    }
}
