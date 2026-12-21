//! Step preparation, continuation materialization, and budget reservation for
//! [`super::engine_runs::DurableRun`].

use bistre_protocol::{MoneyMicros, NodeRecord, SpendPurpose, ThreadMode, TrustPreset};

use super::engine_runs::{DurableRun, PreparedStep, StepPrep};
use crate::agent_tools::ActiveToolCatalog;
use crate::continuation::{IncompleteReason, MAX_AUTO_CONTINUATIONS};
use crate::engine::continuation_plan::{
    ContinuationInputs, ContinuationPlan, ContinuationTier, plan_continuation,
};
use crate::engine::continuation_segments::materialize_continuation_turns;
use crate::events::note_write;
use crate::provider_prefs::ProviderAdvancedPrefs;
use crate::replay_policy::{ChainPlan, ReplayContext, TurnOriginMeta};
use crate::turn_context::{
    TurnHistoryOptions, compact_before_send, load_turn_context_with_options, near_context_limit,
    reserve_paid_request, resolve_turn_tool_catalog_strict, utc_day_start_unix_ms, utc_now_unix_ms,
};
use crate::wallet::{SpendReservation, estimate_preflight_tool_and_tier_surcharge};
use crate::{AgentRunUpdate, compaction};

impl DurableRun<'_> {
    pub(super) async fn prepare_step(&mut self) -> StepPrep {
        let prov_adv =
            crate::provider_prefs::load_provider_advanced(self.storage, &self.provider.id);
        let snap = self.services.pricing.snapshot();
        let ctx_window = prov_adv
            .context_tokens(self.model, snap.lookup(&self.scope, self.model))
            .map(u64::from);
        let Some((mut history, thread_mode, effective_system_prompt)) =
            self.load_frozen_step_history(ctx_window).await
        else {
            return StepPrep::Stop;
        };
        let Some(tool_catalog) =
            self.build_tool_catalog(thread_mode, &effective_system_prompt, &history, ctx_window)
        else {
            return StepPrep::Stop;
        };
        let tools_wire = tool_catalog.wire_tools_for_dialect(self.provider.dialect);
        let tools_canonical = tool_catalog.canonical_json();
        // Inject dynamic `[Goal for this chat]` OUTSIDE `frozen_system_prompt` so `system_hash`
        // and provider KV prefixes remain immutable (`PM-P1-12`, `D4-4`).
        let _goal_injected = crate::goal::inject_goal_reminder(
            self.storage,
            self.thread_id,
            thread_mode,
            tool_catalog.trust_preset,
            &tools_wire,
            &mut history,
        );
        let prov_overrides =
            match crate::provider_prefs::load_provider_overrides(self.storage, &self.provider.id) {
                Ok(o) => o,
                Err(err) => {
                    self.emit_fatal(err, None);
                    return StepPrep::Stop;
                }
            };
        if self.accumulated_res.is_none()
            && self.maybe_precompact(
                ctx_window,
                &effective_system_prompt,
                &history,
                &tool_catalog,
            )
        {
            return StepPrep::RetryLoop;
        }
        if !self.wait_shared_provider_backoff().await {
            return StepPrep::Stop;
        }
        let replay_ctx = ReplayContext::new(
            self.provider.dialect,
            &self.provider.id,
            self.model,
            &effective_system_prompt,
            &tools_canonical,
            Some(self.thread_id),
        );
        let store_enabled = crate::provider_prefs::stores_on_server(
            self.stateless_default,
            self.provider.use_server_state_cache,
        );
        let (active_continuation_plan, hop_is_continuation, chain) = self.plan_and_resolve_chain(
            &prov_adv,
            ctx_window,
            &effective_system_prompt,
            &mut history,
            &tool_catalog,
            &replay_ctx,
            store_enabled,
        );
        let Some((reservation, extra_reservations, estimated_input_tokens)) = self
            .reserve_step_budget(&prov_adv, &effective_system_prompt, &history, &tool_catalog)
            .await
        else {
            return StepPrep::Stop;
        };
        StepPrep::Ready(Box::new(PreparedStep {
            prov_adv,
            prov_overrides,
            ctx_window,
            effective_system_prompt,
            history,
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
            hop_is_continuation,
        }))
    }

    async fn load_frozen_step_history(
        &mut self,
        ctx_window: Option<u64>,
    ) -> Option<(Vec<NodeRecord>, ThreadMode, String)> {
        let base_tokens = self.frozen_system_prompt.as_ref().map_or(0, |(_, cached)| {
            compaction::estimate_tokens_for_text(cached)
        });
        let opts = TurnHistoryOptions {
            keep_assistant_tail: core::mem::take(&mut self.resume_paused),
            is_continuing: self.accumulated_res.is_some(),
            ctx_window,
            base_tokens,
            cache_ratio_permille: 100,
            history_open_available: None,
        };
        let (mut history, thread_mode, loaded_prompt) = match load_turn_context_with_options(
            self.storage,
            self.thread_id,
            &self.current_parent_id,
            self.system_prompt,
            opts,
        ) {
            Ok(ctx) => ctx,
            Err(err) => {
                self.emit_fatal(err, None);
                return None;
            }
        };
        let effective_system_prompt = match &self.frozen_system_prompt {
            Some((m, cached)) if *m == thread_mode => cached.clone(),
            _ => {
                self.frozen_system_prompt = Some((thread_mode, loaded_prompt.clone()));
                loaded_prompt
            }
        };
        crate::media_wire::carry_generated_media(&mut history, self.reads);
        crate::turn_context::apply_media_fallbacks(
            self.storage,
            self.services,
            self.provider,
            self.reads,
            &mut history,
        )
        .await;
        Some((history, thread_mode, effective_system_prompt))
    }

    #[expect(
        clippy::too_many_arguments,
        reason = "Evaluates ContinuationPlan strictly before chain_plan_guarded."
    )]
    fn plan_and_resolve_chain(
        &mut self,
        prov_adv: &ProviderAdvancedPrefs,
        ctx_window: Option<u64>,
        effective_system_prompt: &str,
        history: &mut Vec<NodeRecord>,
        tool_catalog: &ActiveToolCatalog,
        replay_ctx: &ReplayContext,
        store_enabled: bool,
    ) -> (Option<ContinuationPlan>, bool, Option<ChainPlan>) {
        if let Some(ref acc) = self.accumulated_res {
            let remaining_context_tokens = ctx_window.map(|win| {
                let used = compaction::estimate_branch_tokens_for_model(
                    effective_system_prompt,
                    history,
                    Some(self.model),
                )
                .saturating_add(tool_catalog.schema_tokens(Some(self.model)));
                win.saturating_sub(used)
            });
            let fallback_origin = TurnOriginMeta {
                dialect: self.provider.dialect,
                provider_id: self.provider.id.clone(),
                model_id: self.model.to_owned(),
                system_hash: replay_ctx.system_hash.clone(),
                tools_hash: replay_ctx.tools_hash.clone(),
            };
            let plan = plan_continuation(&ContinuationInputs {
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
            });
            if plan.tier == ContinuationTier::Tier1DCleanRetry {
                self.short_retry_count = self.short_retry_count.saturating_add(1);
                self.reset_turn_wal();
                note_write(
                    "agent_run_clear_abandoned_wal",
                    self.storage.update_agent_run(
                        self.run_id.to_owned(),
                        AgentRunUpdate {
                            partial_text_buffer: Some(String::new()),
                            ..AgentRunUpdate::default()
                        },
                    ),
                );
                self.accumulated_res = None;
                return (Some(plan), false, None);
            }
            let tier_chain = materialize_continuation_turns(
                history,
                self.thread_id,
                acc,
                &plan,
                &fallback_origin,
                utc_now_unix_ms(),
            );
            return (Some(plan), true, tier_chain);
        }
        let chain = self.resolve_fresh_chain_plan(prov_adv, history, replay_ctx, store_enabled);
        (None, false, chain)
    }

    fn resolve_fresh_chain_plan(
        &mut self,
        prov_adv: &ProviderAdvancedPrefs,
        history: &[NodeRecord],
        replay_ctx: &ReplayContext,
        store_enabled: bool,
    ) -> Option<ChainPlan> {
        let disable_chain = core::mem::take(&mut self.disable_chain_next_step);
        let last_asst_ms = history
            .iter()
            .rev()
            .find(|n| n.role == bistre_protocol::NodeRole::Assistant)
            .map_or(0, |n| n.created_at_ms);
        let filtered = crate::turn_context::history_has_client_filter(self.storage, self.thread_id)
            || crate::goal::has_goal_chain_drift(self.storage, self.thread_id, last_asst_ms);
        (!disable_chain && prov_adv.use_stateful_chaining)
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

    fn maybe_precompact(
        &mut self,
        ctx_window: Option<u64>,
        effective_system_prompt: &str,
        history: &[NodeRecord],
        tool_catalog: &ActiveToolCatalog,
    ) -> bool {
        if !self.can_compact() {
            return false;
        }
        let Some(ctx_limit) = ctx_window else {
            return false;
        };
        let est = compaction::estimate_branch_tokens_for_model(
            effective_system_prompt,
            history,
            Some(self.model),
        )
        .saturating_add(tool_catalog.schema_tokens(Some(self.model)))
        .max(self.last_ctx_tokens);
        if !near_context_limit(self.storage, est, ctx_limit) {
            return false;
        }
        self.record_compaction();
        if let Some(summary_id) = compact_before_send(
            self.storage,
            self.events_tx,
            self.thread_id,
            &self.current_parent_id,
        ) {
            self.current_parent_id = summary_id;
            return true;
        }
        false
    }

    async fn reserve_step_budget(
        &mut self,
        prov_adv: &ProviderAdvancedPrefs,
        effective_system_prompt: &str,
        history: &[NodeRecord],
        tool_catalog: &ActiveToolCatalog,
    ) -> Option<(Option<SpendReservation>, Vec<SpendReservation>, u64)> {
        if self.is_local {
            return Some((None, Vec::new(), 0));
        }
        let (base_res, base_est) = match reserve_paid_request(
            self.storage,
            self.services,
            self.thread_id,
            self.provider,
            prov_adv,
            self.model,
            effective_system_prompt,
            history,
            SpendPurpose::Chat,
        )
        .await
        {
            Ok(pair) => pair,
            Err(err) => {
                self.emit_fatal(err, Some(self.run_id.to_owned()));
                return None;
            }
        };
        let schema_tokens = tool_catalog.schema_tokens(Some(self.model));
        let Some(extra_reservations) =
            self.reserve_preflight_surcharge(prov_adv, tool_catalog, base_est, schema_tokens)
        else {
            drop(base_res);
            return None;
        };
        Some((
            Some(base_res),
            extra_reservations,
            base_est.saturating_add(schema_tokens),
        ))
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
        let tools_enabled = tool_catalog.trust_preset != TrustPreset::Off;
        let paid_tools = crate::paid_tools::paid_tools(
            prov_adv,
            self.provider.dialect,
            Some(rates),
            tools_enabled,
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
        let ceiling = match self.storage.load_settings() {
            Ok(s) => s.wallet_daily_ceiling_micros,
            Err(err) => {
                self.emit_fatal(err, Some(self.run_id.to_owned()));
                return None;
            }
        };
        match SpendReservation::reserve(
            self.storage,
            Some(self.thread_id.to_owned()),
            self.provider.id.clone(),
            self.model.to_owned(),
            surcharge,
            ceiling,
            utc_day_start_unix_ms(),
        ) {
            Ok(extra) => Some(vec![extra]),
            Err(err) => {
                self.emit_fatal(err, Some(self.run_id.to_owned()));
                None
            }
        }
    }

    fn build_tool_catalog(
        &mut self,
        thread_mode: ThreadMode,
        effective_system_prompt: &str,
        history: &[NodeRecord],
        ctx_window: Option<u64>,
    ) -> Option<ActiveToolCatalog> {
        let mut catalog =
            match resolve_turn_tool_catalog_strict(self.storage, self.thread_id, thread_mode) {
                Ok(cat) => cat,
                Err(err) => {
                    self.emit_fatal(err, None);
                    return None;
                }
            };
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
            thread_mode,
            history,
        );
        let pre_est = compaction::estimate_branch_tokens_for_model(
            effective_system_prompt,
            history,
            Some(self.model),
        )
        .saturating_add(catalog.schema_tokens(Some(self.model)));
        crate::agent_tools::offer_dynamic_turn_tools(
            &mut catalog,
            &self.services.bg_tasks,
            self.thread_id,
            thread_mode,
            pre_est,
            ctx_window,
            &mut self.task_control_offered,
            &mut self.prune_offered,
        );
        Some(catalog)
    }
}
