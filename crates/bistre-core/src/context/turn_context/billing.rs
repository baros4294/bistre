//! Paid-request Wallet Shield reservation, spending caps, and step metric finalization.

use bistre_protocol::{BistreResult, UsageMetrics};

use super::{StreamServices, emit_diag, utc_now_unix_ms};
use crate::wallet;
use crate::{
    Arc, DiagnosticKey, EngineEvent, MoneyMicros, NodeRecord, ProviderProfile, StorageHandle,
    broadcast, compaction, providers,
};

/// System prompt input for [`reserve_paid_request`]: either raw text to count or a precomputed
/// branch token estimate (system prompt plus active branch history).
pub(crate) enum PromptBudget<'a> {
    Prompt(&'a str),
    Tokens(u64),
}

/// Finalizes usage estimation and persists any applied HTTP 400 heals into the 24-hour
/// negative capability cache.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit run step context avoids coupling turn_context to engine_runs locals."
)]
pub(crate) fn finalize_step_metrics(
    storage: &StorageHandle,
    services: &StreamServices,
    events_tx: &broadcast::Sender<EngineEvent>,
    provider: &ProviderProfile,
    model: &str,
    run_id: &str,
    is_local: bool,
    estimated_input_tokens: u64,
    res: &mut crate::wire_stream::StreamOutcome,
) {
    let counted_output = [res.full_text.as_str(), res.thinking_text.as_str()]
        .into_iter()
        .chain(res.tool_calls.iter().map(|c| c.arguments_json.as_str()))
        .map(|t| compaction::estimate_tokens_for_model(t, Some(model)))
        .fold(0_u64, u64::saturating_add);
    let (reconciled, reconciled_est) = crate::tps_metrics::reconcile_stream_usage(
        provider.dialect,
        &res.usage,
        res.final_usage_seen,
        is_local,
        estimated_input_tokens,
        counted_output,
    );
    res.usage = reconciled;
    if !is_local {
        let (mut billable, estimated) =
            wallet::billable_usage(&res.usage, estimated_input_tokens, counted_output);
        billable.usage_estimated |= estimated || reconciled_est;
        if estimated {
            emit_diag(events_tx, DiagnosticKey::WalletUsageEstimated, run_id);
        }
        res.usage = billable;
    }
    let now_cap = utc_now_unix_ms();
    for heal_code in core::mem::take(&mut res.applied_heals) {
        if let Some(cap) = crate::capability_cache::CachedCapability::from_heal_code(&heal_code) {
            crate::capability_cache::record_capability(
                storage,
                provider.dialect,
                &provider.base_url,
                model,
                cap,
                now_cap,
            );
        }
    }
    for (key, detail) in core::mem::take(&mut res.notices) {
        if key == DiagnosticKey::ProviderRequestHealed && detail == "heal_drop_reasoning" {
            bistre_protocol::lock_or_recover(
                &services.reasoning_unsupported,
                "reasoning_unsupported",
            )
            .insert((provider.id.clone(), model.to_owned()));
        }
        emit_diag(events_tx, key, detail);
    }
}

async fn estimate_history_attachment_tokens(
    data_dir: &std::path::Path,
    history: &[NodeRecord],
    model: &str,
) -> BistreResult<u64> {
    let attachments: Vec<bistre_protocol::StoredAttachment> = history
        .iter()
        .flat_map(|n| crate::attachments::parse_node_attachments(n.provider_meta_json.as_deref()))
        .collect();
    if attachments.is_empty() {
        return Ok(0);
    }
    let data_dir = data_dir.to_path_buf();
    let model = model.to_owned();
    crate::off_worker::blocking(move || {
        Ok(attachments
            .iter()
            .map(|att| {
                crate::attachments::estimate_attachment_tokens_for_model(
                    &data_dir,
                    att,
                    Some(&model),
                )
            })
            .fold(0_u64, u64::saturating_add))
    })
    .await
}

