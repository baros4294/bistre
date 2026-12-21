//! STT model discovery (catalog/prefs-driven, zero hardcoded model IDs) and Wallet Shield
//! billing reservations for audio transcription fallbacks (`A-014`, `A-036`) and Live Voice.

use std::sync::Arc;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, MoneyMicros, ProviderDialect, ProviderProfile,
    SpendPurpose, UsageMetrics,
};
use bistre_storage::StorageHandle;
use serde_json::Value;
use uuid::Uuid;

use super::pcm_audio::{
    AUDIO_TOKENS_PER_SECOND, audio_duration_to_tokens, estimate_audio_duration_ms,
    pcm_bytes_to_duration_ms,
};
use crate::provider_prefs::{load_default_models, load_provider_advanced};
use crate::registry::{CatalogScope, Modality, ModelRates, RateTable};
use crate::wallet::SpendReservation;

/// Conservative transcript output tokens per second of speech for pre-flight reservation.
const TRANSCRIPT_OUT_TOKENS_PER_SECOND: u64 = 4;

fn load_cached_provider_model_ids(storage: &StorageHandle, provider_id: &str) -> Vec<String> {
    let key = format!("provider.cached_models:{provider_id}");
    let raw = match storage.get_kv_meta(&key) {
        Ok(Some(v)) if !v.trim().is_empty() => v,
        Ok(_) => return Vec::new(),
        Err(err) => {
            tracing::debug!(key = err.key.as_key(), "cached models lookup skipped");
            return Vec::new();
        }
    };
    let Ok(val) = serde_json::from_str::<Value>(&raw) else {
        return Vec::new();
    };
    let Some(list) = val.get("models").and_then(Value::as_array) else {
        return Vec::new();
    };
    list.iter()
        .filter_map(|item| item.get("id").and_then(Value::as_str))
        .map(str::trim)
        .filter(|id| !id.is_empty())
        .map(ToOwned::to_owned)
        .collect()
}

fn is_catalog_transcription_model(rates: &ModelRates) -> bool {
    let reads_audio = rates
        .input_modalities
        .is_some_and(|m| m.contains(Modality::Audio) && !m.contains(Modality::Video));
    let writes_text_only = rates
        .output_modalities
        .is_some_and(|m| m.contains(Modality::Text) && !m.contains(Modality::Audio));
    reads_audio && writes_text_only
}

fn has_stt_capability_keyword(model_id: &str) -> bool {
    let lower = model_id.to_ascii_lowercase();
    lower
        .split(|c: char| !c.is_ascii_alphanumeric())
        .any(|seg| matches!(seg, "transcribe" | "transcription" | "stt" | "asr"))
}

/// Resolves the STT model for `provider` from persisted `DefaultModelsPrefs`, discovered
/// catalog/cached audio-transcription metadata, or `provider.default_model` (never hardcoded).
pub(crate) fn resolve_stt_model(
    storage: &StorageHandle,
    provider: &ProviderProfile,
    pricing: Option<&RateTable>,
) -> Option<String> {
    let defaults = load_default_models(storage);
    let configured = defaults.stt_model_id.trim();
    if !configured.is_empty()
        && (defaults.stt_provider_id.is_empty() || defaults.stt_provider_id == provider.id)
    {
        return Some(configured.to_owned());
    }
    if matches!(
        provider.dialect,
        ProviderDialect::OpenAi | ProviderDialect::CustomOpenAi
    ) {
        let cached = load_cached_provider_model_ids(storage, &provider.id);
        if let Some(table) = pricing {
            let scope = CatalogScope::of(provider);
            if let Some(found) = cached.iter().find(|id| {
                table
                    .lookup(&scope, id)
                    .as_ref()
                    .is_some_and(is_catalog_transcription_model)
            }) {
                return Some(found.clone());
            }
        }
        if let Some(found) = cached.iter().find(|id| has_stt_capability_keyword(id)) {
            return Some(found.clone());
        }
    }
    let fallback = provider.default_model.trim();
    (!fallback.is_empty()).then(|| fallback.to_owned())
}

