//! On-demand settled spend breakdown queries (`impl StorageHandle`).

use std::fmt::Write as _;

use bistre_protocol::{
    BistreError, BistreResult, DailySpendRow, DiagnosticKey, MoneyMicros, PurposeUsage,
    SpendBreakdownRow, SpendPurpose, WalletSpendBreakdown,
};
use serde::Serialize;

use super::{StorageHandle, query_all};

const WALLET_BREAKDOWN_COLS: &str = "COUNT(*), COALESCE(SUM(input_tokens), 0), \
    COALESCE(SUM(output_tokens), 0), COALESCE(SUM(cost_micros), 0)";
const WALLET_SETTLED_FILTER: &str =
    "FROM wallet_ledger WHERE created_at_ms >= ?1 AND status != 'reserved'";

#[derive(Debug, Serialize)]
struct ExportedLedgerRow {
    id: String,
    created_at_ms: i64,
    day_utc: String,
    thread_id: Option<String>,
    provider_id: String,
    model_id: String,
    purpose: String,
    status: String,
    input_tokens: u64,
    output_tokens: u64,
    cost_micros: i64,
}

impl StorageHandle {
    /// Settled spend since `since_unix_ms`, one entry per purpose that has any rows, in
    /// [`SpendPurpose::ALL`] order. Open reservations are left out; a row whose purpose this
    /// build does not know fails the read rather than being counted as something else.
    pub fn wallet_usage_by_purpose(&self, since_unix_ms: i64) -> BistreResult<Vec<PurposeUsage>> {
        let conn = self.open_reader()?;
        wallet_usage_by_purpose_on(&conn, since_unix_ms)
    }

    /// Unified settled spend breakdown since `since_unix_ms` grouped by model, provider,
    /// purpose (each sorted by highest cost first), and UTC day (chronological). Open
    /// reservations are excluded.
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
        let by_day = query_daily_spend_rows(&conn, since_unix_ms)?;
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
            by_day,
        })
    }

    /// Exports settled `wallet_ledger` rows since `since_unix_ms` as CSV or JSON, excluding
    /// open `reserved` entries.
    pub fn export_wallet_ledger(&self, since_unix_ms: i64, format: &str) -> BistreResult<String> {
        let norm = format.trim().to_ascii_lowercase();
        if norm != "csv" && norm != "json" {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "wallet_ledger_export_format",
            ));
        }
        let rows = query_settled_ledger_rows(&*self.open_reader()?, since_unix_ms)?;
        if norm == "json" {
            return serde_json::to_string_pretty(&rows).map_err(|_| {
                BistreError::with_detail(DiagnosticKey::ExportFailed, "wallet_ledger_json")
            });
        }
        format_ledger_csv(&rows)
    }
}

fn query_daily_spend_rows(
    conn: &rusqlite::Connection,
    since_unix_ms: i64,
) -> BistreResult<Vec<DailySpendRow>> {
    let sql = format!(
        "SELECT COALESCE(strftime('%Y-%m-%d', created_at_ms / 1000, 'unixepoch'), ''), \
         {WALLET_BREAKDOWN_COLS} {WALLET_SETTLED_FILTER} GROUP BY 1 ORDER BY 1 ASC"
    );
    query_all(conn, &sql, [since_unix_ms], |row| {
        let r = map_breakdown_row(row)?;
        Ok(DailySpendRow {
            day_utc: r.key,
            requests: r.requests,
            input_tokens: r.input_tokens,
            output_tokens: r.output_tokens,
            cost: r.cost,
        })
    })
}

fn query_settled_ledger_rows(
    conn: &rusqlite::Connection,
    since_unix_ms: i64,
) -> BistreResult<Vec<ExportedLedgerRow>> {
    query_all(
        conn,
        "SELECT id, created_at_ms,
                COALESCE(strftime('%Y-%m-%d', created_at_ms / 1000, 'unixepoch'), ''),
                thread_id, provider_id, model_id, purpose, status,
                input_tokens, output_tokens, cost_micros
         FROM wallet_ledger WHERE created_at_ms >= ?1 AND status != 'reserved'
         ORDER BY created_at_ms ASC, id ASC",
        [since_unix_ms],
        |row| {
            Ok(ExportedLedgerRow {
                id: row.get(0)?,
                created_at_ms: row.get(1)?,
                day_utc: row.get(2)?,
                thread_id: row.get(3)?,
                provider_id: row.get(4)?,
                model_id: row.get(5)?,
                purpose: row.get(6)?,
                status: row.get(7)?,
                input_tokens: u64::try_from(row.get::<_, i64>(8)?).unwrap_or(0),
                output_tokens: u64::try_from(row.get::<_, i64>(9)?).unwrap_or(0),
                cost_micros: row.get(10)?,
            })
        },
    )
}

fn escape_csv_field(field: &str) -> String {
    if field.contains([',', '"', '\n', '\r']) {
        format!("\"{}\"", field.replace('"', "\"\""))
    } else {
        field.to_owned()
    }
}

fn format_ledger_csv(rows: &[ExportedLedgerRow]) -> BistreResult<String> {
    let mut out = String::from(
        "id,created_at_ms,day_utc,thread_id,provider_id,model_id,purpose,status,input_tokens,output_tokens,cost_micros\n",
    );
    let e = escape_csv_field;
    for r in rows {
        let tid = r.thread_id.as_deref().unwrap_or("");
        writeln!(
            &mut out,
            "{},{},{},{},{},{},{},{},{},{},{}",
            e(&r.id),
            r.created_at_ms,
            e(&r.day_utc),
            e(tid),
            e(&r.provider_id),
            e(&r.model_id),
            e(&r.purpose),
            e(&r.status),
            r.input_tokens,
            r.output_tokens,
            r.cost_micros,
        )
        .map_err(|_| BistreError::with_detail(DiagnosticKey::ExportFailed, "wallet_ledger_csv"))?;
    }
    Ok(out)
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
    let sql =
        format!("SELECT purpose, {WALLET_BREAKDOWN_COLS} {WALLET_SETTLED_FILTER} GROUP BY purpose");
    let mut usage: Vec<PurposeUsage> = query_all(conn, &sql, [since_unix_ms], map_breakdown_row)?
        .into_iter()
        .map(|row| {
            let purpose = SpendPurpose::parse(&row.key).ok_or_else(|| {
                BistreError::with_detail(DiagnosticKey::StorageMigrationFailed, "wallet_purpose")
            })?;
            Ok(PurposeUsage {
                purpose,
                requests: row.requests,
                input_tokens: row.input_tokens,
                output_tokens: row.output_tokens,
                cost: row.cost,
            })
        })
        .collect::<BistreResult<_>>()?;
    usage.sort_by_key(|u| SpendPurpose::ALL.iter().position(|p| *p == u.purpose));
    Ok(usage)
}

fn query_breakdown_by(
    conn: &rusqlite::Connection,
    column: &str,
    since_unix_ms: i64,
) -> BistreResult<Vec<SpendBreakdownRow>> {
    query_all(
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
