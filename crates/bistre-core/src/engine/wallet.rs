//! Wallet Shield spend reservations (Spec 06, ADR-0009).
//!
//! Every paid request first reserves spend on the single SQLite writer, so concurrent runs and
//! sub-agents can never overshoot the daily ceiling together. A [`SpendReservation`] can only
//! be created by [`SpendReservation::reserve`]; dropping it unsettled releases the reservation.

use std::sync::Arc;

use bistre_protocol::{
    BistreResult, DiagnosticKey, MoneyMicros, SpendPurpose, UsageMetrics, WalletLedgerStatus,
};
use bistre_storage::StorageHandle;

/// An outstanding spend reservation for one paid request.
#[derive(Debug)]
pub(crate) struct SpendReservation {
    storage: Arc<StorageHandle>,
    id: Option<String>,
    reserved_micros: MoneyMicros,
}

impl SpendReservation {
    /// Checks the daily ceiling (settled + reserved spend since `since_unix_ms`) and the
    /// per-chat cap (the chat's whole ledger spend), then reserves `estimate`. Fails closed: any
    /// storage error denies the request. Books the spend as chat use.
    pub(crate) fn reserve(
        storage: &Arc<StorageHandle>,
        thread_id: Option<String>,
        provider_id: String,
        model_id: String,
        estimate: MoneyMicros,
        ceiling: Option<MoneyMicros>,
        since_unix_ms: i64,
    ) -> BistreResult<Self> {
        Self::reserve_with_chat_cap(
            storage,
            thread_id,
            provider_id,
            model_id,
            estimate,
            ceiling,
            since_unix_ms,
            None,
            SpendPurpose::Chat,
        )
    }

    /// [`Self::reserve`] with the chat's own cap checked in the same transaction, booked under
    /// `purpose`.
    #[expect(
        clippy::too_many_arguments,
        reason = "one reservation needs every ledger dimension at once"
    )]
    pub(crate) fn reserve_with_chat_cap(
        storage: &Arc<StorageHandle>,
        thread_id: Option<String>,
        provider_id: String,
        model_id: String,
        estimate: MoneyMicros,
        ceiling: Option<MoneyMicros>,
        since_unix_ms: i64,
        chat_cap: Option<MoneyMicros>,
        purpose: SpendPurpose,
    ) -> BistreResult<Self> {
        let id = storage.reserve_wallet_spend_with_chat_cap(
            thread_id,
            provider_id,
            model_id,
            estimate,
            ceiling,
            since_unix_ms,
            chat_cap,
            purpose,
        )?;
        Ok(Self {
            storage: Arc::clone(storage),
            id: Some(id),
            reserved_micros: estimate,
        })
    }

    /// Returns the preflight-reserved cost in micro-USD.
    pub(crate) const fn reserved_micros(&self) -> MoneyMicros {
        self.reserved_micros
    }

    /// Returns the underlying SQLite reservation row ID when still armed.
    #[must_use]
    pub(crate) fn reservation_id(&self) -> Option<&str> {
        self.id.as_deref()
    }

    /// Marks the reservation as settled inside an external SQLite transaction so `Drop` will not release it.
    pub(crate) fn disarm(&mut self) {
        self.id = None;
    }

    /// Loads daily/thread spend limits, verifies pricing when capped, and reserves wallet spend.
    /// Pass `Some(MoneyMicros::ZERO)` for `estimate` when unpriced requests are allowed.
    pub(crate) fn reserve_capped(
        storage: &Arc<StorageHandle>,
        thread_id: Option<&str>,
        provider_id: String,
        model: String,
        estimate: Option<MoneyMicros>,
        purpose: SpendPurpose,
    ) -> BistreResult<Self> {
        let settings = storage.load_settings().map_err(|err| {
            tracing::error!(
                key = err.key.as_key(),
                "wallet reservation denied: settings could not be loaded"
            );
            crate::tool_spill::err_wallet(err.key.as_key())
        })?;
        let chat_cap = match thread_id {
            Some(tid) => crate::provider_prefs::load_thread_spend_limit(storage, tid)?,
            None => None,
        };
        let capped = settings.wallet_daily_ceiling_micros.is_some() || chat_cap.is_some();
        let amount = match estimate {
            Some(cost) => cost,
            None if capped => {
                return Err(crate::tool_spill::err_price_unknown("price_unknown"));
            }
            None => MoneyMicros::ZERO,
        };
        Self::reserve_with_chat_cap(
            storage,
            thread_id.map(str::to_owned),
            provider_id,
            model,
            amount,
            settings.wallet_daily_ceiling_micros,
            crate::turn_context::utc_day_start_unix_ms(),
            chat_cap,
            purpose,
        )
        .map_err(|err| match err.key {
            DiagnosticKey::WalletCeilingExceeded => err,
            other => crate::tool_spill::err_wallet(other.as_key()),
        })
    }

    /// Replaces the reservation with the exact cost of the finished request.
    pub(crate) fn settle(
        self,
        cost: MoneyMicros,
        input_tokens: u64,
        output_tokens: u64,
        status: WalletLedgerStatus,
    ) -> BistreResult<()> {
        self.settle_for_request(None, cost, input_tokens, output_tokens, status)
    }

    /// Replaces the reservation with the exact cost and deduplicates by provider `request_id`.
    pub(crate) fn settle_for_request(
        mut self,
        request_id: Option<String>,
        cost: MoneyMicros,
        input_tokens: u64,
        output_tokens: u64,
        status: WalletLedgerStatus,
    ) -> BistreResult<()> {
        let Some(id) = self.id.take() else {
            return Ok(());
        };
        self.storage.settle_wallet_reservation_for_request(
            id,
            request_id,
            cost,
            input_tokens,
            output_tokens,
            status,
        )
    }
}

