//! On-demand settled spend breakdown queries (`impl StorageHandle`).

use std::fmt::Write as _;

use bistre_protocol::{
    BistreResult, DailySpendRow, DiagnosticKey, MoneyMicros, PurposeUsage, SpendBreakdownRow,
    SpendPurpose, WalletLedgerStatus, WalletSpendBreakdown,
};
use serde::Serialize;

use super::{StorageHandle, query_all};
use crate::durability::err_detail;

macro_rules! wallet_breakdown_cols {
    () => {
        "COUNT(*), COALESCE(SUM(input_tokens), 0), COALESCE(SUM(output_tokens), 0), COALESCE(SUM(cost_micros), 0)"
    };
}
macro_rules! wallet_settled_filter {
    () => {
        "FROM wallet_ledger WHERE created_at_ms >= ?1 AND status != 'reserved'"
    };
}
macro_rules! wallet_day_utc_expr {
    () => {
        "COALESCE(strftime('%Y-%m-%d', created_at_ms / 1000, 'unixepoch'), '')"
    };
}
macro_rules! wallet_breakdown_by_sql {
    ($col:literal) => {
        concat!(
            "SELECT ",
            $col,
            ", ",
            wallet_breakdown_cols!(),
            " ",
            wallet_settled_filter!(),
            " GROUP BY ",
            $col,
            " ORDER BY COALESCE(SUM(cost_micros), 0) DESC, COUNT(*) DESC, ",
            $col,
            " ASC"
        )
    };
}

const DAILY_SPEND_SQL: &str = concat!(
    "SELECT ",
    wallet_day_utc_expr!(),
    ", ",
    wallet_breakdown_cols!(),
    " ",
    wallet_settled_filter!(),
    " GROUP BY 1 ORDER BY 1 ASC"
);
const SETTLED_LEDGER_ROWS_SQL: &str = concat!(
    "SELECT id, created_at_ms, ",
    wallet_day_utc_expr!(),
    ", thread_id, provider_id, model_id, purpose, status, input_tokens, output_tokens, cost_micros ",
    wallet_settled_filter!(),
    " ORDER BY created_at_ms ASC, id ASC"
);
const USAGE_BY_PURPOSE_SQL: &str = concat!(
    "SELECT purpose, ",
    wallet_breakdown_cols!(),
    " ",
    wallet_settled_filter!(),
    " GROUP BY purpose"
);
const BREAKDOWN_BY_MODEL_SQL: &str = wallet_breakdown_by_sql!("model_id");
const BREAKDOWN_BY_PROVIDER_SQL: &str = wallet_breakdown_by_sql!("provider_id");

#[derive(Debug, Serialize)]
struct ExportedLedgerRow {
    id: String,
    created_at_ms: i64,
    day_utc: String,
    thread_id: Option<String>,
    provider_id: String,
    model_id: String,
    purpose: String,
    status: WalletLedgerStatus,
    input_tokens: u64,
    output_tokens: u64,
    cost_micros: i64,
}

impl StorageHandle {
    /// Settled spend since `since_unix_ms`, one entry per purpose that has any rows, in
    /// [`SpendPurpose::ALL`] order. Open reservations are left out; a row whose purpose this
    /// build does not know fails the read rather than being counted as something else.
    pub fn wallet_usage_by_purpose(&self, since_unix_ms: i64) -> BistreResult<Vec<PurposeUsage>> {
        wallet_usage_by_purpose_on(&*self.open_reader()?, since_unix_ms)
    }

    /// Unified settled spend breakdown since `since_unix_ms` grouped by model, provider,
    /// purpose (each sorted by highest cost first), and UTC day (chronological). Open
    /// reservations are excluded.
    pub fn wallet_spend_breakdown(&self, since_unix_ms: i64) -> BistreResult<WalletSpendBreakdown> {
        let conn = self.open_reader()?;
        // Tie-break on canonical `SpendPurpose::ALL` order so `sort_unstable_by` is deterministic.
        let mut by_purpose = wallet_usage_by_purpose_on(&conn, since_unix_ms)?;
        bistre_protocol::sort_by_thin(&mut by_purpose, &mut |a, b| {
            b.cost
                .cmp(&a.cost)
                .then_with(|| b.requests.cmp(&a.requests))
                .then_with(|| purpose_rank(a.purpose).cmp(&purpose_rank(b.purpose)))
        });
        let (total_requests, total_input_tokens, total_output_tokens, total_cost) = by_purpose
            .iter()
            .fold((0_u64, 0_u64, 0_u64, 0_i64), |(r, i, o, c), row| {
                (
                    r.saturating_add(row.requests),
                    i.saturating_add(row.input_tokens),
                    o.saturating_add(row.output_tokens),
                    c.saturating_add(row.cost.as_micros()),
                )
            });
        Ok(WalletSpendBreakdown {
            total_requests,
            total_input_tokens,
            total_output_tokens,
            total_cost: MoneyMicros::from_micros(total_cost),
            by_model: query_all(
                &conn,
                BREAKDOWN_BY_MODEL_SQL,
                [since_unix_ms],
                map_breakdown_row,
            )?,
            by_provider: query_all(
                &conn,
                BREAKDOWN_BY_PROVIDER_SQL,
                [since_unix_ms],
                map_breakdown_row,
            )?,
            by_purpose,
            by_day: query_daily_spend_rows(&conn, since_unix_ms)?,
        })
    }