fn is_audio_usable(p: &ProviderProfile) -> bool {
    p.is_enabled
        && matches!(
            p.dialect,
            ProviderDialect::OpenAi | ProviderDialect::GoogleGemini | ProviderDialect::CustomOpenAi
        )
        && (!p.requires_api_key() || p.has_api_key)
}

/// Resolves the provider and STT model for desktop dictation, preferring Settings > Default
/// models > Speech to text when configured.
pub(crate) fn resolve_dictation_provider(
    storage: &StorageHandle,
    profiles: &[ProviderProfile],
    pricing: &RateTable,
) -> BistreResult<(ProviderProfile, String)> {
    let defaults = load_default_models(storage);
    let pinned = defaults.stt_provider_id.trim();
    if !pinned.is_empty() {
        let chosen = profiles
            .iter()
            .find(|p| p.id == pinned && is_audio_usable(p))
            .cloned()
            .ok_or_else(|| BistreError::new(DiagnosticKey::ProviderPinnedUnavailable))?;
        let model = resolve_stt_model(storage, &chosen, Some(pricing))
            .ok_or_else(|| BistreError::new(DiagnosticKey::ProviderModelRequired))?;
        return Ok((chosen, model));
    }
    for p in profiles {
        if !is_audio_usable(p) {
            continue;
        }
        if let Some(model) = resolve_stt_model(storage, p, Some(pricing)) {
            return Ok((p.clone(), model));
        }
    }
    Err(BistreError::new(DiagnosticKey::ProviderNotConfigured))
}

fn map_wallet_reserve_err(err: BistreError) -> BistreError {
    match err.key {
        DiagnosticKey::WalletCeilingExceeded => err,
        other => BistreError::with_detail(DiagnosticKey::WalletCheckUnavailable, other.as_key()),
    }
}

fn load_wallet_settings(storage: &StorageHandle) -> BistreResult<bistre_protocol::AppSettings> {
    storage.load_settings().map_err(|err| {
        BistreError::with_detail(DiagnosticKey::WalletCheckUnavailable, err.key.as_key())
    })
}

/// RAII Wallet Shield spend reservation for one STT fallback request (`A-036`).
/// Dropping without [`Self::settle`] releases the reservation at `$0` (zero-charge error path).
pub(crate) struct SttReservation<'a> {
    storage: &'a StorageHandle,
    id: Option<String>,
    dialect: ProviderDialect,
    rates: Option<ModelRates>,
    model_id: String,
    estimated_input_tokens: u64,
    estimated_cost: MoneyMicros,
    is_local: bool,
}

impl<'a> SttReservation<'a> {
    /// Parses audio duration, enforces Wallet Shield ceiling/pricing fail-closed, and reserves
    /// spend before the STT HTTP request is dispatched.
    pub(crate) fn reserve(
        storage: &'a StorageHandle,
        provider: &ProviderProfile,
        model_id: &str,
        catalog_rates: Option<ModelRates>,
        mime_type: &str,
        audio_bytes: &[u8],
    ) -> BistreResult<Self> {
        let duration_ms = estimate_audio_duration_ms(mime_type, audio_bytes);
        let est_in = audio_duration_to_tokens(duration_ms);
        let est_out = duration_ms
            .div_ceil(1_000)
            .max(1)
            .saturating_mul(TRANSCRIPT_OUT_TOKENS_PER_SECOND);
        if crate::net::is_loopback_url(&provider.base_url) {
            return Ok(Self {
                storage,
                id: None,
                dialect: provider.dialect,
                rates: None,
                model_id: model_id.to_owned(),
                estimated_input_tokens: est_in,
                estimated_cost: MoneyMicros::ZERO,
                is_local: true,
            });
        }
        let settings = load_wallet_settings(storage)?;
        let adv = load_provider_advanced(storage, &provider.id);
        let rates = adv.resolve_rates(model_id, catalog_rates);
        let est_usage = UsageMetrics {
            input_tokens: est_in,
            output_tokens: est_out,
            ..UsageMetrics::default()
        };
        let estimate = rates
            .as_ref()
            .and_then(|r| r.cost_for_dialect(provider.dialect, &est_usage));
        if estimate.is_none() && settings.wallet_daily_ceiling_micros.is_some() {
            return Err(BistreError::with_detail(
                DiagnosticKey::WalletPriceUnknown,
                "price_unknown",
            ));
        }
        let reserved_cost = estimate.unwrap_or(MoneyMicros::ZERO);
        let id = storage
            .reserve_wallet_spend_with_chat_cap(
                None,
                provider.id.clone(),
                model_id.to_owned(),
                reserved_cost,
                settings.wallet_daily_ceiling_micros,
                crate::engine_runs::utc_day_start_unix_ms(),
                None,
                SpendPurpose::Voice,
            )
            .map_err(map_wallet_reserve_err)?;
        Ok(Self {
            storage,
            id: Some(id),
            dialect: provider.dialect,
            rates,
            model_id: model_id.to_owned(),
            estimated_input_tokens: est_in,
            estimated_cost: reserved_cost,
            is_local: false,
        })
    }

