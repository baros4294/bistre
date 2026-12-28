//! Wallet Shield session billing tracker for bidirectional Live Voice sessions.

use std::sync::Arc;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, MoneyMicros, ProviderDialect, UsageMetrics,
};
use bistre_storage::StorageHandle;
use uuid::Uuid;

use super::super::pcm_audio::{audio_duration_to_tokens, pcm_bytes_to_duration_ms};
use crate::{registry::ModelRates, wallet::SpendReservation};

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
    /// live voice session.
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
        let u = &mut self.reported_usage;
        for (dst, add) in [
            (&mut u.input_tokens, delta.input_tokens),
            (&mut u.output_tokens, delta.output_tokens),
            (&mut u.output_audio_tokens, delta.output_audio_tokens),
            (&mut u.cached_input_tokens, delta.cached_input_tokens),
        ] {
            *dst = dst.saturating_add(add);
        }
    }

    /// Computes final billable usage, micro-USD cost, and settlement status for the session.
    pub(crate) fn final_settlement(
        &self,
    ) -> (
        UsageMetrics,
        MoneyMicros,
        bistre_protocol::WalletLedgerStatus,
    ) {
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
                bistre_protocol::WalletLedgerStatus::Estimated,
            )
        } else {
            (
                self.reported_usage,
                bistre_protocol::WalletLedgerStatus::Settled,
            )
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
            status,
        ) {
            crate::events::warn_err(&err, "live voice wallet settlement failed");
        }
    }
}

impl Drop for LiveVoiceBilling {
    fn drop(&mut self) {
        self.settle_if_connected();
    }
}
