//! Wallet ledger repository (`impl StorageHandle`): reservations, settlement, and spend sums.

use bistre_protocol::ThinDeserialize;
use std::borrow::Cow;

use super::thread_repo::exec_cached;
use super::{
    BistreError, BistreResult, DiagnosticKey, MoneyMicros, StorageHandle, Uuid, now_unix_ms, params,
};
use crate::durability::{err_detail, query_exists};
use crate::thread_commit::AtomicWalletSettlement;
use bistre_protocol::{SpendPurpose, WalletLedgerStatus};
use serde_json::value::RawValue;

type OpenReservationRow = (String, String, Option<String>, String, String, i64);

pub(crate) struct CommittedMetaSpend {
    request_id: String,
    cost_micros: i64,
    input_tokens: i64,
    output_tokens: i64,
}

#[derive(ThinDeserialize)]
struct CommittedMetaSpendWire<'a> {
    #[thin_serde(default, borrow)]
    request_id: Option<&'a RawValue>,
    #[thin_serde(default, borrow)]
    provider_id: Option<&'a RawValue>,
    #[thin_serde(default, borrow)]
    model_id: Option<&'a RawValue>,
    #[thin_serde(default, borrow)]
    cost_micros: Option<&'a RawValue>,
    #[thin_serde(default, borrow)]
    input_tokens: Option<&'a RawValue>,
    #[thin_serde(default, borrow)]
    output_tokens: Option<&'a RawValue>,
}

fn raw_str<'a>(raw: Option<&'a RawValue>) -> Option<Cow<'a, str>> {
    let s = raw?.get();
    match serde_json::from_str::<&'a str>(s) {
        Ok(borrowed) => Some(Cow::Borrowed(borrowed)),
        Err(_) if s.starts_with('"') => match serde_json::from_str::<String>(s) {
            Ok(owned) => Some(Cow::Owned(owned)),
            Err(_) => None,
        },
        Err(_) => None,
    }
}

fn raw_i64(raw: Option<&RawValue>) -> Option<i64> {
    match serde_json::from_str::<i64>(raw?.get()) {
        Ok(n) => Some(n),
        Err(_) => None,
    }
}

pub(crate) fn extract_committed_meta_spend(
    meta_json: &str,
    expected_provider: &str,
    expected_model: &str,
    expected_job_id: Option<&str>,
) -> Option<CommittedMetaSpend> {
    let Ok(wire) =
        serde_json::from_str::<CommittedMetaSpendWire<'_>>(meta_json).inspect_err(|err| {
            tracing::warn!(error = %err, "unparseable node metadata during wallet reconciliation");
        })
    else {
        return None;
    };
    let req_cow = raw_str(wire.request_id)?;
    let request_id = req_cow.trim();
    let provider_cow = raw_str(wire.provider_id);
    let model_cow = raw_str(wire.model_id);
    let mismatch = |actual: Option<&str>, expected: &str, skip_if_empty: bool| {
        (!skip_if_empty || !expected.is_empty())
            && actual.is_some_and(|v| !v.is_empty() && v != expected)
    };
    if request_id.is_empty()
        || expected_job_id
            .filter(|j| !j.trim().is_empty())
            .is_some_and(|jid| request_id != jid)
        || mismatch(provider_cow.as_deref(), expected_provider, false)
        || mismatch(model_cow.as_deref(), expected_model, true)
    {
        return None;
    }
    let cost_micros = raw_i64(wire.cost_micros).filter(|&c| c > 0)?;
    Some(CommittedMetaSpend {
        request_id: request_id.to_owned(),
        cost_micros,
        input_tokens: raw_i64(wire.input_tokens).unwrap_or(0).max(0),
        output_tokens: raw_i64(wire.output_tokens).unwrap_or(0).max(0),
    })
}

fn reconcile_committed_reservations_tx(tx: &rusqlite::Transaction<'_>) -> BistreResult<usize> {
    let open: Vec<OpenReservationRow> = crate::query_all(
        tx,
        "SELECT id, thread_id, job_id, provider_id, model_id, created_at_ms FROM wallet_ledger WHERE status = 'reserved' AND thread_id IS NOT NULL ORDER BY created_at_ms ASC",
        [],
        |r| {
            Ok((
                r.get(0)?,
                r.get(1)?,
                r.get(2)?,
                r.get(3)?,
                r.get(4)?,
                r.get(5)?,
            ))
        },
    )?;
    let mut reconciled = 0_usize;
    let upd = "UPDATE wallet_ledger SET job_id = ?2, cost_micros = ?3, input_tokens = ?4, output_tokens = ?5, status = 'reconciled' WHERE id = ?1 AND status = 'reserved'";
    for res in open {
        if let Some(s) = find_unsettled_node_spend(tx, &res)? {
            exec_cached(
                tx,
                upd,
                params![
                    res.0,
                    s.request_id,
                    s.cost_micros,
                    s.input_tokens,
                    s.output_tokens
                ],
            )?;
            reconciled = reconciled.saturating_add(1);
        }
    }
    Ok(reconciled)
}