    /// Settles actual reported or audio-duration usage into `wallet_ledger` on STT success.
    pub(crate) fn settle(
        mut self,
        reported_seconds: Option<u64>,
        reported_usage: &UsageMetrics,
        transcript: &str,
    ) {
        let Some(id) = self.id.take() else {
            return;
        };
        let (usage, status) = if reported_usage.is_zero() {
            let in_tok = reported_seconds.map_or(self.estimated_input_tokens, |secs| {
                secs.max(1).saturating_mul(AUDIO_TOKENS_PER_SECOND)
            });
            let out_tok =
                crate::compaction::estimate_tokens_for_model(transcript, Some(&self.model_id));
            (
                UsageMetrics {
                    input_tokens: in_tok,
                    output_tokens: out_tok,
                    ..UsageMetrics::default()
                },
                "estimated",
            )
        } else {
            (*reported_usage, "settled")
        };
        let cost = if self.is_local {
            MoneyMicros::ZERO
        } else {
            self.rates
                .as_ref()
                .and_then(|r| r.cost_for_dialect(self.dialect, &usage))
                .unwrap_or(self.estimated_cost)
        };
        let req_id = format!("stt:{}", Uuid::now_v7());
        if let Err(err) = self.storage.settle_wallet_reservation_for_request(
            id,
            Some(req_id),
            cost,
            usage.input_tokens,
            usage.output_tokens,
            status.to_owned(),
        ) {
            tracing::warn!(key = err.key.as_key(), "stt wallet settlement failed");
        }
    }
}

impl Drop for SttReservation<'_> {
    fn drop(&mut self) {
        if let Some(id) = self.id.take()
            && let Err(err) = self.storage.release_wallet_reservation(id)
        {
            tracing::error!(key = err.key.as_key(), "stt wallet release failed");
        }
    }
}

/// RAII Wallet Shield session tracker for bidirectional Live Voice sessions.
///
/// If the handshake never completes (`connected == false`), dropping releases the reservation at
/// `$0`. Once connected, dropping (including via task abort on `stop_session`) settles accumulated
/// reported or audio-duration usage so Live Voice never leaks `$0` billing.
#[derive(Debug)]
pub(crate) struct LiveVoiceBilling {
    reservation: Option<SpendReservation>,
    storage: Option<Arc<StorageHandle>>,
    daily_ceiling: Option<MoneyMicros>,
    reserved_estimate: MoneyMicros,
    session_id: String,
    dialect: ProviderDialect,
    rates: Option<ModelRates>,
    system_input_tokens: u64,
    input_pcm_bytes: u64,
    output_pcm_bytes: u64,
    reported_usage: UsageMetrics,
    connected: bool,
}

impl LiveVoiceBilling {
    pub(crate) fn new(
        reservation: SpendReservation,
        dialect: ProviderDialect,
        rates: Option<ModelRates>,
        system_input_tokens: u64,
    ) -> Self {
        Self {
            reservation: Some(reservation),
            storage: None,
            daily_ceiling: None,
            reserved_estimate: MoneyMicros::ZERO,
            session_id: String::new(),
            dialect,
            rates,
            system_input_tokens,
            input_pcm_bytes: 0,
            output_pcm_bytes: 0,
            reported_usage: UsageMetrics::default(),
            connected: false,
        }
    }