impl Drop for SpendReservation {
    fn drop(&mut self) {
        let Some(id) = self.id.take() else {
            return;
        };
        match self.storage.release_wallet_reservation_queued(id.clone()) {
            Ok(true) => {}
            Ok(false) => {
                let storage = Arc::clone(&self.storage);
                if tokio::runtime::Handle::try_current().is_ok() {
                    drop(crate::task_spawn::spawn_blocking_erased(move || {
                        if let Err(err) = storage.release_wallet_reservation(id) {
                            tracing::error!(
                                key = err.key.as_key(),
                                "wallet reservation offloaded release failed"
                            );
                        }
                    }));
                } else if let Err(err) = storage.release_wallet_reservation(id) {
                    tracing::error!(key = err.key.as_key(), "wallet reservation release failed");
                }
            }
            Err(err) => {
                // The startup sweep (`release_all_wallet_reservations`) removes it on next launch.
                tracing::error!(key = err.key.as_key(), "wallet reservation release failed");
            }
        }
    }
}

/// The usage a sent request is billed for.
///
/// Some providers send usage only in their final frame (`OpenAI` Responses `response.completed`,
/// the Chat Completions usage chunk), so a stopped or broken stream carries none. A sent request
/// is never free: when the provider reported nothing, bill the reserved input estimate plus the
/// output counted locally. Returns the usage and whether it was estimated.
pub(crate) fn billable_usage(
    reported: &UsageMetrics,
    estimated_input_tokens: u64,
    counted_output_tokens: u64,
) -> (UsageMetrics, bool) {
    let has_input = reported.input_tokens > 0
        || reported.cached_input_tokens > 0
        || reported.cache_creation_input_tokens > 0
        || reported.cache_creation_1h_input_tokens > 0;
    let has_output = reported.output_tokens > 0
        || reported.reasoning_tokens > 0
        || reported.output_image_tokens > 0
        || reported.output_audio_tokens > 0;
    if has_input && has_output {
        return (*reported, false);
    }
    let mut usage = *reported;
    let mut estimated = false;
    if !has_input && estimated_input_tokens > 0 {
        usage.input_tokens = estimated_input_tokens;
        estimated = true;
    }
    if !has_output && counted_output_tokens > 0 {
        usage.output_tokens = counted_output_tokens;
        estimated = true;
    }
    (usage, estimated)
}

/// Computes the incremental pre-flight Wallet Shield surcharge beyond base history input tokens:
/// tool schema input tokens, paid server-tool fees (search / code execution), and service-tier
/// multiplier delta (priority / fast > 1x).
pub(crate) fn estimate_preflight_surcharge(
    rates: &crate::registry::ModelRates,
    base_input_tokens: u64,
    schema_tokens: u64,
    paid_tools: crate::paid_tools::PaidTools,
    service_tier: bistre_protocol::ServiceTier,
) -> MoneyMicros {
    let mut extra: i64 = 0;
    if schema_tokens > 0 && rates.input_per_mtok > 0 {
        let schema_cost =
            (i128::from(schema_tokens) * i128::from(rates.input_per_mtok)) / 1_000_000;
        extra = extra.saturating_add(i64::try_from(schema_cost).unwrap_or(i64::MAX));
    }
    if paid_tools.search
        && let Some(search_fee) = rates.per_search_micros.filter(|&v| v > 0)
    {
        extra = extra.saturating_add(search_fee);
    }
    if paid_tools.code
        && let Some(code_fee) = rates.per_code_session_micros.filter(|&v| v > 0)
    {
        extra = extra.saturating_add(code_fee);
    }
    let bps = rates.tier_reserve_bps(service_tier);
    if bps > 10_000 && rates.input_per_mtok > 0 {
        let total_in = base_input_tokens.saturating_add(schema_tokens);
        let base_in_cost = (i128::from(total_in) * i128::from(rates.input_per_mtok)) / 1_000_000;
        let delta_bps = i128::from(bps - 10_000);
        let tier_delta = (base_in_cost * delta_bps) / 10_000;
        extra = extra.saturating_add(i64::try_from(tier_delta).unwrap_or(i64::MAX));
    }
    MoneyMicros::from_micros(extra.max(0))
}
#[cfg(test)]
mod tests {
    use super::*;