fn find_unsettled_node_spend(
    tx: &rusqlite::Transaction<'_>,
    res: &OpenReservationRow,
) -> BistreResult<Option<CommittedMetaSpend>> {
    let sql = "SELECT provider_meta_json FROM nodes WHERE thread_id = ?1 AND role = 'assistant' AND created_at_ms >= ?2 AND created_at_ms <= ?3 AND provider_meta_json IS NOT NULL ORDER BY rowid ASC";
    let (lo, hi) = (res.5.saturating_sub(5_000), res.5.saturating_add(3_600_000));
    let metas: Vec<String> = crate::query_all(tx, sql, params![&res.1, lo, hi], |r| r.get(0))?;
    let settled =
        "SELECT EXISTS(SELECT 1 FROM wallet_ledger WHERE job_id = ?1 AND status != 'reserved')";
    for meta in metas {
        let Some(spend) = extract_committed_meta_spend(&meta, &res.3, &res.4, res.2.as_deref())
        else {
            continue;
        };
        if !query_exists(tx, settled, &spend.request_id)? {
            return Ok(Some(spend));
        }
    }
    Ok(None)
}

/// Whether `spent + estimate` stays within `cap` (and `spent` has not already reached it).
/// An overflowing sum never fits.
fn fits_under(spent: i64, estimate: MoneyMicros, cap: MoneyMicros) -> bool {
    spent < cap.as_micros()
        && spent
            .checked_add(estimate.as_micros())
            .is_some_and(|after| after <= cap.as_micros())
}