    pub(crate) fn with_daily_ceiling(
        mut self,
        storage: Arc<StorageHandle>,
        daily_ceiling: Option<MoneyMicros>,
        reserved_estimate: MoneyMicros,
    ) -> Self {
        self.storage = Some(storage);
        self.daily_ceiling = daily_ceiling;
        self.reserved_estimate = reserved_estimate;
        self
    }

    /// Incrementally enforces `wallet_daily_ceiling_micros` as PCM/usage accumulates during a
    /// live voice session (`R2-E9`).
    pub(crate) fn check_daily_ceiling(&self) -> BistreResult<()> {
        let Some(ceiling) = self.daily_ceiling else {
            return Ok(());
        };
        let (_, current_cost, _) = self.final_settlement();
        if current_cost <= self.reserved_estimate {
            return Ok(());
        }
        let extra_micros = current_cost
            .as_micros()
            .saturating_sub(self.reserved_estimate.as_micros());
        let spent_today = match self.storage.as_ref() {
            Some(s) => s
                .sum_wallet_spend_since_micros(crate::engine_runs::utc_day_start_unix_ms())?
                .as_micros(),
            None => 0,
        };
        let projected = spent_today
            .saturating_add(self.reserved_estimate.as_micros())
            .saturating_add(extra_micros);
        if projected > ceiling.as_micros() {
            return Err(BistreError::with_detail(
                DiagnosticKey::WalletCeilingExceeded,
                "daily_ceiling_exceeded",
            ));
        }
        Ok(())
    }

    pub(crate) fn set_session_id(&mut self, session_id: &str) {
        session_id.clone_into(&mut self.session_id);
    }

    pub(crate) fn mark_connected(&mut self) {
        self.connected = true;
    }

    pub(crate) fn record_input_pcm(&mut self, byte_len: usize) {
        let add = u64::try_from(byte_len).unwrap_or(u64::MAX);
        self.input_pcm_bytes = self.input_pcm_bytes.saturating_add(add);
    }

    pub(crate) fn record_output_pcm(&mut self, byte_len: usize) {
        let add = u64::try_from(byte_len).unwrap_or(u64::MAX);
        self.output_pcm_bytes = self.output_pcm_bytes.saturating_add(add);
    }

    pub(crate) fn record_reported_usage(&mut self, delta: &UsageMetrics) {
        self.reported_usage.input_tokens = self
            .reported_usage
            .input_tokens
            .saturating_add(delta.input_tokens);
        self.reported_usage.output_tokens = self
            .reported_usage
            .output_tokens
            .saturating_add(delta.output_tokens);
        self.reported_usage.output_audio_tokens = self
            .reported_usage
            .output_audio_tokens
            .saturating_add(delta.output_audio_tokens);
        self.reported_usage.cached_input_tokens = self
            .reported_usage
            .cached_input_tokens
            .saturating_add(delta.cached_input_tokens);
    }

    /// Computes final billable usage, micro-USD cost, and settlement status for the session.
    pub(crate) fn final_settlement(&self) -> (UsageMetrics, MoneyMicros, &'static str) {
        let (usage, status) = if self.reported_usage.is_zero() {
            let to_tok = |bytes, hz| {
                let ms = pcm_bytes_to_duration_ms(bytes, hz);
                if ms > 0 {
                    audio_duration_to_tokens(ms)
                } else {
                    0
                }
            };
            let in_audio_tok = to_tok(self.input_pcm_bytes, 16_000);
            let out_audio_tok = to_tok(self.output_pcm_bytes, 24_000);
            (
                UsageMetrics {
                    input_tokens: self.system_input_tokens.saturating_add(in_audio_tok),
                    output_tokens: out_audio_tok,
                    output_audio_tokens: out_audio_tok,
                    ..UsageMetrics::default()
                },
                "estimated",
            )
        } else {
            (self.reported_usage, "settled")
        };
        let cost = self
            .rates
            .as_ref()
            .and_then(|r| r.cost_for_dialect(self.dialect, &usage))
            .unwrap_or(MoneyMicros::ZERO);
        (usage, cost, status)
    }

