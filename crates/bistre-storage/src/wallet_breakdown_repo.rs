//! On-demand settled spend breakdown queries (`impl StorageHandle`).

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, MoneyMicros, PurposeUsage, SpendBreakdownRow,
    SpendPurpose, WalletSpendBreakdown,
};

use super::StorageHandle;

const WALLET_BREAKDOWN_COLS: &str = "COUNT(*), COALESCE(SUM(input_tokens), 0), \
    COALESCE(SUM(output_tokens), 0), COALESCE(SUM(cost_micros), 0)";
const WALLET_SETTLED_FILTER: &str =
    "FROM wallet_ledger WHERE created_at_ms >= ?1 AND status != 'reserved'";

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
        let by_model = query_breakdown_by(&conn, "model_id", since_unix_ms)?;
        let by_provider = query_breakdown_by(&conn, "provider_id", since_unix_ms)?;
        // `wallet_usage_by_purpose_on` already orders by `SpendPurpose::ALL`, and `sort_by` is
        // stable, so ties on `(cost, requests)` preserve canonical `SpendPurpose::ALL` order.
        let mut by_purpose = wallet_usage_by_purpose_on(&conn, since_unix_ms)?;
        by_purpose.sort_by(|a, b| {
            b.cost
                .cmp(&a.cost)
                .then_with(|| b.requests.cmp(&a.requests))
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

fn map_breakdown_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<SpendBreakdownRow> {
    Ok(SpendBreakdownRow {
        key: row.get(0)?,
        requests: u64::try_from(row.get::<_, i64>(1)?).unwrap_or(0),
        input_tokens: u64::try_from(row.get::<_, i64>(2)?).unwrap_or(0),
        output_tokens: u64::try_from(row.get::<_, i64>(3)?).unwrap_or(0),
        cost: MoneyMicros::from_micros(row.get(4)?),
    })
}

fn wallet_usage_by_purpose_on(
    conn: &rusqlite::Connection,
    since_unix_ms: i64,
) -> BistreResult<Vec<PurposeUsage>> {
    let rows = crate::query_all(
        conn,
        &format!(
            "SELECT purpose, {WALLET_BREAKDOWN_COLS} {WALLET_SETTLED_FILTER} GROUP BY purpose"
        ),
        [since_unix_ms],
        map_breakdown_row,
    )?;
    let mut usage = Vec::with_capacity(rows.len());
    for row in rows {
        let purpose = SpendPurpose::parse(&row.key).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::StorageMigrationFailed, "wallet_purpose")
        })?;
        usage.push(PurposeUsage {
            purpose,
            requests: row.requests,
            input_tokens: row.input_tokens,
            output_tokens: row.output_tokens,
            cost: row.cost,
        });
    }
    usage.sort_by_key(|u| SpendPurpose::ALL.iter().position(|p| *p == u.purpose));
    Ok(usage)
}

fn query_breakdown_by(
    conn: &rusqlite::Connection,
    column: &str,
    since_unix_ms: i64,
) -> BistreResult<Vec<SpendBreakdownRow>> {
    crate::query_all(
        conn,
        &format!(
            "SELECT {column}, {WALLET_BREAKDOWN_COLS} {WALLET_SETTLED_FILTER} \
             GROUP BY {column} \
             ORDER BY COALESCE(SUM(cost_micros), 0) DESC, COUNT(*) DESC, {column} ASC"
        ),
        [since_unix_ms],
        map_breakdown_row,
    )
}