impl StorageHandle {
    /// Records an exact `MoneyMicros` ledger entry with token counts in `wallet_ledger`.
    #[expect(
        clippy::too_many_arguments,
        reason = "Explicit atomic ledger fields keep financial audit writes self-contained."
    )]
    pub fn record_wallet_entry_with_usage(
        &self,
        thread_id: Option<String>,
        provider_id: String,
        model_id: String,
        cost: MoneyMicros,
        input_tokens: u64,
        output_tokens: u64,
        status: WalletLedgerStatus,
        purpose: SpendPurpose,
    ) -> BistreResult<()> {
        let now = now_unix_ms();
        let entry = AtomicWalletSettlement::RecordEntry {
            thread_id,
            provider_id,
            model_id,
            cost,
            input_tokens,
            output_tokens,
            status,
            purpose,
        };
        self.write(move |conn| apply_wallet_settlement_on_conn(conn, &entry, now))
    }

    /// Atomically checks the daily ceiling and optional per-chat cap, then reserves `estimate`
    /// before a paid request. Runs on the single writer so concurrent runs serialize. The row
    /// keeps `purpose` through settlement.
    #[expect(
        clippy::too_many_arguments,
        reason = "one reservation needs every ledger dimension at once"
    )]
    pub fn reserve_wallet_spend_with_chat_cap(
        &self,
        thread_id: Option<String>,
        provider_id: String,
        model_id: String,
        estimate: MoneyMicros,
        ceiling: Option<MoneyMicros>,
        since_unix_ms: i64,
        chat_cap: Option<MoneyMicros>,
        purpose: SpendPurpose,
    ) -> BistreResult<String> {
        if estimate.as_micros() < 0 {
            return Err(err_detail(
                DiagnosticKey::WalletCeilingExceeded,
                "negative_estimate",
            ));
        }
        let (id, now) = (Uuid::now_v7().to_string(), now_unix_ms());
        self.write_tx(move |tx| {
            let since_sql = "SELECT COALESCE(SUM(cost_micros), 0) FROM wallet_ledger WHERE created_at_ms >= ?1";
            let spent = query_micros(tx, since_sql, [since_unix_ms])?.as_micros();
            if ceiling.is_some_and(|c| !fits_under(spent, estimate, c)) {
                return Err(BistreError::new(DiagnosticKey::WalletCeilingExceeded));
            }
            if let Some(cap) = chat_cap {
                let err = || err_detail(DiagnosticKey::WalletCeilingExceeded, "thread_spend_limit");
                let tid = thread_id.as_deref().ok_or_else(err)?;
                let chat_sql = "SELECT COALESCE(SUM(cost_micros), 0) FROM wallet_ledger WHERE thread_id = ?1";
                if !fits_under(query_micros(tx, chat_sql, [tid])?.as_micros(), estimate, cap) {
                    return Err(err());
                }
            }
            let ins = "INSERT INTO wallet_ledger (id, thread_id, job_id, provider_id, model_id, cost_micros, input_tokens, output_tokens, status, created_at_ms, purpose) VALUES (?1, ?2, NULL, ?3, ?4, ?5, 0, 0, 'reserved', ?6, ?7)";
            exec_cached(tx, ins, params![id, thread_id, provider_id, model_id, estimate.as_micros(), now, purpose.as_str()])?;
            Ok(id)
        })
    }

    /// Replaces a reservation with the exact settled cost and deduplicates by `request_id`
    /// (`wallet_ledger.job_id`) so retried usage webhooks/callbacks never double-charge.
    pub fn settle_wallet_reservation_for_request(
        &self,
        reservation_id: String,
        request_id: Option<String>,
        cost: MoneyMicros,
        input_tokens: u64,
        output_tokens: u64,
        status: WalletLedgerStatus,
    ) -> BistreResult<()> {
        let settlement = AtomicWalletSettlement::SettleReservation {
            reservation_id,
            request_id,
            cost,
            input_tokens,
            output_tokens,
            status,
        };
        self.write_tx(move |tx| apply_wallet_settlement_on_conn(tx, &settlement, 0))
    }

    /// Drops an unsettled reservation (request failed, was cancelled before output, or retried).
    pub fn release_wallet_reservation(&self, reservation_id: String) -> BistreResult<()> {
        let sql = "DELETE FROM wallet_ledger WHERE id = ?1 AND status = 'reserved'";
        self.write(move |conn| exec_cached(conn, sql, [reservation_id]).map(|_| ()))
    }

    /// Non-blocking FIFO queued release for [`Self::release_wallet_reservation`].
    /// Returns `Ok(true)` if accepted into the writer queue without blocking the caller.
    pub fn release_wallet_reservation_queued(&self, reservation_id: String) -> BistreResult<bool> {
        let sql = "DELETE FROM wallet_ledger WHERE id = ?1 AND status = 'reserved'";
        self.try_write_queued("release_wallet_reservation", move |conn| {
            exec_cached(conn, sql, [reservation_id]).map(|_| ())
        })
    }

    /// Reconciles committed spend from interrupted turns before dropping remaining stale
    /// reservations; called at engine start when no run is active.
    pub fn release_all_wallet_reservations(&self) -> BistreResult<usize> {
        let has_reserved: bool = crate::query_one(
            &*self.open_reader()?,
            "SELECT EXISTS(SELECT 1 FROM wallet_ledger WHERE status = 'reserved')",
            [],
            |row| row.get(0),
        )?;
        if !has_reserved {
            return Ok(0);
        }
        self.write_tx(|tx| {
            let reconciled = reconcile_committed_reservations_tx(tx)?;
            let deleted = exec_cached(
                tx,
                "DELETE FROM wallet_ledger WHERE status = 'reserved'",
                [],
            )?;
            Ok(reconciled.saturating_add(deleted))
        })
    }

    pub fn sum_wallet_spend_micros(&self) -> BistreResult<MoneyMicros> {
        let sql = "SELECT COALESCE(SUM(cost_micros), 0) FROM wallet_ledger";
        query_micros(&*self.open_reader()?, sql, [])
    }

    /// Returns recorded spend since `since_unix_ms` (e.g., start of current day) in exact `MoneyMicros`.
    pub fn sum_wallet_spend_since_micros(&self, since_unix_ms: i64) -> BistreResult<MoneyMicros> {
        let sql =
            "SELECT COALESCE(SUM(cost_micros), 0) FROM wallet_ledger WHERE created_at_ms >= ?1";
        query_micros(&*self.open_reader()?, sql, [since_unix_ms])
    }

    /// Settled spend of one chat, every purpose and all time (open reservations left out).
    pub fn thread_spend_micros(&self, thread_id: &str) -> BistreResult<MoneyMicros> {
        thread_spend_micros_on(&*self.open_reader()?, thread_id)
    }
}

fn query_micros<P: rusqlite::Params>(
    conn: &rusqlite::Connection,
    sql: &str,
    p: P,
) -> BistreResult<MoneyMicros> {
    crate::query_one(conn, sql, p, |row| row.get(0)).map(MoneyMicros::from_micros)
}

