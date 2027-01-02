//! Stateless `spawn_subagent` runner.
//!
//! Executes a bounded, stateless child turn that inherits monotonically narrowed
//! capabilities from the parent (see `spawn_subagent_policy`), enforces spend budgets
//! per step, never deadlocks on unserviced approval channels, and returns a bounded
//! untrusted summary back to the parent turn.

use std::sync::Arc;
use std::time::Duration;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, GenerationParams, MoneyMicros, NodeRecord, NodeRole,
    ReasoningEffort, SpendPurpose, ThreadMode, ToolRiskTier, VerifiedCapability,
};
use bistre_storage::StorageHandle;
use serde_json::Value;
use tokio::sync::broadcast;
use uuid::Uuid;

use crate::agent_tools::ActiveToolCatalog;
use crate::engine_runs::StreamServices;
use crate::provider_prefs::ProviderAdvancedPrefs;
use crate::providers::{
    AtomicStopSignal, StreamCompletionRequest, StreamOutcome, StreamRequestOptions,
    stream_completion,
};
use crate::replay_policy::StoredToolCall;
use crate::tool_batch::execute_subagent_tool_batch;
use crate::tools::ToolExecutionOutput;
use crate::tools::untrusted::wrap_untrusted;
use crate::turn_context::{PromptBudget, normalize_sendable_history, reserve_paid_request};
use crate::wallet::SpendReservation;

pub(crate) use super::spawn_subagent_policy::{
    HelperContext, SubagentMode, allowed_tools_for_subagent, append_subagent_tool_turn,
    spawn_subagent_schema,
};
use super::spawn_subagent_policy::{
    MAX_SUBAGENT_OUTPUT_CHARS, SUBAGENT_TIMEOUT, SubagentCancelGuard, build_subagent_catalog,
    narrow_subagent_capability, parse_subagent_request, synthetic_node,
};

struct SubagentStepEnv<'a, 's> {
    storage: &'a Arc<StorageHandle>,
    services: &'a StreamServices,
    events_tx: &'a broadcast::Sender<crate::BroadcastEvent>,
    sub_catalog: &'a ActiveToolCatalog,
    sub_helper: &'a HelperContext<'a, 's>,
    sub_cancel: &'a Arc<AtomicStopSignal>,
    prov_adv: &'a ProviderAdvancedPrefs,
    tools_wire: &'a [crate::agent_tools::WireTool],
    allowed: &'a [String],
    system_prompt: &'a str,
    thread_id: &'a str,
    run_id: &'a str,
    subagent_id: &'a str,
    is_local: bool,
}

struct SubagentStepState {
    history: Vec<NodeRecord>,
    final_text: String,
    cumulative_spent: MoneyMicros,
}

enum StepControl {
    Continue,
    Done,
}

async fn settle_subagent_spend(
    reservation: Option<SpendReservation>,
    services: &StreamServices,
    helper: &HelperContext<'_, '_>,
    prov_adv: &ProviderAdvancedPrefs,
    est_input_tokens: u64,
    outcome: &StreamOutcome,
) -> MoneyMicros {
    let Some(reservation) = reservation else {
        return MoneyMicros::ZERO;
    };
    let counted_out = [outcome.full_text.as_str(), outcome.thinking_text.as_str()]
        .into_iter()
        .chain(outcome.tool_calls.iter().map(|c| c.arguments_json.as_str()))
        .map(|t| crate::compaction::estimate_tokens_for_model(t, Some(helper.model)))
        .fold(0_u64, u64::saturating_add);
    let (billable, _) =
        crate::wallet::billable_usage(&outcome.usage, est_input_tokens, counted_out);
    let rates = prov_adv.resolve_rates(
        helper.model,
        services.pricing.snapshot().lookup(
            &crate::registry::CatalogScope::of(helper.provider),
            helper.model,
        ),
    );
    let cost = crate::providers::estimate_cost_micros(helper.provider, rates, &billable)
        .unwrap_or(MoneyMicros::ZERO);
    let in_toks = billable.input_tokens;
    let out_toks = billable.output_tokens;
    let settle_res = crate::off_worker::blocking(move || {
        reservation.settle(
            cost,
            in_toks,
            out_toks,
            bistre_protocol::WalletLedgerStatus::Settled,
        )
    })
    .await;
    if let Err(err) = settle_res {
        tracing::warn!(
            key = err.key.as_key(),
            "subagent wallet spend settle failed"
        );
    }
    cost
}