    fn open() -> Result<(tempfile::TempDir, Arc<StorageHandle>), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("w.sqlite"))?;
        Ok((dir, storage))
    }

    #[test]
    fn concurrent_reservations_cannot_overshoot_the_ceiling()
    -> Result<(), Box<dyn std::error::Error>> {
        let (_dir, storage) = open()?;
        let cap = Some(MoneyMicros::from_micros(1_000));
        // The first run reserves an estimate that reaches the cap; a second concurrent run is
        // denied even though nothing has settled yet.
        let first = SpendReservation::reserve(
            &storage,
            None,
            "p".into(),
            "m".into(),
            MoneyMicros::from_micros(1_000),
            cap,
            0,
        )?;
        let second = SpendReservation::reserve(
            &storage,
            None,
            "p".into(),
            "m".into(),
            MoneyMicros::from_micros(1),
            cap,
            0,
        );
        assert_eq!(
            second.err().map(|e| e.key),
            Some(DiagnosticKey::WalletCeilingExceeded)
        );
        // Releasing (drop without settle) frees the budget again.
        drop(first);
        let third = SpendReservation::reserve(
            &storage,
            None,
            "p".into(),
            "m".into(),
            MoneyMicros::from_micros(1),
            cap,
            0,
        )?;
        third.settle(
            MoneyMicros::from_micros(7),
            10,
            20,
            WalletLedgerStatus::Settled,
        )?;
        assert_eq!(
            storage.sum_wallet_spend_since_micros(0)?,
            MoneyMicros::from_micros(7)
        );
        Ok(())
    }

    #[test]
    fn startup_sweep_releases_orphaned_reservations() -> Result<(), Box<dyn std::error::Error>> {
        let (_dir, storage) = open()?;
        let orphan = SpendReservation::reserve(
            &storage,
            None,
            "p".into(),
            "m".into(),
            MoneyMicros::from_micros(500),
            None,
            0,
        )?;
        // Simulate a crash: the guard never runs.
        let _crashed = std::mem::ManuallyDrop::new(orphan);
        assert_eq!(
            storage.sum_wallet_spend_since_micros(0)?,
            MoneyMicros::from_micros(500)
        );
        assert_eq!(storage.release_all_wallet_reservations()?, 1);
        assert_eq!(storage.sum_wallet_spend_since_micros(0)?, MoneyMicros::ZERO);
        Ok(())
    }

    #[test]
    fn duplicate_request_id_settles_spend_once() -> Result<(), Box<dyn std::error::Error>> {
        let (_dir, storage) = open()?;
        let first = SpendReservation::reserve(
            &storage,
            None,
            "p".into(),
            "m".into(),
            MoneyMicros::from_micros(50),
            None,
            0,
        )?;
        first.settle_for_request(
            Some("req_abc123".into()),
            MoneyMicros::from_micros(42),
            100,
            20,
            WalletLedgerStatus::Settled,
        )?;
        let dup = SpendReservation::reserve(
            &storage,
            None,
            "p".into(),
            "m".into(),
            MoneyMicros::from_micros(50),
            None,
            0,
        )?;
        dup.settle_for_request(
            Some("req_abc123".into()),
            MoneyMicros::from_micros(42),
            100,
            20,
            WalletLedgerStatus::Settled,
        )?;
        assert_eq!(
            storage.sum_wallet_spend_since_micros(0)?,
            MoneyMicros::from_micros(42)
        );
        Ok(())
    }

    /// A stream stopped before its usage frame is billed as sent, not at $0.
    #[test]
    fn a_request_without_reported_usage_is_billed_from_the_estimate() {
        let (usage, estimated) = billable_usage(&UsageMetrics::default(), 1_200, 340);
        assert!(estimated);
        assert_eq!((usage.input_tokens, usage.output_tokens), (1_200, 340));

        let reported = UsageMetrics {
            input_tokens: 900,
            output_tokens: 50,
            ..UsageMetrics::default()
        };
        let (usage, estimated) = billable_usage(&reported, 1_200, 340);
        assert!(!estimated, "reported usage is always preferred");
        assert_eq!((usage.input_tokens, usage.output_tokens), (900, 50));
    }
}