pub(crate) fn thread_spend_micros_on(
    conn: &rusqlite::Connection,
    thread_id: &str,
) -> BistreResult<MoneyMicros> {
    query_micros(
        conn,
        "SELECT COALESCE(SUM(cost_micros), 0) FROM wallet_ledger WHERE thread_id = ?1 AND status != 'reserved'",
        [thread_id],
    )
}

pub(crate) fn apply_wallet_settlement_on_conn(
    conn: &rusqlite::Connection,
    settlement: &AtomicWalletSettlement,
    now_ms: i64,
) -> BistreResult<()> {
    let cap_i64 = |v: u64| i64::try_from(v).unwrap_or(i64::MAX);
    match settlement {
        AtomicWalletSettlement::RecordEntry {
            thread_id,
            provider_id,
            model_id,
            cost,
            input_tokens,
            output_tokens,
            status,
            purpose,
        } => exec_cached(
            conn,
            "INSERT INTO wallet_ledger (id, thread_id, job_id, provider_id, model_id, cost_micros, input_tokens, output_tokens, status, created_at_ms, purpose) VALUES (?1, ?2, NULL, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
            params![Uuid::now_v7().to_string(), thread_id.as_deref(), provider_id, model_id, cost.as_micros(), cap_i64(*input_tokens), cap_i64(*output_tokens), status.as_str(), now_ms, purpose.as_str()],
        )
        .map(|_| ()),
        AtomicWalletSettlement::SettleReservation {
            reservation_id,
            request_id,
            cost,
            input_tokens,
            output_tokens,
            status,
        } => {
            let clean_req = request_id.as_deref().map(str::trim).filter(|r| !r.is_empty());
            let dup = "SELECT EXISTS(SELECT 1 FROM wallet_ledger WHERE job_id = ?1 AND status != 'reserved')";
            if let Some(req_id) = clean_req
                && query_exists(conn, dup, req_id)?
            {
                let del = "DELETE FROM wallet_ledger WHERE id = ?1 AND status = 'reserved'";
                exec_cached(conn, del, [reservation_id])?;
                return Ok(());
            }
            let upd = "UPDATE wallet_ledger SET job_id = COALESCE(?2, job_id), cost_micros = ?3, input_tokens = ?4, output_tokens = ?5, status = ?6 WHERE id = ?1 AND status = 'reserved'";
            let changed = exec_cached(conn, upd, params![reservation_id, clean_req, cost.as_micros(), cap_i64(*input_tokens), cap_i64(*output_tokens), status.as_str()])?;
            (changed == 1)
                .then_some(())
                .ok_or_else(|| err_detail(DiagnosticKey::StorageNotFound, "wallet_reservation"))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::extract_committed_meta_spend;

    #[test]
    fn extract_meta_spend_handles_valid_unknown_and_wrong_typed_fields() {
        let valid = r#"{"request_id":" req-1\u002d0 ","provider_id":"openai","model_id":"test-chat-model","cost_micros":750,"input_tokens":120,"output_tokens":45,"extra":{"nested":[1,2]}}"#;
        let spend =
            extract_committed_meta_spend(valid, "openai", "test-chat-model", Some("req-1-0"));
        assert!(spend.as_ref().is_some_and(|s| {
            s.request_id == "req-1-0"
                && s.cost_micros == 750
                && s.input_tokens == 120
                && s.output_tokens == 45
        }));

        let wrong_opt = r#"{"request_id":"req-2","provider_id":42,"model_id":["x"],"cost_micros":100,"input_tokens":"bad","output_tokens":-9}"#;
        let spend = extract_committed_meta_spend(wrong_opt, "openai", "test-chat-model", None);
        assert!(spend.as_ref().is_some_and(|s| {
            s.request_id == "req-2"
                && s.cost_micros == 100
                && s.input_tokens == 0
                && s.output_tokens == 0
        }));

        assert!(extract_committed_meta_spend("not json", "openai", "m", None).is_none());
        assert!(extract_committed_meta_spend("[]", "openai", "m", None).is_none());
        assert!(
            extract_committed_meta_spend(
                r#"{"request_id":123,"cost_micros":50}"#,
                "openai",
                "m",
                None
            )
            .is_none()
        );
        assert!(
            extract_committed_meta_spend(
                r#"{"request_id":"req-3","cost_micros":"50"}"#,
                "openai",
                "m",
                None
            )
            .is_none()
        );
        assert!(
            extract_committed_meta_spend(
                r#"{"request_id":"req-3","cost_micros":0}"#,
                "openai",
                "m",
                None
            )
            .is_none()
        );
    }
}
