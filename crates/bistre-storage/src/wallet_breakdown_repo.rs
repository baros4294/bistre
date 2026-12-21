//! On-demand settled spend breakdown queries (`impl StorageHandle`).

use bistre_protocol::{
    BistreError, BistreResult, DailySpendRow, DiagnosticKey, MoneyMicros, PurposeUsage,
    SpendBreakdownRow, SpendPurpose, WalletSpendBreakdown,
};
use serde::Serialize;

use super::{StorageHandle, map_sqlite_err};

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
        let normalized = format.trim().to_ascii_lowercase();
        if normalized != "csv" && normalized != "json" {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "wallet_ledger_export_format",
            ));
        }
        let conn = self.open_reader()?;
        let rows = query_settled_ledger_rows(&conn, since_unix_ms)?;
        if normalized == "json" {
            return serde_json::to_string_pretty(&rows).map_err(|_| {
                BistreError::with_detail(DiagnosticKey::ExportFailed, "wallet_ledger_json")
            });
        }
        Ok(format_ledger_csv(&rows))
    }
}

fn query_daily_spend_rows(
    conn: &rusqlite::Connection,
    since_unix_ms: i64,
) -> BistreResult<Vec<DailySpendRow>> {
    let rows = query_breakdown_rows(
        conn,
        "SELECT COALESCE(strftime('%Y-%m-%d', created_at_ms / 1000, 'unixepoch'), ''),
                COUNT(*), COALESCE(SUM(input_tokens), 0),
                COALESCE(SUM(output_tokens), 0), COALESCE(SUM(cost_micros), 0)
         FROM wallet_ledger
         WHERE created_at_ms >= ?1 AND status != 'reserved'
         GROUP BY 1
         ORDER BY 1 ASC",
        since_unix_ms,
    )?;
    Ok(rows
        .into_iter()
        .map(|r| DailySpendRow {
            day_utc: r.key,
            requests: r.requests,
            input_tokens: r.input_tokens,
            output_tokens: r.output_tokens,
            cost: r.cost,
        })
        .collect())
}

fn query_settled_ledger_rows(
    conn: &rusqlite::Connection,
    since_unix_ms: i64,
) -> BistreResult<Vec<ExportedLedgerRow>> {
    let mut stmt = conn
        .prepare_cached(
            "SELECT id, created_at_ms,
                    COALESCE(strftime('%Y-%m-%d', created_at_ms / 1000, 'unixepoch'), ''),
                    thread_id, provider_id, model_id, purpose, status,
                    input_tokens, output_tokens, cost_micros
             FROM wallet_ledger
             WHERE created_at_ms >= ?1 AND status != 'reserved'
             ORDER BY created_at_ms ASC, id ASC",
        )
        .map_err(map_sqlite_err)?;
    let rows = stmt
        .query_map([since_unix_ms], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, i64>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, Option<String>>(3)?,
                row.get::<_, String>(4)?,
                row.get::<_, String>(5)?,
                row.get::<_, String>(6)?,
                row.get::<_, String>(7)?,
                row.get::<_, i64>(8)?,
                row.get::<_, i64>(9)?,
                row.get::<_, i64>(10)?,
            ))
        })
        .map_err(map_sqlite_err)?;
    let mut out = Vec::new();
    for row in rows {
        let (
            id,
            created_at_ms,
            day_utc,
            thread_id,
            provider_id,
            model_id,
            purpose,
            status,
            input_tokens,
            output_tokens,
            cost_micros,
        ) = row.map_err(map_sqlite_err)?;
        out.push(ExportedLedgerRow {
            id,
            created_at_ms,
            day_utc,
            thread_id,
            provider_id,
            model_id,
            purpose,
            status,
            input_tokens: u64::try_from(input_tokens).unwrap_or(0),
            output_tokens: u64::try_from(output_tokens).unwrap_or(0),
            cost_micros,
        });
    }
    Ok(out)
}

fn escape_csv_field(field: &str) -> String {
    if field.contains([',', '"', '\n', '\r']) {
        format!("\"{}\"", field.replace('"', "\"\""))
    } else {
        field.to_owned()
    }
}

fn format_ledger_csv(rows: &[ExportedLedgerRow]) -> String {
    let mut out = String::from(
        "id,created_at_ms,day_utc,thread_id,provider_id,model_id,purpose,status,input_tokens,output_tokens,cost_micros\n",
    );
    for row in rows {
        let thread = row.thread_id.as_deref().unwrap_or("");
        let line = [
            escape_csv_field(&row.id),
            row.created_at_ms.to_string(),
            escape_csv_field(&row.day_utc),
            escape_csv_field(thread),
            escape_csv_field(&row.provider_id),
            escape_csv_field(&row.model_id),
            escape_csv_field(&row.purpose),
            escape_csv_field(&row.status),
            row.input_tokens.to_string(),
            row.output_tokens.to_string(),
            row.cost_micros.to_string(),
        ]
        .join(",");
        out.push_str(&line);
        out.push('\n');
    }
    out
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
