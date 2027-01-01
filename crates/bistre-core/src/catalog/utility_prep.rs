//! Synchronous SQLite, Vault, capability-cache, and Wallet Shield preparation/settlement helpers
//! for background utility completions. All functions here are invoked on Tokio's blocking pool
//! through `crate::off_worker::blocking`.

use std::sync::Arc;

use bistre_crypto::LocalSecretVault;
use bistre_protocol::{
    AppSettings, BistreError, BistreResult, DiagnosticKey, MoneyMicros, ProviderProfile,
    UsageMetrics,
};
use bistre_storage::StorageHandle;
use uuid::Uuid;
use zeroize::Zeroizing;

use crate::capability_cache::{CachedCapability, active_capabilities, record_capability};
use crate::credentials::KeyRing;
use crate::engine_runs::utc_now_unix_ms;
use crate::provider_prefs::{
    DefaultModelsPrefs, ProviderAdvancedPrefs, ProviderRequestOverrides, load_default_models,
    load_provider_advanced, load_provider_overrides,
};
use crate::registry::ModelRates;
use crate::utility::UtilitySlot;
use crate::{InProcessEngine, compaction, events, providers, wallet};
use bistre_platform::net;

pub(crate) struct PreparedUtilityTarget {
    pub(crate) provider: ProviderProfile,
    pub(crate) keys: KeyRing,
    pub(crate) model: String,
    pub(crate) adv: ProviderAdvancedPrefs,
    pub(crate) overrides: ProviderRequestOverrides,
}

pub(crate) struct UtilityPreStream {
    pub(crate) reservation: Option<wallet::SpendReservation>,
    pub(crate) cached_caps: Vec<CachedCapability>,
}

pub(crate) struct UtilitySettlement {
    pub(crate) reservation: Option<wallet::SpendReservation>,
    pub(crate) slot: UtilitySlot,
    pub(crate) thread_id: Option<String>,
    pub(crate) provider: ProviderProfile,
    pub(crate) model: String,
    pub(crate) applied_heals: Vec<crate::error_policy::HealEvent>,
    pub(crate) usage: UsageMetrics,
}

pub(crate) struct UtilityTimeoutBilling {
    pub(crate) reservation: Option<wallet::SpendReservation>,
    pub(crate) slot: UtilitySlot,
    pub(crate) thread_id: Option<String>,
    pub(crate) provider: ProviderProfile,
    pub(crate) model: String,
    pub(crate) rates: Option<ModelRates>,
    pub(crate) est_input: u64,
    pub(crate) partial_output: String,
    pub(crate) is_local: bool,
}

fn non_empty(s: &str) -> Option<&str> {
    let trimmed = s.trim();
    (!trimmed.is_empty()).then_some(trimmed)
}

fn is_usable_provider(profile: &ProviderProfile) -> bool {
    profile.is_enabled && (!profile.requires_api_key() || profile.has_api_key)
}

fn match_model<'a>(selected_id: &str, pid: &str, model: &'a str) -> Option<&'a str> {
    let pid = pid.trim();
    (pid.is_empty() || pid == selected_id)
        .then(|| non_empty(model))
        .flatten()
}

fn load_key_ring(vault: &LocalSecretVault, provider_id: &str) -> BistreResult<KeyRing> {
    let raw = vault.get(&InProcessEngine::vault_key(provider_id))?;
    match raw {
        Some(bytes) => {
            let text = Zeroizing::new(
                String::from_utf8(bytes.to_vec())
                    .map_err(|_| BistreError::new(DiagnosticKey::CryptoVaultUnavailable))?,
            );
            Ok(KeyRing::from_vault_text(&text))
        }
        None => Ok(KeyRing::default()),
    }
}