    /// Settles accumulated session usage once connected; safe to call multiple times.
    pub(crate) fn settle_if_connected(&mut self) {
        if !self.connected {
            return;
        }
        let Some(res) = self.reservation.take() else {
            return;
        };
        let (usage, cost, status) = self.final_settlement();
        let req_id = if self.session_id.is_empty() {
            format!("live:{}", Uuid::now_v7())
        } else {
            format!("live:{}", self.session_id)
        };
        if let Err(err) = res.settle_for_request(
            Some(req_id),
            cost,
            usage.input_tokens,
            usage.output_tokens,
            status.to_owned(),
        ) {
            tracing::warn!(
                key = err.key.as_key(),
                "live voice wallet settlement failed"
            );
        }
    }
}

impl Drop for LiveVoiceBilling {
    fn drop(&mut self) {
        self.settle_if_connected();
    }
}

fn reserve_voice_spend(
    storage: &Arc<StorageHandle>,
    profile: &ProviderProfile,
    model_id: &str,
    estimate: Option<MoneyMicros>,
) -> BistreResult<Option<(SpendReservation, MoneyMicros)>> {
    if crate::net::is_loopback_url(&profile.base_url) {
        return Ok(None);
    }
    let settings = load_wallet_settings(storage)?;
    if estimate.is_none() && settings.wallet_daily_ceiling_micros.is_some() {
        return Err(BistreError::with_detail(
            DiagnosticKey::WalletPriceUnknown,
            "price_unknown",
        ));
    }
    let reserved = estimate.unwrap_or(MoneyMicros::ZERO);
    let reservation = SpendReservation::reserve_with_chat_cap(
        storage,
        None,
        profile.id.clone(),
        model_id.to_owned(),
        reserved,
        settings.wallet_daily_ceiling_micros,
        crate::engine_runs::utc_day_start_unix_ms(),
        None,
        SpendPurpose::Voice,
    )
    .map_err(map_wallet_reserve_err)?;
    Ok(Some((reservation, reserved)))
}

/// Reserves Wallet Shield budget for a Live Voice session (`SpendPurpose::Voice`).
pub(crate) fn reserve_live_voice_billing(
    storage: &Arc<StorageHandle>,
    profile: &ProviderProfile,
    model_id: &str,
    rates: Option<ModelRates>,
    system_prompt: &str,
) -> BistreResult<Option<LiveVoiceBilling>> {
    let sys_tokens = crate::compaction::estimate_tokens_for_model(system_prompt, Some(model_id));
    let init_usage = UsageMetrics {
        input_tokens: sys_tokens,
        ..UsageMetrics::default()
    };
    let estimate = rates
        .as_ref()
        .and_then(|r| r.cost_for_dialect(profile.dialect, &init_usage));
    let Some((reservation, reserved)) = reserve_voice_spend(storage, profile, model_id, estimate)?
    else {
        return Ok(None);
    };
    let daily_ceiling = load_wallet_settings(storage)?.wallet_daily_ceiling_micros;
    Ok(Some(
        LiveVoiceBilling::new(reservation, profile.dialect, rates, sys_tokens).with_daily_ceiling(
            Arc::clone(storage),
            daily_ceiling,
            reserved,
        ),
    ))
}

/// Reserves Wallet Shield budget for Read Aloud TTS using audio-character/duration rates.
pub(crate) fn reserve_tts_billing(
    storage: &Arc<StorageHandle>,
    profile: &ProviderProfile,
    model_id: &str,
    rates: Option<&ModelRates>,
    input_text: &str,
) -> BistreResult<Option<(SpendReservation, MoneyMicros)>> {
    let estimate =
        rates.and_then(|r| crate::voice::estimate_tts_cost_micros(profile.dialect, r, input_text));
    reserve_voice_spend(storage, profile, model_id, estimate)
}
