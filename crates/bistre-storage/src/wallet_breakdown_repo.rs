//! On-demand settled spend breakdown queries (`impl StorageHandle`).

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, MoneyMicros, PurposeUsage, SpendBreakdownRow,
    SpendPurpose, WalletSpendBreakdown,
};

use super::{StorageHandle, map_sqlite_err};

impl StorageHandle {
    /// Settled spend since `since_unix_ms`, one entry per purpose that has any rows, in
    /// [`SpendPurpose::ALL`] order. Open reservations are left out; a row whose purpose this
    /// build does not know fails the read rather than being counted as something else.
    pub fn wallet_usage_by_purpose(&self, since_unix_ms: i64) -> BistreResult<Vec<PurposeUsage>> {
        let conn = self.open_reader()?;
        wallet_usage_by_purpose_on(&conn, since_unix_ms)
    }

    /// Unified settled spend breakdown since `since_unix_ms` grouped by model, provider, and
    /// purpose (each sorted by highest cost first). Open reservations are excluded.
    pub fn wallet_spend_breakdown(&self, since_unix_ms: i64) -> BistreResult<WalletSpendBreakdown> {
        let conn = self.open_reader()?;
        let by_model = query_breakdown_rows(
            &conn,
            "SELECT model_id, COUNT(*), COALESCE(SUM(input_tokens), 0),
                    COALESCE(SUM(output_tokens), 0), COALESCE(SUM(cost_micros), 0)
             FROM wallet_ledger WHERE created_at_ms >= ?1 AND status != 'reserved'
             GROUP BY model_id
             ORDER BY COALESCE(SUM(cost_micros), 0) DESC, COUNT(*) DESC, model_id ASC",
            since_unix_ms,
        )?;
        let by_provider = query_breakdown_rows(
            &conn,
            "SELECT provider_id, COUNT(*), COALESCE(SUM(input_tokens), 0),
                    COALESCE(SUM(output_tokens), 0), COALESCE(SUM(cost_micros), 0)
             FROM wallet_ledger WHERE created_at_ms >= ?1 AND status != 'reserved'
             GROUP BY provider_id
             ORDER BY COALESCE(SUM(cost_micros), 0) DESC, COUNT(*) DESC, provider_id ASC",
            since_unix_ms,
        )?;
        let mut by_purpose = wallet_usage_by_purpose_on(&conn, since_unix_ms)?;
        by_purpose.sort_by(|a, b| {
            b.cost
                .cmp(&a.cost)
                .then_with(|| b.requests.cmp(&a.requests))
                .then_with(|| {
                    let pa = SpendPurpose::ALL.iter().position(|p| *p == a.purpose);
                    let pb = SpendPurpose::ALL.iter().position(|p| *p == b.purpose);
                    pa.cmp(&pb)
                })
        });
        let (mut total_requests, mut total_in, mut total_out, mut total_cost) =
            (0_u64, 0_u64, 0_u64, 0_i64);
        for row in &by_purpose {
            total_requests = total_requests.saturating_add(row.requests);
            total_in = total_in.saturating_add(row.input_tokens);
            total_out = total_out.saturating_add(row.output_tokens);
            total_cost = total_cost.saturating_add(row.cost.as_micros());
        }
        Ok(WalletSpendBreakdown {
            total_requests,
            total_input_tokens: total_in,
            total_output_tokens: total_out,
            total_cost: MoneyMicros::from_micros(total_cost),
            by_model,
            by_provider,
            by_purpose,
        })
    }
}

fn wallet_usage_by_purpose_on(
    conn: &rusqlite::Connection,
    since_unix_ms: i64,
) -> BistreResult<Vec<PurposeUsage>> {
    let mut stmt = conn
        .prepare_cached(
            "SELECT purpose, COUNT(*), COALESCE(SUM(input_tokens), 0),
                    COALESCE(SUM(output_tokens), 0), COALESCE(SUM(cost_micros), 0)
             FROM wallet_ledger WHERE created_at_ms >= ?1 AND status != 'reserved'
             GROUP BY purpose",
        )
        .map_err(map_sqlite_err)?;
    let rows = stmt
        .query_map([since_unix_ms], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, i64>(1)?,
                row.get::<_, i64>(2)?,
                row.get::<_, i64>(3)?,
                row.get::<_, i64>(4)?,
            ))
        })
        .map_err(map_sqlite_err)?;
    let mut usage = Vec::new();
    for row in rows {
        let (raw, requests, input, output, cost) = row.map_err(map_sqlite_err)?;
        let purpose = SpendPurpose::parse(&raw).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::StorageMigrationFailed, "wallet_purpose")
        })?;
        usage.push(PurposeUsage {
            purpose,
            requests: u64::try_from(requests).unwrap_or(0),
            input_tokens: u64::try_from(input).unwrap_or(0),
            output_tokens: u64::try_from(output).unwrap_or(0),
            cost: MoneyMicros::from_micros(cost),
        });
    }
    usage.sort_by_key(|u| SpendPurpose::ALL.iter().position(|p| *p == u.purpose));
    Ok(usage)
}

fn query_breakdown_rows(
    conn: &rusqlite::Connection,
    sql: &str,
    since_unix_ms: i64,
) -> BistreResult<Vec<SpendBreakdownRow>> {
    let mut stmt = conn.prepare_cached(sql).map_err(map_sqlite_err)?;
    let rows = stmt
        .query_map([since_unix_ms], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, i64>(1)?,
                row.get::<_, i64>(2)?,
                row.get::<_, i64>(3)?,
                row.get::<_, i64>(4)?,
            ))
        })
        .map_err(map_sqlite_err)?;
    let mut out = Vec::new();
    for row in rows {
        let (key, requests, input, output, cost) = row.map_err(map_sqlite_err)?;
        out.push(SpendBreakdownRow {
            key,
            requests: u64::try_from(requests).unwrap_or(0),
            input_tokens: u64::try_from(input).unwrap_or(0),
            output_tokens: u64::try_from(output).unwrap_or(0),
            cost: MoneyMicros::from_micros(cost),
        });
    }
    Ok(out)
}