fn hydrate_provider(vault: &LocalSecretVault, mut profile: ProviderProfile) -> ProviderProfile {
    let has_key = events::ok_or_warn(
        vault.contains(&InProcessEngine::vault_key(&profile.id)),
        "vault contains lookup failed",
    )
    .unwrap_or(false);
    profile.has_api_key = has_key;
    if !has_key {
        profile.key_hint.clear();
    }
    profile
}

fn hydrated_providers(
    storage: &StorageHandle,
    vault: &LocalSecretVault,
) -> BistreResult<Vec<ProviderProfile>> {
    Ok(storage
        .list_providers()?
        .into_iter()
        .map(|profile| hydrate_provider(vault, profile))
        .collect())
}

fn resolve_chat_target(
    storage: &StorageHandle,
    vault: &LocalSecretVault,
    settings: &AppSettings,
    thread_id: Option<&str>,
) -> BistreResult<(ProviderProfile, KeyRing, String, ProviderAdvancedPrefs)> {
    let tid = thread_id.ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
    let (thread, assistant) = crate::engine::engine_queries::load_thread_context(storage, tid)?;
    let defaults = load_default_models(storage);
    let profiles = hydrated_providers(storage, vault)?;
    let pinned_provider_id = thread
        .provider_id_override
        .as_deref()
        .and_then(non_empty)
        .or_else(|| {
            assistant
                .as_ref()
                .and_then(|a| non_empty(&a.default_provider_id))
        });
    if let Some(pid) = pinned_provider_id
        && !profiles
            .iter()
            .any(|p| p.id == pid && is_usable_provider(p))
    {
        return Err(BistreError::new(DiagnosticKey::ProviderPinnedUnavailable));
    }
    let requested_pid = pinned_provider_id
        .or_else(|| non_empty(&defaults.global_provider_id))
        .or_else(|| non_empty(&settings.active_provider_id));
    let selected = requested_pid
        .and_then(|pid| profiles.iter().find(|p| p.id == pid && p.is_enabled))
        .or_else(|| profiles.iter().find(|p| is_usable_provider(p)))
        .cloned()
        .ok_or_else(|| BistreError::new(DiagnosticKey::ProviderNotConfigured))?;
    let keys = load_key_ring(vault, &selected.id)?;
    if selected.requires_api_key() && keys.is_empty() {
        return Err(BistreError::new(DiagnosticKey::ProviderNotConfigured));
    }
    let model = thread
        .model_id_override
        .as_deref()
        .and_then(non_empty)
        .or_else(|| {
            assistant
                .as_ref()
                .and_then(|a| non_empty(&a.default_model_id))
        })
        .or_else(|| {
            match_model(
                &selected.id,
                &defaults.global_provider_id,
                &defaults.global_model_id,
            )
        })
        .or_else(|| {
            match_model(
                &selected.id,
                &settings.active_provider_id,
                &settings.active_model_id,
            )
        })
        .unwrap_or_else(|| selected.default_model.trim())
        .to_owned();
    if model.is_empty() {
        return Err(BistreError::new(DiagnosticKey::ProviderModelRequired));
    }
    let adv = load_provider_advanced(storage, &selected.id);
    Ok((adv.speaking(&selected), keys, model, adv))
}

