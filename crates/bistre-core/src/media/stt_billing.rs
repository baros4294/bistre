//! STT model discovery (catalog/prefs-driven, zero hardcoded model IDs) and Wallet Shield
//! billing reservations for audio transcription fallbacks and Live Voice.

mod live_voice;
mod resolution;
#[cfg(test)]
mod tests;

use std::sync::Arc;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, MoneyMicros, ProviderDialect, ProviderProfile,
    SpendPurpose, UsageMetrics,
};
use bistre_storage::StorageHandle;
use uuid::Uuid;

pub(crate) use live_voice::LiveVoiceBilling;
pub(crate) use resolution::{resolve_dictation_provider, resolve_stt_model};

pub(crate) use super::media_stt_http::{reserve_live_voice_billing, reserve_tts_billing};
use super::pcm_audio::{
    AUDIO_TOKENS_PER_SECOND, audio_duration_to_tokens, estimate_audio_duration_ms,
};
use crate::{provider_prefs::load_provider_advanced, registry::ModelRates};

/// Conservative transcript output tokens per second of speech for pre-flight reservation.
const TRANSCRIPT_OUT_TOKENS_PER_SECOND: u64 = 4;

pub(super) fn map_wallet_reserve_err(err: BistreError) -> BistreError {
    match err.key {
        DiagnosticKey::WalletCeilingExceeded => err,
        other => crate::tool_spill::err_wallet(other.as_key()),
    }
}

pub(super) fn load_wallet_settings(
    storage: &StorageHandle,
) -> BistreResult<bistre_protocol::AppSettings> {
    storage
        .load_settings()
        .map_err(|err| crate::tool_spill::err_wallet(err.key.as_key()))
}

struct SttPreflightEstimate {
    est_in: u64,
    est_out: u64,
    is_local: bool,
}

fn estimate_stt_preflight_for_duration(
    provider: &ProviderProfile,
    duration_ms: u64,
) -> SttPreflightEstimate {
    let est_in = audio_duration_to_tokens(duration_ms);
    let est_out = duration_ms
        .div_ceil(1_000)
        .max(1)
        .saturating_mul(TRANSCRIPT_OUT_TOKENS_PER_SECOND);
    SttPreflightEstimate {
        est_in,
        est_out,
        is_local: bistre_platform::net::is_loopback_url(&provider.base_url),
    }
}

fn estimate_stt_preflight(
    provider: &ProviderProfile,
    mime_type: &str,
    audio_bytes: &[u8],
) -> SttPreflightEstimate {
    let duration_ms = estimate_audio_duration_ms(mime_type, audio_bytes);
    estimate_stt_preflight_for_duration(provider, duration_ms)
}

fn reserve_remote_stt_sync(
    storage: &StorageHandle,
    provider_id: &str,
    dialect: ProviderDialect,
    model_id: &str,
    catalog_rates: Option<ModelRates>,
    est_in: u64,
    est_out: u64,
) -> BistreResult<(String, Option<ModelRates>, MoneyMicros)> {
    let settings = load_wallet_settings(storage)?;
    let adv = load_provider_advanced(storage, provider_id);
    let rates = adv.resolve_rates(model_id, catalog_rates);
    let est_usage = UsageMetrics {
        input_tokens: est_in,
        output_tokens: est_out,
        ..UsageMetrics::default()
    };
    let estimate = rates
        .as_ref()
        .and_then(|r| r.cost_for_dialect(dialect, &est_usage));
    if estimate.is_none() && settings.wallet_daily_ceiling_micros.is_some() {
        return Err(crate::tool_spill::err_price_unknown("price_unknown"));
    }
    let reserved_cost = estimate.unwrap_or(MoneyMicros::ZERO);
    let id = storage
        .reserve_wallet_spend_with_chat_cap(
            None,
            provider_id.to_owned(),
            model_id.to_owned(),
            reserved_cost,
            settings.wallet_daily_ceiling_micros,
            crate::engine_runs::utc_day_start_unix_ms(),
            None,
            SpendPurpose::Voice,
        )
        .map_err(map_wallet_reserve_err)?;
    Ok((id, rates, reserved_cost))
}

/// RAII Wallet Shield spend reservation for one STT fallback request.
///
/// Holds an owned `Arc<StorageHandle>` so reservation, settlement, and drop-time release can
/// run off Tokio async worker threads. Dropping without settling releases the reservation at `$0`.
pub(crate) struct SttReservation {
    storage: Arc<StorageHandle>,
    id: Option<String>,
    dialect: ProviderDialect,
    rates: Option<ModelRates>,
    model_id: String,
    estimated_input_tokens: u64,
    estimated_cost: MoneyMicros,
    is_local: bool,
}

