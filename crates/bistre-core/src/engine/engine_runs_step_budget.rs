//! Exact-token cache lookup and preflight budget reservation for [`super::engine_runs::DurableRun`].

use bistre_protocol::{BistreError, MoneyMicros, NodeRecord, SpendPurpose, TrustPreset};

use super::engine_runs::{DurableRun, StepStreamPrefs};
use super::engine_runs_step::LoadedStep;
use crate::agent_tools::ActiveToolCatalog;
use crate::provider_prefs::ProviderAdvancedPrefs;
use crate::replay_policy::ReplayContext;
use crate::turn_context::{PromptBudget, reserve_paid_request};
use crate::wallet::{SpendReservation, estimate_preflight_surcharge};

impl DurableRun<'_> {
    #[expect(
        clippy::too_many_arguments,
        reason = "Exact token lookup takes the step's prepared prompt, tools, and precomputed stream prefs."
    )]
    pub(super) fn cached_exact_step_tokens(
        &self,
        prov_adv: &ProviderAdvancedPrefs,
        loaded: &LoadedStep,
        tool_catalog: &ActiveToolCatalog,
        tools_wire: &[crate::agent_tools::WireTool],
        replay_ctx: &ReplayContext,
        store_enabled: bool,
        stream_prefs: &StepStreamPrefs,
    ) -> Option<u64> {
        if self.services.exact_token_cache.is_empty() {
            return None;
        }
        let tools_on = tool_catalog.trust_preset != TrustPreset::Off;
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
            provider_tools: stream_prefs.provider_tools,
            paid_tools: crate::paid_tools::paid_tools(
                prov_adv,
                self.provider.dialect,
                self.model_rates.as_ref(),
                tools_on,
                stream_prefs.spending_capped,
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
        spending_capped: bool,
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
        let surcharge_res = self.reserve_preflight_surcharge(
            prov_adv,
            tool_catalog,
            schema_tokens,
            spending_capped,
        )?;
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
        spending_capped: bool,
    ) -> Result<Option<SpendReservation>, (BistreError, Option<String>)> {
        let Some(rates) = self.model_rates.as_ref() else {
            return Ok(None);
        };
        let paid_tools = crate::paid_tools::paid_tools(
            prov_adv,
            self.provider.dialect,
            Some(rates),
            tool_catalog.trust_preset != TrustPreset::Off,
            spending_capped,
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
}