/// Reserves Wallet Shield spend for one paid request using a precomputed `branch_tokens`
/// estimate (system prompt plus active branch history).
#[expect(
    clippy::too_many_arguments,
    reason = "Reservation needs storage, services, thread, provider, advanced overrides, model, history, branch_tokens, and purpose."
)]
pub(crate) async fn reserve_paid_request(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    thread_id: &str,
    provider: &ProviderProfile,
    prov_adv: &crate::provider_prefs::ProviderAdvancedPrefs,
    model: &str,
    prompt: PromptBudget<'_>,
    history: &[NodeRecord],
    purpose: bistre_protocol::SpendPurpose,
) -> BistreResult<(wallet::SpendReservation, u64)> {
    let attachment_tokens =
        estimate_history_attachment_tokens(&services.data_dir, history, model).await?;
    let branch_tokens = match prompt {
        PromptBudget::Prompt(p) => {
            compaction::estimate_branch_tokens_for_model(p, history, Some(model))
        }
        PromptBudget::Tokens(tokens) => tokens,
    };
    let estimate_usage = UsageMetrics {
        input_tokens: branch_tokens.saturating_add(attachment_tokens),
        ..UsageMetrics::default()
    };
    let rates = prov_adv.resolve_rates(
        model,
        services
            .pricing
            .snapshot()
            .lookup(&crate::registry::CatalogScope::of(provider), model),
    );
    let tier_bps = i128::from(rates.as_ref().map_or_else(
        || {
            u64::try_from(prov_adv.service_tier.cost_multiplier_permille().max(0))
                .unwrap_or(1_000)
                .saturating_mul(10)
        },
        |r| r.tier_reserve_bps(prov_adv.service_tier),
    ));
    let estimate = providers::estimate_cost_micros(provider, rates, &estimate_usage).map(|cost| {
        let scaled = (i128::from(cost.as_micros()).saturating_mul(tier_bps) + 9_999) / 10_000;
        MoneyMicros::from_micros(i64::try_from(scaled).unwrap_or(i64::MAX))
    });
    let estimate =
        estimate.or_else(|| unpriced_allowed(services, thread_id).then_some(MoneyMicros::ZERO));
    let reservation = wallet::SpendReservation::reserve_capped(
        storage,
        Some(thread_id),
        provider.id.clone(),
        model.to_owned(),
        estimate,
        purpose,
    )?;
    Ok((reservation, estimate_usage.input_tokens))
}

/// Whether a request sends the provider's own tools: turned on, beside Bistre's tools, and
/// with no spending limit, since they pull pages into one request the reservation cannot
/// foresee.
pub(crate) fn provider_tools_on(
    storage: &StorageHandle,
    thread_id: &str,
    prov_adv: &crate::provider_prefs::ProviderAdvancedPrefs,
    bistre_tools_sent: bool,
) -> bool {
    prov_adv.provider_tools && bistre_tools_sent && !spending_capped(storage, thread_id)
}

/// Whether a spending limit (daily or this chat's) applies; one that cannot be read counts
/// as set.
pub(crate) fn spending_capped(storage: &StorageHandle, thread_id: &str) -> bool {
    let daily = storage
        .load_settings()
        .map(|s| s.wallet_daily_ceiling_micros.is_some());
    let chat =
        crate::provider_prefs::load_thread_spend_limit(storage, thread_id).map(|c| c.is_some());
    match (daily, chat) {
        (Ok(daily), Ok(chat)) => daily || chat,
        (Err(err), _) | (_, Err(err)) => {
            crate::events::warn_err(&err, "spending limit unreadable; counted as set");
            true
        }
    }
}

/// Whether the user allowed this chat's current run to send requests whose price is unknown.
pub(crate) fn unpriced_allowed(services: &StreamServices, thread_id: &str) -> bool {
    bistre_protocol::lock_or_recover(&services.unpriced_allowed, "unpriced_allowed")
        .contains(thread_id)
}
