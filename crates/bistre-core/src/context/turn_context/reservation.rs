//! Paid-request Wallet Shield reservation helpers for [`super`].

use bistre_protocol::{BistreResult, UsageMetrics};

use super::{StreamServices, unpriced_allowed, utc_day_start_unix_ms};
use crate::wallet;
use crate::{
    Arc, BistreError, DiagnosticKey, MoneyMicros, NodeRecord, ProviderProfile, StorageHandle,
    compaction, providers,
};

/// Reserves Wallet Shield spend for one paid request. Prices the prompt's model-matched BPE
/// input tokens when live rates are known; output is settled afterwards.
#[expect(
    clippy::too_many_arguments,
    reason = "Reservation needs storage, services, thread, provider, advanced overrides, model, prompt, history, and purpose."
)]
pub(crate) async fn reserve_paid_request(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    thread_id: &str,
    provider: &ProviderProfile,
    prov_adv: &crate::provider_prefs::ProviderAdvancedPrefs,
    model: &str,
    system_prompt: &str,
    history: &[NodeRecord],
    purpose: bistre_protocol::SpendPurpose,
) -> BistreResult<(wallet::SpendReservation, u64)> {
    let branch_tokens =
        compaction::estimate_branch_tokens_for_model(system_prompt, history, Some(model));
    reserve_paid_request_with_branch_tokens(
        storage,
        services,
        thread_id,
        provider,
        prov_adv,
        model,
        history,
        branch_tokens,
        purpose,
    )
    .await
}

/// Reserves Wallet Shield spend using a precomputed `branch_tokens` estimate (system prompt plus
/// active branch history) so `DurableRun::prepare_step` avoids re-running full-branch BPE counting.
#[expect(
    clippy::too_many_arguments,
    reason = "Reservation needs storage, services, thread, provider, advanced overrides, model, history, branch_tokens, and purpose."
)]
pub(crate) async fn reserve_paid_request_with_branch_tokens(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    thread_id: &str,
    provider: &ProviderProfile,
    prov_adv: &crate::provider_prefs::ProviderAdvancedPrefs,
    model: &str,
    history: &[NodeRecord],
    branch_tokens: u64,
    purpose: bistre_protocol::SpendPurpose,
) -> BistreResult<(wallet::SpendReservation, u64)> {
    let settings = storage.load_settings().map_err(|err| {
        tracing::error!(
            key = err.key.as_key(),
            "wallet reservation denied: settings could not be loaded"
        );
        BistreError::with_detail(DiagnosticKey::WalletCheckUnavailable, err.key.as_key())
    })?;
    // Per-chat cap: fails closed on a storage error or a malformed value; checked in the
    // reservation transaction against the chat's ledger spend.
    let chat_cap = crate::provider_prefs::load_thread_spend_limit(storage, thread_id)?;
    // Counting a text attachment reads its file.
    let attachment_tokens = crate::off_worker::in_place(|| {
        history
            .iter()
            .flat_map(|n| {
                crate::attachments::parse_node_attachments(n.provider_meta_json.as_deref())
            })
            .map(|att| crate::attachments::estimate_attachment_tokens(&services.data_dir, &att))
            .fold(0_u64, u64::saturating_add)
    });
    let estimate_usage = UsageMetrics {
        input_tokens: branch_tokens.saturating_add(attachment_tokens),
        ..UsageMetrics::default()
    };
    // The run waited once for an in-flight price sync before its first step; each
    // reservation reads the newest table without waiting again.
    let rates = prov_adv.resolve_rates(
        model,
        services
            .pricing
            .snapshot()
            .lookup(&crate::registry::CatalogScope::of(provider), model),
    );
    let capped = settings.wallet_daily_ceiling_micros.is_some() || chat_cap.is_some();
    let estimate = match providers::estimate_cost_micros(provider, rates, &estimate_usage) {
        Some(cost) => {
            let mult = prov_adv.service_tier.cost_multiplier_permille();
            let scaled = cost.as_micros().saturating_mul(mult).saturating_add(999) / 1_000;
            MoneyMicros::from_micros(scaled)
        }
        // An unpriced request cannot be checked against a cap, so it is blocked while
        // any cap is active, unless the user allowed this chat's next run once.
        None if capped && !unpriced_allowed(services, thread_id) => {
            return Err(BistreError::with_detail(
                DiagnosticKey::WalletPriceUnknown,
                "price_unknown",
            ));
        }
        None => MoneyMicros::ZERO,
    };
    wallet::SpendReservation::reserve_with_chat_cap(
        storage,
        Some(thread_id.to_owned()),
        provider.id.clone(),
        model.to_owned(),
        estimate,
        settings.wallet_daily_ceiling_micros,
        utc_day_start_unix_ms(),
        chat_cap,
        purpose,
    )
    .map(|r| (r, estimate_usage.input_tokens))
    .map_err(|err| match err.key {
        DiagnosticKey::WalletCeilingExceeded => err,
        other => BistreError::with_detail(DiagnosticKey::WalletCheckUnavailable, other.as_key()),
    })
}
