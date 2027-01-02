//! Engine integration for exact pre-send token counting and context breakdown calibration,
//! offloading all SQLite and workspace file reads onto Tokio's blocking pool.

use bistre_protocol::token_count_wire::count_tokens_url;
use bistre_protocol::{GenerationParams, NodeRecord, ProviderProfile};

use super::count_exact_input_tokens;
use crate::agent_tools::WireTool;
use crate::credentials::KeyRing;
use crate::engine::execution_target::ExecutionTargetDeps;
use crate::providers::StreamRequestOptions;

struct CountBranchContext {
    wired: ProviderProfile,
    keys: KeyRing,
    model: String,
    gen_params: GenerationParams,
    prompt: String,
    history: Vec<NodeRecord>,
    tools_wire: Vec<WireTool>,
    replay: crate::replay_policy::ReplayContext,
    store: bool,
    private_requests: bool,
    adv: crate::provider_prefs::ProviderAdvancedPrefs,
    overrides: crate::provider_prefs::ProviderRequestOverrides,
    reads: Option<crate::registry::ModalitySet>,
    provider_tools: bool,
    paid_tools: crate::paid_tools::PaidTools,
    model_supports_reasoning: Option<bool>,
    model_max_output: Option<u32>,
}

fn prepare_count_branch_context_blk(
    deps: &ExecutionTargetDeps,
    thread_id: &str,
    leaf_node_id: &str,
    draft: &str,
) -> Option<CountBranchContext> {
    let storage = &deps.storage;
    let settings = crate::events::ok_or_warn(
        storage.load_settings(),
        "exact token count skipped: settings unreadable",
    )?;
    let (thread, assistant) = crate::ok_opt(crate::engine::engine_queries::load_thread_context(
        storage, thread_id,
    ))?;
    let (provider, keys, model, gen_params) = crate::ok_opt(deps.resolve_execution_target(
        &settings,
        &thread,
        assistant.as_ref(),
        (None, None),
    ))?;
    let adv = crate::provider_prefs::load_provider_advanced(storage, &provider.id);
    let spoken = adv.speaking(&provider);
    count_tokens_url(
        spoken.dialect,
        &spoken.base_url,
        &model,
        adv.endpoint_path.as_deref(),
    )?;
    if spoken.requires_api_key() && keys.is_empty() {
        return None;
    }
    let rates = deps
        .prices
        .lookup(&crate::registry::CatalogScope::of(&spoken), &model);
    let wired = crate::media_gen::chat_wire_for(spoken, rates.as_ref());
    let overrides = crate::ok_opt(crate::provider_prefs::load_provider_overrides(
        storage,
        &provider.id,
    ))?;
    let reads = rates.as_ref().and_then(|r| r.input_modalities);
    let (history, prompt, catalog) =
        crate::ok_opt(crate::context_breakdown::prepare_inspected_turn(
            storage,
            &settings,
            &thread,
            assistant.as_ref(),
            reads,
            Some(leaf_node_id),
            draft,
        ))?;
    let tools_wire = catalog.wire_tools_for_dialect(wired.dialect);
    let tools_json = catalog.canonical_json();
    let replay = crate::replay_policy::ReplayContext::new(
        wired.dialect,
        &wired.id,
        &model,
        &prompt,
        &tools_json,
        Some(thread_id),
    );
    let store = crate::provider_prefs::stores_on_server(
        settings.provider_stateless_default,
        wired.use_server_state_cache,
    );
    let tools_on = catalog.trust_preset != bistre_protocol::TrustPreset::Off;
    let capped = crate::turn_context::spending_capped(storage, thread_id);
    Some(CountBranchContext {
        provider_tools: crate::turn_context::provider_tools_on(storage, thread_id, &adv, tools_on),
        paid_tools: crate::paid_tools::paid_tools(
            &adv,
            wired.dialect,
            rates.as_ref(),
            tools_on,
            capped,
        ),
        model_supports_reasoning: rates.as_ref().and_then(|r| r.reasoning),
        model_max_output: rates.as_ref().and_then(|r| r.max_output_tokens),
        wired,
        keys,
        model,
        gen_params,
        prompt,
        history,
        tools_wire,
        replay,
        store,
        private_requests: settings.provider_stateless_default,
        adv,
        overrides,
        reads,
    })
}