impl SttReservation {
    /// Enforces Wallet Shield ceiling/pricing fail-closed and reserves spend synchronously for a
    /// precomputed audio duration (used inside consolidated blocking hops).
    pub(crate) fn reserve_for_duration(
        storage: &Arc<StorageHandle>,
        provider: &ProviderProfile,
        model_id: &str,
        catalog_rates: Option<ModelRates>,
        duration_ms: u64,
    ) -> BistreResult<Self> {
        let est = estimate_stt_preflight_for_duration(provider, duration_ms);
        let (id, rates, estimated_cost) = if est.is_local {
            (None, None, MoneyMicros::ZERO)
        } else {
            let (id, rates, cost) = reserve_remote_stt_sync(
                storage,
                &provider.id,
                provider.dialect,
                model_id,
                catalog_rates,
                est.est_in,
                est.est_out,
            )?;
            (Some(id), rates, cost)
        };
        Ok(Self {
            storage: Arc::clone(storage),
            id,
            dialect: provider.dialect,
            rates,
            model_id: model_id.to_owned(),
            estimated_input_tokens: est.est_in,
            estimated_cost,
            is_local: est.is_local,
        })
    }

    /// Parses audio duration, enforces Wallet Shield ceiling/pricing fail-closed, and reserves
    /// spend synchronously (for blocking contexts and non-Tokio tests).
    #[cfg(test)]
    pub(crate) fn reserve(
        storage: &Arc<StorageHandle>,
        provider: &ProviderProfile,
        model_id: &str,
        catalog_rates: Option<ModelRates>,
        mime_type: &str,
        audio_bytes: &[u8],
    ) -> BistreResult<Self> {
        let duration_ms = estimate_audio_duration_ms(mime_type, audio_bytes);
        Self::reserve_for_duration(storage, provider, model_id, catalog_rates, duration_ms)
    }

    /// Parses audio duration, enforces Wallet Shield ceiling/pricing fail-closed, and reserves
    /// spend off Tokio async worker threads via `off_worker::blocking`.
    pub(crate) async fn reserve_async(
        storage: &Arc<StorageHandle>,
        provider: &ProviderProfile,
        model_id: &str,
        catalog_rates: Option<ModelRates>,
        mime_type: &str,
        audio_bytes: &[u8],
    ) -> BistreResult<Self> {
        let est = estimate_stt_preflight(provider, mime_type, audio_bytes);
        if est.is_local {
            return Ok(Self {
                storage: Arc::clone(storage),
                id: None,
                dialect: provider.dialect,
                rates: None,
                model_id: model_id.to_owned(),
                estimated_input_tokens: est.est_in,
                estimated_cost: MoneyMicros::ZERO,
                is_local: true,
            });
        }
        let st = Arc::clone(storage);
        let provider_id = provider.id.clone();
        let dialect = provider.dialect;
        let model_owned = model_id.to_owned();
        let (id, rates, estimated_cost) = crate::off_worker::blocking(move || {
            reserve_remote_stt_sync(
                &st,
                &provider_id,
                dialect,
                &model_owned,
                catalog_rates,
                est.est_in,
                est.est_out,
            )
        })
        .await?;
        Ok(Self {
            storage: Arc::clone(storage),
            id: Some(id),
            dialect,
            rates,
            model_id: model_id.to_owned(),
            estimated_input_tokens: est.est_in,
            estimated_cost,
            is_local: false,
        })
    }

    fn build_settlement(
        &self,
        reported_seconds: Option<u64>,
        reported_usage: &UsageMetrics,
        transcript: &str,
    ) -> (
        UsageMetrics,
        MoneyMicros,
        bistre_protocol::WalletLedgerStatus,
        String,
    ) {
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
                bistre_protocol::WalletLedgerStatus::Estimated,
            )
        } else {
            (
                *reported_usage,
                bistre_protocol::WalletLedgerStatus::Settled,
            )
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
        (usage, cost, status, req_id)
    }

    /// Settles actual reported or audio-duration usage into `wallet_ledger` off Tokio worker
    /// threads on STT success.
    pub(crate) async fn settle_async(
        mut self,
        reported_seconds: Option<u64>,
        reported_usage: &UsageMetrics,
        transcript: &str,
    ) {
        let Some(id) = self.id.take() else {
            return;
        };
        let (usage, cost, status, req_id) =
            self.build_settlement(reported_seconds, reported_usage, transcript);
        let storage = Arc::clone(&self.storage);
        let res = crate::off_worker::blocking(move || {
            storage.settle_wallet_reservation_for_request(
                id,
                Some(req_id),
                cost,
                usage.input_tokens,
                usage.output_tokens,
                status,
            )
        })
        .await;
        crate::events::note_write("stt_wallet_settlement", res);
    }

    /// Explicitly releases an unsettled reservation off Tokio worker threads on STT error.
    pub(crate) async fn release_async(mut self) {
        let Some(id) = self.id.take() else {
            return;
        };
        let storage = Arc::clone(&self.storage);
        if let Err(err) =
            crate::off_worker::blocking(move || storage.release_wallet_reservation(id)).await
        {
            tracing::error!(key = err.key.as_key(), "stt wallet release failed");
        }
    }
}

impl Drop for SttReservation {
    fn drop(&mut self) {
        let Some(id) = self.id.take() else {
            return;
        };
        let storage = Arc::clone(&self.storage);
        let release = move || {
            if let Err(err) = storage.release_wallet_reservation(id) {
                tracing::error!(key = err.key.as_key(), "stt wallet release failed");
            }
        };
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            drop(crate::task_spawn::spawn_blocking_on_erased(
                &handle, release,
            ));
        } else {
            release();
        }
    }
}