async fn reserve_subagent_step_spend(
    env: &SubagentStepEnv<'_, '_>,
    step_cap: &VerifiedCapability<'_>,
    history: &[NodeRecord],
    cumulative_spent: MoneyMicros,
) -> BistreResult<(Option<SpendReservation>, u64)> {
    let schema_tokens = env.sub_catalog.schema_tokens(Some(env.sub_helper.model));
    let branch_tokens = crate::compaction::estimate_branch_tokens_for_model(
        env.system_prompt,
        history,
        Some(env.sub_helper.model),
    )
    .saturating_add(schema_tokens);
    if env.is_local {
        return Ok((None, branch_tokens));
    }
    if step_cap
        .claims()
        .spend_budget_micros
        .is_some_and(|b| b <= MoneyMicros::ZERO)
    {
        return Err(BistreError::with_detail(
            DiagnosticKey::WalletCeilingExceeded,
            "capability_budget_exceeded",
        ));
    }
    step_cap
        .check_spend_budget(cumulative_spent)
        .map_err(BistreError::from)?;
    let (res, est_input_tokens) = reserve_paid_request(
        env.storage,
        env.services,
        env.thread_id,
        env.sub_helper.provider,
        env.prov_adv,
        env.sub_helper.model,
        PromptBudget::Tokens(branch_tokens),
        history,
        SpendPurpose::Helper,
    )
    .await?;
    let projected = MoneyMicros::from_micros(
        cumulative_spent
            .as_micros()
            .saturating_add(res.reserved_micros().as_micros()),
    );
    step_cap
        .check_spend_budget(projected)
        .map_err(BistreError::from)?;
    Ok((Some(res), est_input_tokens))
}

fn build_subagent_stored_calls(
    subagent_id: &str,
    step: u32,
    tool_calls: Vec<StoredToolCall>,
) -> Vec<StoredToolCall> {
    tool_calls
        .into_iter()
        .enumerate()
        .map(|(idx, call)| {
            let raw_id = if call.call_id.trim().is_empty() {
                format!("call_{idx}")
            } else {
                call.call_id
            };
            StoredToolCall {
                call_id: format!("subagent:{subagent_id}:s{step}:{raw_id}"),
                name: call.name,
                arguments_json: call.arguments_json,
                thought_signature: call.thought_signature,
            }
        })
        .collect()
}

fn subagent_cancelled_err() -> BistreError {
    BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "subagent_cancelled")
}

async fn stream_subagent_turn(
    env: &SubagentStepEnv<'_, '_>,
    history: &[NodeRecord],
) -> BistreResult<StreamOutcome> {
    let gen_params = GenerationParams {
        reasoning_effort: ReasoningEffort::Low,
        ..GenerationParams::default()
    };
    let opts = StreamRequestOptions {
        tools_wire: (!env.tools_wire.is_empty()).then_some(env.tools_wire),
        private_requests: true,
        allow_insecure_http: env.prov_adv.allow_insecure_http,
        storage: Some(env.storage),
        endpoint_path: env.prov_adv.endpoint_path.as_deref(),
        auth_mode: env.prov_adv.auth_mode,
        disable_legacy_fallback: !env.prov_adv.use_legacy_fallback,
        ..StreamRequestOptions::default()
    };
    stream_completion(
        StreamCompletionRequest {
            client: &env.services.http,
            provider: env.sub_helper.provider,
            keys: env.sub_helper.keys,
            model: env.sub_helper.model,
            system_prompt: env.system_prompt,
            history,
            gen_params,
            data_dir: Some(&env.services.data_dir),
            options: &opts,
            cancel_flag: env.sub_cancel,
        },
        |_| {},
        |_| {},
    )
    .await
}

async fn run_subagent_step(
    env: &SubagentStepEnv<'_, '_>,
    state: &mut SubagentStepState,
    step: u32,
) -> BistreResult<StepControl> {
    if env.sub_cancel.is_stopped() {
        return Err(subagent_cancelled_err());
    }
    let step_token = env
        .sub_catalog
        .capability_token
        .as_ref()
        .ok_or_else(|| crate::tool_spill::err_approval("capability_token_missing"))?;
    let step_cap = env
        .services
        .broker
        .authority()
        .verify(step_token, env.services.now_unix_ms())
        .map_err(BistreError::from)?;
    state.history = normalize_sendable_history(std::mem::take(&mut state.history), false);
    let (reservation, est_input_tokens) =
        reserve_subagent_step_spend(env, &step_cap, &state.history, state.cumulative_spent).await?;
    let outcome = stream_subagent_turn(env, &state.history).await?;
    let step_cost = settle_subagent_spend(
        reservation,
        env.services,
        env.sub_helper,
        env.prov_adv,
        est_input_tokens,
        &outcome,
    )
    .await;
    state.cumulative_spent = MoneyMicros::from_micros(
        state
            .cumulative_spent
            .as_micros()
            .saturating_add(step_cost.as_micros()),
    );
    if outcome.is_cancelled() || env.sub_cancel.is_stopped() {
        return Err(subagent_cancelled_err());
    }
    if !outcome.full_text.trim().is_empty() {
        state.final_text.clone_from(&outcome.full_text);
    }
    if outcome.tool_calls.is_empty() {
        return Ok(StepControl::Done);
    }
    let stored_calls = build_subagent_stored_calls(env.subagent_id, step, outcome.tool_calls);
    let batch = execute_subagent_tool_batch(
        env.storage,
        env.services,
        env.events_tx,
        env.sub_cancel,
        env.sub_catalog,
        env.thread_id,
        env.run_id,
        &stored_calls,
        env.sub_helper,
        env.sub_helper.run_policy,
        env.allowed,
    )
    .await;
    if batch.cancelled {
        return Err(subagent_cancelled_err());
    }
    append_subagent_tool_turn(
        &mut state.history,
        env.thread_id,
        outcome.full_text,
        &stored_calls,
        batch.outcomes,
    );
    Ok(StepControl::Continue)
}