fn resolve_fallback_utility_target(
    storage: &StorageHandle,
    settings: &AppSettings,
    defaults: &DefaultModelsPrefs,
    profiles: &[ProviderProfile],
    follow_global: bool,
    slot_model: &str,
    thread_id: Option<&str>,
) -> BistreResult<(ProviderProfile, String)> {
    let thread = thread_id
        .map(|tid| storage.get_thread(tid))
        .transpose()?
        .flatten();
    let assistant = match &thread {
        Some(t) => crate::engine::engine_queries::find_assistant(storage, &t.assistant_id)?,
        None => None,
    };
    let requested_pid = [
        Some(defaults.global_provider_id.as_str()),
        thread
            .as_ref()
            .and_then(|t| t.provider_id_override.as_deref()),
        assistant.as_ref().map(|a| a.default_provider_id.as_str()),
        Some(settings.active_provider_id.as_str()),
    ]
    .into_iter()
    .flatten()
    .find_map(non_empty);
    let selected = requested_pid
        .and_then(|pid| {
            profiles
                .iter()
                .find(|p| p.id == pid && is_usable_provider(p))
        })
        .or_else(|| profiles.iter().find(|p| is_usable_provider(p)))
        .cloned()
        .ok_or_else(|| BistreError::new(DiagnosticKey::ProviderNotConfigured))?;
    let chat_provider_id = thread
        .as_ref()
        .and_then(|t| t.provider_id_override.as_deref())
        .unwrap_or("");
    let chat_model_id = thread
        .as_ref()
        .and_then(|t| t.model_id_override.as_deref())
        .unwrap_or("");
    let asst_pid = assistant
        .as_ref()
        .map_or("", |a| a.default_provider_id.as_str());
    let asst_model = assistant
        .as_ref()
        .map_or("", |a| a.default_model_id.as_str());
    let candidates = [
        (
            defaults.global_provider_id.as_str(),
            defaults.global_model_id.as_str(),
        ),
        (chat_provider_id, chat_model_id),
        (asst_pid, asst_model),
        (
            settings.active_provider_id.as_str(),
            settings.active_model_id.as_str(),
        ),
    ];
    let model = (!follow_global)
        .then(|| non_empty(slot_model))
        .flatten()
        .or_else(|| {
            candidates
                .into_iter()
                .find_map(|(pid, mdl)| match_model(&selected.id, pid, mdl))
        })
        .unwrap_or_else(|| selected.default_model.trim())
        .to_owned();
    Ok((selected, model))
}

/// Resolves provider, Vault keys, model, advanced prefs, and request overrides for a utility slot.
pub(crate) fn prepare_utility_target(
    storage: &StorageHandle,
    vault: &LocalSecretVault,
    slot: UtilitySlot,
    thread_id: Option<&str>,
) -> BistreResult<PreparedUtilityTarget> {
    let settings = storage.load_settings()?;
    let (provider, keys, model, adv) = if slot == UtilitySlot::SideQuestion {
        resolve_chat_target(storage, vault, &settings, thread_id)?
    } else {
        let defaults = load_default_models(storage);
        let profiles = hydrated_providers(storage, vault)?;
        let (follow_global, slot_pid, slot_model) = slot.slot_override(&defaults);
        let (selected, model_hint) = if !follow_global && !slot_pid.is_empty() {
            let pinned = profiles
                .iter()
                .find(|p| p.id == slot_pid && is_usable_provider(p))
                .cloned()
                .ok_or_else(|| BistreError::new(DiagnosticKey::ProviderPinnedUnavailable))?;
            (pinned, slot_model.to_owned())
        } else {
            resolve_fallback_utility_target(
                storage,
                &settings,
                &defaults,
                &profiles,
                follow_global,
                slot_model,
                thread_id,
            )?
        };
        let model = if model_hint.trim().is_empty() {
            selected.default_model.trim().to_owned()
        } else {
            model_hint.trim().to_owned()
        };
        if model.is_empty() {
            return Err(BistreError::new(DiagnosticKey::ProviderModelRequired));
        }
        let keys = load_key_ring(vault, &selected.id)?;
        if selected.requires_api_key() && keys.is_empty() {
            return Err(BistreError::new(DiagnosticKey::ProviderNotConfigured));
        }
        let adv = load_provider_advanced(storage, &selected.id);
        (adv.speaking(&selected), keys, model, adv)
    };
    let overrides = load_provider_overrides(storage, &provider.id)?;
    Ok(PreparedUtilityTarget {
        provider,
        keys,
        model,
        adv,
        overrides,
    })
}

