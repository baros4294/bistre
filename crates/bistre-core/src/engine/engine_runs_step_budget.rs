//! Exact-token cache lookup and preflight budget reservation for [`super::engine_runs::DurableRun`].

use bistre_protocol::{BistreError, MoneyMicros, NodeRecord, SpendPurpose, TrustPreset};

#[cfg(test)]
use super::engine_runs::DurableRun;
use super::engine_runs::StepStreamPrefs;
use super::engine_runs_step::{LoadedStep, StepFatal, StepPrepInput};
use crate::agent_tools::ActiveToolCatalog;
use crate::provider_prefs::ProviderAdvancedPrefs;
use crate::replay_policy::ReplayContext;
use crate::turn_context::{PromptBudget, reserve_paid_request_sync};
use crate::wallet::{SpendReservation, estimate_preflight_surcharge};

pub(super) fn lookup_cached_exact_step_tokens(
    input: &StepPrepInput,
    prov_adv: &ProviderAdvancedPrefs,
    loaded: &LoadedStep,
    tool_catalog: &ActiveToolCatalog,
    tools_wire: &[crate::agent_tools::WireTool],
    replay_ctx: &ReplayContext,
    store_enabled: bool,
    stream_prefs: &StepStreamPrefs,
) -> Option<u64> {
    if input.services.exact_token_cache.is_empty() {
        return None;
    }
    let tools_on = tool_catalog.trust_preset != TrustPreset::Off;
    let opts = crate::providers::StreamRequestOptions {
        replay_ctx: Some(replay_ctx),
        tools_wire: (!tools_wire.is_empty()).then_some(tools_wire),
        store: store_enabled,
        private_requests: input.stateless_default,
        allow_insecure_http: prov_adv.allow_insecure_http,
        anthropic_cache_1h: prov_adv.anthropic_cache_1h,
        anthropic_server_compaction: prov_adv.enable_server_compaction,
        endpoint_path: prov_adv.endpoint_path.as_deref(),
        auth_mode: prov_adv.auth_mode,
        extra_headers: loaded.overrides.headers.clone(),
        extra_body_fields: loaded.overrides.body_fields.clone(),
        reads: input.reads,
        provider_tools: stream_prefs.provider_tools,
        paid_tools: crate::paid_tools::paid_tools(
            prov_adv,
            input.provider.dialect,
            input.model_rates.as_ref(),
            tools_on,
            stream_prefs.spending_capped,
        ),
        model_supports_reasoning: input.model_rates.as_ref().and_then(|r| r.reasoning),
        model_max_output: input.model_rates.as_ref().and_then(|r| r.max_output_tokens),
        ..crate::providers::StreamRequestOptions::default()
    };
    crate::providers::token_count::lookup_cached_input_tokens(
        &input.services.exact_token_cache,
        &input.provider,
        &input.model,
        &loaded.prompt,
        &loaded.history,
        &input.gen_params,
        Some(&input.services.data_dir),
        &opts,
    )
}

pub(super) type StepBudgetReservation = (Option<SpendReservation>, Option<SpendReservation>, u64);

pub(super) fn reserve_step_budget_sync(
    input: &StepPrepInput,
    prov_adv: &ProviderAdvancedPrefs,
    history: &[NodeRecord],
    tool_catalog: &ActiveToolCatalog,
    (branch_tokens, schema_tokens): (u64, u64),
    spending_capped: bool,
) -> Result<StepBudgetReservation, StepFatal> {
    if input.is_local {
        return Ok((None, None, 0));
    }
    let res = reserve_paid_request_sync(
        &input.storage,
        &input.services,
        &input.thread_id,
        &input.provider,
        prov_adv,
        &input.model,
        PromptBudget::Tokens(branch_tokens),
        history,
        SpendPurpose::Chat,
    );
    let (base_res, base_est) = res.map_err(|err| (err, Some(input.run_id.clone())))?;
    let surcharge_res = reserve_preflight_surcharge_sync(
        input,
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

fn reserve_preflight_surcharge_sync(
    input: &StepPrepInput,
    prov_adv: &ProviderAdvancedPrefs,
    tool_catalog: &ActiveToolCatalog,
    schema_tokens: u64,
    spending_capped: bool,
) -> Result<Option<SpendReservation>, (BistreError, Option<String>)> {
    let Some(rates) = input.model_rates.as_ref() else {
        return Ok(None);
    };
    let paid_tools = crate::paid_tools::paid_tools(
        prov_adv,
        input.provider.dialect,
        Some(rates),
        tool_catalog.trust_preset != TrustPreset::Off,
        spending_capped,
    );
    // `reserve_paid_request_sync` already applied `tier_reserve_bps(service_tier)` to base input tokens.
    let surcharge =
        estimate_preflight_surcharge(rates, 0, schema_tokens, paid_tools, prov_adv.service_tier);
    if surcharge <= MoneyMicros::ZERO {
        return Ok(None);
    }
    let extra = SpendReservation::reserve_capped(
        &input.storage,
        Some(&input.thread_id),
        input.provider.id.clone(),
        input.model.clone(),
        Some(surcharge),
        SpendPurpose::Chat,
    )
    .map_err(|err| (err, Some(input.run_id.clone())))?;
    Ok(Some(extra))
}

#[cfg(test)]
impl DurableRun<'_> {
    pub(super) async fn reserve_step_budget(
        &self,
        prov_adv: &ProviderAdvancedPrefs,
        history: &[NodeRecord],
        tool_catalog: &ActiveToolCatalog,
        tokens: (u64, u64),
        spending_capped: bool,
    ) -> Result<StepBudgetReservation, StepFatal> {
        let input = self.step_prep_input(self.last_ui_step_index);
        let prov_adv = prov_adv.clone();
        let history = history.to_vec();
        let tool_catalog = tool_catalog.clone();
        let run_id = self.run_id.to_owned();
        let joined = crate::off_worker::blocking(move || {
            Ok(reserve_step_budget_sync(
                &input,
                &prov_adv,
                &history,
                &tool_catalog,
                tokens,
                spending_capped,
            ))
        })
        .await;
        match joined {
            Ok(res) => res,
            Err(err) => Err((err, Some(run_id))),
        }
    }
}