async fn run_subagent_loop(
    env: &SubagentStepEnv<'_, '_>,
    cancel_guard: SubagentCancelGuard,
    initial_history: Vec<NodeRecord>,
    max_steps: u32,
) -> BistreResult<String> {
    let _cancel_guard = cancel_guard;
    let mut state = SubagentStepState {
        history: initial_history,
        final_text: String::new(),
        cumulative_spent: MoneyMicros::ZERO,
    };
    for step in 0..max_steps {
        if matches!(
            run_subagent_step(env, &mut state, step).await?,
            StepControl::Done
        ) {
            break;
        }
    }
    Ok(state.final_text)
}

fn format_subagent_output(mode: SubagentMode, raw_summary: &str) -> ToolExecutionOutput {
    let bounded: String = raw_summary
        .chars()
        .take(MAX_SUBAGENT_OUTPUT_CHARS)
        .collect();
    let wrapped = wrap_untrusted(&format!("subagent:{}", mode.as_str()), &bounded);
    ToolExecutionOutput::simple(
        "spawn_subagent",
        ToolRiskTier::Tier2ExternalSideEffect,
        true,
        format!("subagent ({}) completed", mode.as_str()),
        wrapped,
    )
}

/// Entry point called by `agent_tools::dispatch_with_progress` for `spawn_subagent`.
pub(crate) async fn dispatch_spawn_subagent(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    parent_catalog: &ActiveToolCatalog,
    helper: &HelperContext<'_, '_>,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    thread_id: &str,
    run_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    dispatch_spawn_subagent_timeout(
        storage,
        services,
        parent_catalog,
        helper,
        events_tx,
        thread_id,
        run_id,
        args,
        SUBAGENT_TIMEOUT,
    )
    .await
}

pub(crate) async fn dispatch_spawn_subagent_timeout(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    parent_catalog: &ActiveToolCatalog,
    helper: &HelperContext<'_, '_>,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    thread_id: &str,
    run_id: &str,
    args: &Value,
    timeout: Duration,
) -> BistreResult<ToolExecutionOutput> {
    let req = parse_subagent_request(args)?;
    let parent_mode = if parent_catalog.read_only {
        ThreadMode::Plan
    } else {
        ThreadMode::Act
    };
    let allowed = allowed_tools_for_subagent(req.mode, parent_mode, parent_catalog);
    let subagent_id = Uuid::now_v7().to_string();
    let child_token = narrow_subagent_capability(
        services,
        parent_catalog,
        req.mode,
        &subagent_id,
        &allowed,
        args,
        timeout,
    )?;
    let sub_catalog = build_subagent_catalog(req.mode, parent_catalog, &allowed, child_token);
    let tools_wire = sub_catalog.wire_tools_for_dialect(helper.provider.dialect);
    let provider_id = helper.provider.id.clone();
    let prov_adv = crate::off_worker::off_worker(storage, move |storage| {
        Ok(crate::provider_prefs::load_provider_advanced(
            storage,
            &provider_id,
        ))
    })
    .await?;
    let cancel_guard = SubagentCancelGuard::new(helper.cancel_flag);
    let sub_cancel = Arc::clone(&cancel_guard.child);
    let sub_helper = HelperContext {
        cancel_flag: &sub_cancel,
        ..*helper
    };
    let env = SubagentStepEnv {
        storage,
        services,
        events_tx,
        sub_catalog: &sub_catalog,
        sub_helper: &sub_helper,
        sub_cancel: &sub_cancel,
        prov_adv: &prov_adv,
        tools_wire: &tools_wire,
        allowed: &allowed,
        system_prompt: req.mode.system_prompt(),
        thread_id,
        run_id,
        subagent_id: &subagent_id,
        is_local: bistre_platform::net::is_loopback_url(&helper.provider.base_url),
    };
    let initial_history = vec![synthetic_node(
        thread_id,
        NodeRole::User,
        req.task.to_owned(),
        None,
    )];
    let raw_summary = match tokio::time::timeout(
        timeout,
        run_subagent_loop(&env, cancel_guard, initial_history, req.max_steps),
    )
    .await
    {
        Ok(Ok(text)) => text,
        Ok(Err(err)) => return Err(err),
        Err(_) => {
            return Err(BistreError::with_detail(
                DiagnosticKey::ProviderRequestFailed,
                "subagent_timeout",
            ));
        }
    };
    Ok(format_subagent_output(req.mode, &raw_summary))
}

#[cfg(test)]
#[path = "spawn_subagent_tests.rs"]
mod tests;