impl crate::InProcessEngine {
    /// Computes the pre-send context breakdown for `(thread_id, leaf_node_id, draft)`,
    /// calibrating totals and pre-send cost against the provider's official token-counting
    /// endpoint when available and falling back to the local script- and syntax-aware estimator.
    pub(crate) async fn context_breakdown_inner(
        &self,
        thread_id: String,
        leaf_node_id: String,
        draft: String,
    ) -> bistre_protocol::BistreResult<crate::ContextBreakdown> {
        self.pricing().ensure_loaded_async().await;
        let prices = self.pricing().snapshot();
        let key = (
            thread_id.clone(),
            leaf_node_id.clone(),
            self.storage.non_draft_revision(),
        );
        let inv = if let Some(cached) = self.breakdown_cache.get(&key, &prices) {
            cached
        } else {
            let (dir, cache, tid, lid) = (
                self.data_dir.clone(),
                self.breakdown_cache.clone(),
                thread_id.clone(),
                leaf_node_id.clone(),
            );
            let prices_clone = std::sync::Arc::clone(&prices);
            crate::off_worker::off_worker(&self.storage, move |s| {
                let rates = |m: &str| prices_clone.lookup(&crate::registry::CatalogScope::ANY, m);
                let built =
                    std::sync::Arc::new(crate::context_breakdown::build_invariant_breakdown(
                        s,
                        Some(&dir),
                        &tid,
                        &lid,
                        &rates,
                    )?);
                cache.insert(key, &prices_clone, std::sync::Arc::clone(&built));
                Ok(built)
            })
            .await?
        };
        let mut breakdown = inv.with_draft(&draft);
        if let Some(exact) = self
            .count_exact_tokens_for_branch(&thread_id, &leaf_node_id, &draft)
            .await
        {
            breakdown.apply_exact_total(exact, &inv.cost_ctx);
        }
        Ok(breakdown)
    }

    async fn prepare_count_branch_context(
        &self,
        thread_id: &str,
        leaf_node_id: &str,
        draft: &str,
    ) -> Option<CountBranchContext> {
        let deps = self.execution_target_deps();
        let tid = thread_id.to_owned();
        let lid = leaf_node_id.to_owned();
        let dr = draft.to_owned();
        crate::events::ok_or_warn(
            crate::off_worker::blocking(move || {
                Ok(prepare_count_branch_context_blk(&deps, &tid, &lid, &dr))
            })
            .await,
            "exact token count skipped: off-worker prep failed",
        )?
    }

    /// Queries the active provider's official pre-send token counting endpoint for a branch +
    /// optional draft (backed by `self.exact_token_cache`). Returns `None` on offline,
    /// unauthenticated, local/custom, or failed requests.
    pub(crate) async fn count_exact_tokens_for_branch(
        &self,
        thread_id: &str,
        leaf_node_id: &str,
        draft: &str,
    ) -> Option<u64> {
        let ctx = self
            .prepare_count_branch_context(thread_id, leaf_node_id, draft)
            .await?;
        let client = crate::ok_opt(self.http_client())?;
        let opts = StreamRequestOptions {
            replay_ctx: Some(&ctx.replay),
            tools_wire: (!ctx.tools_wire.is_empty()).then_some(ctx.tools_wire.as_slice()),
            store: ctx.store,
            private_requests: ctx.private_requests,
            allow_insecure_http: ctx.adv.allow_insecure_http,
            anthropic_cache_1h: ctx.adv.anthropic_cache_1h,
            anthropic_server_compaction: ctx.adv.enable_server_compaction,
            endpoint_path: ctx.adv.endpoint_path.as_deref(),
            auth_mode: ctx.adv.auth_mode,
            extra_headers: ctx.overrides.headers,
            extra_body_fields: ctx.overrides.body_fields,
            reads: ctx.reads,
            provider_tools: ctx.provider_tools,
            paid_tools: ctx.paid_tools,
            model_supports_reasoning: ctx.model_supports_reasoning,
            model_max_output: ctx.model_max_output,
            ..StreamRequestOptions::default()
        };
        count_exact_input_tokens(
            &client,
            &self.exact_token_cache,
            &ctx.wired,
            &ctx.keys,
            &ctx.model,
            &ctx.prompt,
            &ctx.history,
            &ctx.gen_params,
            Some(&self.data_dir),
            &opts,
        )
        .await
    }
}