/// Reserves Wallet Shield spend (for non-loopback endpoints) and loads cached capabilities.
pub(crate) fn reserve_and_load_caps(
    storage: &Arc<StorageHandle>,
    thread_id: Option<&str>,
    provider: &ProviderProfile,
    model: &str,
    rates: Option<ModelRates>,
    est_input: u64,
    slot: UtilitySlot,
) -> BistreResult<UtilityPreStream> {
    let reservation = if net::is_loopback_url(&provider.base_url) {
        None
    } else {
        let est_usage = UsageMetrics {
            input_tokens: est_input,
            ..UsageMetrics::default()
        };
        Some(wallet::SpendReservation::reserve_capped(
            storage,
            thread_id,
            provider.id.clone(),
            model.to_owned(),
            providers::estimate_cost_micros(provider, rates, &est_usage),
            slot.purpose(),
        )?)
    };
    let cached_caps = active_capabilities(
        storage,
        provider.dialect,
        &provider.base_url,
        model,
        utc_now_unix_ms(),
    );
    Ok(UtilityPreStream {
        reservation,
        cached_caps,
    })
}

fn settle_utility_spend(
    storage: &StorageHandle,
    reservation: Option<wallet::SpendReservation>,
    slot: UtilitySlot,
    thread_id: Option<&str>,
    provider_id: &str,
    model: &str,
    usage: &UsageMetrics,
    status: bistre_protocol::WalletLedgerStatus,
) {
    let request_id = format!("utility:{}:{}", slot.as_str(), Uuid::now_v7());
    if let Some(res) = reservation {
        events::note_write(
            "utility_wallet_settlement",
            res.settle_for_request(
                Some(request_id),
                usage.estimated_cost_micros,
                usage.input_tokens,
                usage.output_tokens,
                status,
            ),
        );
    } else {
        events::note_write(
            "utility_local_ledger",
            storage.record_wallet_entry_with_usage(
                thread_id.map(str::to_owned),
                provider_id.to_owned(),
                model.to_owned(),
                usage.estimated_cost_micros,
                usage.input_tokens,
                usage.output_tokens,
                status,
                slot.purpose(),
            ),
        );
    }
}

/// Records applied capability heals and settles utility spend after a completed stream.
pub(crate) fn finish_utility_billing(storage: &StorageHandle, settlement: UtilitySettlement) {
    let cap_now_ms = utc_now_unix_ms();
    for &heal in &settlement.applied_heals {
        if let Some(cap) = CachedCapability::from_heal_event(heal) {
            record_capability(
                storage,
                settlement.provider.dialect,
                &settlement.provider.base_url,
                &settlement.model,
                cap,
                cap_now_ms,
            );
        }
    }
    settle_utility_spend(
        storage,
        settlement.reservation,
        settlement.slot,
        settlement.thread_id.as_deref(),
        &settlement.provider.id,
        &settlement.model,
        &settlement.usage,
        bistre_protocol::WalletLedgerStatus::Settled,
    );
}

/// Settles estimated input + streamed output usage before dropping a timed-out utility
/// reservation so paid title requests never leak `$0` billing.
pub(crate) fn settle_utility_timeout(storage: &StorageHandle, ctx: UtilityTimeoutBilling) {
    let counted_out = if ctx.is_local {
        0
    } else {
        compaction::estimate_tokens_for_model(&ctx.partial_output, Some(&ctx.model))
    };
    let mut usage = UsageMetrics {
        input_tokens: if ctx.is_local { 0 } else { ctx.est_input },
        output_tokens: counted_out,
        ..UsageMetrics::default()
    };
    usage.estimated_cost_micros = providers::estimate_cost_micros(&ctx.provider, ctx.rates, &usage)
        .unwrap_or(MoneyMicros::ZERO);
    settle_utility_spend(
        storage,
        ctx.reservation,
        ctx.slot,
        ctx.thread_id.as_deref(),
        &ctx.provider.id,
        &ctx.model,
        &usage,
        bistre_protocol::WalletLedgerStatus::Estimated,
    );
}