    /// Exports settled `wallet_ledger` rows since `since_unix_ms` as CSV or JSON, excluding
    /// open `reserved` entries.
    pub fn export_wallet_ledger(&self, since_unix_ms: i64, format: &str) -> BistreResult<String> {
        let is_json = match format.trim().to_ascii_lowercase().as_str() {
            "csv" => false,
            "json" => true,
            _ => {
                return Err(err_detail(
                    DiagnosticKey::InvalidInput,
                    "wallet_ledger_export_format",
                ));
            }
        };
        let rows = query_settled_ledger_rows(&*self.open_reader()?, since_unix_ms)?;
        if !is_json {
            return format_ledger_csv(&rows);
        }
        let compact = serde_json::to_vec(&rows)
            .map_err(|_| err_detail(DiagnosticKey::ExportFailed, "wallet_ledger_json"))?;
        Ok(bistre_protocol::indent_compact_json(&compact))
    }
}

fn query_daily_spend_rows(
    conn: &rusqlite::Connection,
    since: i64,
) -> BistreResult<Vec<DailySpendRow>> {
    query_all(conn, DAILY_SPEND_SQL, [since], |row| {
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
    since: i64,
) -> BistreResult<Vec<ExportedLedgerRow>> {
    query_all(conn, SETTLED_LEDGER_ROWS_SQL, [since], |r| {
        Ok(ExportedLedgerRow {
            id: r.get(0)?,
            created_at_ms: r.get(1)?,
            day_utc: r.get(2)?,
            thread_id: r.get(3)?,
            provider_id: r.get(4)?,
            model_id: r.get(5)?,
            purpose: r.get(6)?,
            status: crate::query_util::parse_sql_enum(
                7,
                &r.get::<_, String>(7)?,
                WalletLedgerStatus::try_parse,
                "wallet_ledger_status",
            )?,
            input_tokens: u64::try_from(r.get::<_, i64>(8)?).unwrap_or(0),
            output_tokens: u64::try_from(r.get::<_, i64>(9)?).unwrap_or(0),
            cost_micros: r.get(10)?,
        })
    })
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
    for r in rows {
        let [id, day, tid, prov, model, purpose, status] = [
            r.id.as_str(),
            r.day_utc.as_str(),
            r.thread_id.as_deref().unwrap_or(""),
            r.provider_id.as_str(),
            r.model_id.as_str(),
            r.purpose.as_str(),
            r.status.as_str(),
        ]
        .map(escape_csv_field);
        writeln!(
            &mut out,
            "{id},{},{day},{tid},{prov},{model},{purpose},{status},{},{},{}",
            r.created_at_ms, r.input_tokens, r.output_tokens, r.cost_micros
        )
        .map_err(|_| err_detail(DiagnosticKey::ExportFailed, "wallet_ledger_csv"))?;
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
    let mut usage: Vec<PurposeUsage> = query_all(
        conn,
        USAGE_BY_PURPOSE_SQL,
        [since_unix_ms],
        map_breakdown_row,
    )?
    .into_iter()
    .map(|row| {
        let purpose = SpendPurpose::parse(&row.key)
            .ok_or_else(|| err_detail(DiagnosticKey::StorageMigrationFailed, "wallet_purpose"))?;
        Ok(PurposeUsage {
            purpose,
            requests: row.requests,
            input_tokens: row.input_tokens,
            output_tokens: row.output_tokens,
            cost: row.cost,
        })
    })
    .collect::<BistreResult<_>>()?;
    bistre_protocol::sort_by_thin(&mut usage, &mut |a, b| {
        purpose_rank(a.purpose).cmp(&purpose_rank(b.purpose))
    });
    Ok(usage)
}

fn purpose_rank(purpose: SpendPurpose) -> usize {
    SpendPurpose::ALL
        .iter()
        .position(|p| *p == purpose)
        .unwrap_or(usize::MAX)
}
