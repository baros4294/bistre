//! On-demand settled spend breakdown queries (`impl StorageHandle`).

use std::collections::HashMap;
use std::fmt::Write as _;

use bistre_protocol::{
    BistreResult, DailySpendRow, DiagnosticKey, MoneyMicros, PurposeUsage, SpendBreakdownRow,
    SpendPurpose, WalletLedgerStatus, WalletSpendBreakdown,
};
use serde::Serialize;

use super::{StorageHandle, query_all};
use crate::durability::{err_detail, map_sqlite_err};
use crate::node_lookup::{SnapshotConn, with_deferred_snapshot};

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
const WALLET_SPEND_BREAKDOWN_SQL: &str = concat!(
    "SELECT model_id, provider_id, purpose, created_at_ms, input_tokens, output_tokens, cost_micros ",
    wallet_settled_filter!()
);

#[derive(Default, Clone, Copy)]
struct SpendAccum {
    requests: u64,
    input_tokens: u64,
    output_tokens: u64,
    cost_micros: i64,
}

impl SpendAccum {
    fn add(&mut self, input_tokens: u64, output_tokens: u64, cost_micros: i64) {
        self.requests = self.requests.saturating_add(1);
        self.input_tokens = self.input_tokens.saturating_add(input_tokens);
        self.output_tokens = self.output_tokens.saturating_add(output_tokens);
        self.cost_micros = self.cost_micros.saturating_add(cost_micros);
    }
}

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
        with_deferred_snapshot(self, "wallet_spend_breakdown", |snap| {
            wallet_spend_breakdown_on(snap, since_unix_ms)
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

/// Lowest civil day index (`0000-01-01`) and highest (`9999-12-31`) formatted by SQLite `strftime`.
const MIN_STRFTIME_UTC_DAY: i64 = -719_528;
const MAX_STRFTIME_UTC_DAY: i64 = 2_932_896;

fn utc_day_bucket(created_at_ms: i64) -> Option<i64> {
    let day = (created_at_ms / 1000).div_euclid(86_400);
    (MIN_STRFTIME_UTC_DAY..=MAX_STRFTIME_UTC_DAY)
        .contains(&day)
        .then_some(day)
}

fn format_utc_day_bucket(day: Option<i64>) -> String {
    let Some(day) = day else {
        return String::new();
    };
    let z = day + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = y + i64::from(m <= 2);
    format!("{year:04}-{m:02}-{d:02}")
}

fn accum_string_key(
    map: &mut HashMap<String, SpendAccum>,
    key: &str,
    in_tok: u64,
    out_tok: u64,
    cost_micros: i64,
) {
    if let Some(entry) = map.get_mut(key) {
        entry.add(in_tok, out_tok, cost_micros);
    } else {
        let mut acc = SpendAccum::default();
        acc.add(in_tok, out_tok, cost_micros);
        map.insert(key.to_owned(), acc);
    }
}

fn finalize_breakdown_rows(map: HashMap<String, SpendAccum>) -> Vec<SpendBreakdownRow> {
    let mut rows: Vec<SpendBreakdownRow> = map
        .into_iter()
        .map(|(key, acc)| SpendBreakdownRow {
            key,
            requests: acc.requests,
            input_tokens: acc.input_tokens,
            output_tokens: acc.output_tokens,
            cost: MoneyMicros::from_micros(acc.cost_micros),
        })
        .collect();
    bistre_protocol::sort_by_thin(&mut rows, &mut |a, b| {
        b.cost
            .cmp(&a.cost)
            .then_with(|| b.requests.cmp(&a.requests))
            .then_with(|| a.key.cmp(&b.key))
    });
    rows
}

fn wallet_spend_breakdown_on(
    snap: SnapshotConn<'_>,
    since_unix_ms: i64,
) -> BistreResult<WalletSpendBreakdown> {
    #[cfg(test)]
    crate::query_util::record_sql_for_test(WALLET_SPEND_BREAKDOWN_SQL);
    let mut stmt = snap
        .prepare_cached(WALLET_SPEND_BREAKDOWN_SQL)
        .map_err(map_sqlite_err)?;
    let mut rows = stmt.query([since_unix_ms]).map_err(map_sqlite_err)?;
    let mut totals = SpendAccum::default();
    let mut by_model_map: HashMap<String, SpendAccum> = HashMap::new();
    let mut by_provider_map: HashMap<String, SpendAccum> = HashMap::new();
    let mut by_purpose_map: HashMap<SpendPurpose, SpendAccum> = HashMap::new();
    let mut by_day_map: HashMap<Option<i64>, SpendAccum> = HashMap::new();

    while let Some(r) = rows.next().map_err(map_sqlite_err)? {
        let model_id = r
            .get_ref(0)
            .and_then(|v| v.as_str().map_err(rusqlite::Error::from))
            .map_err(map_sqlite_err)?;
        let provider_id = r
            .get_ref(1)
            .and_then(|v| v.as_str().map_err(rusqlite::Error::from))
            .map_err(map_sqlite_err)?;
        let purpose_raw = r
            .get_ref(2)
            .and_then(|v| v.as_str().map_err(rusqlite::Error::from))
            .map_err(map_sqlite_err)?;
        let purpose = SpendPurpose::parse(purpose_raw)
            .ok_or_else(|| err_detail(DiagnosticKey::StorageMigrationFailed, "wallet_purpose"))?;
        let created_at_ms: i64 = r.get(3).map_err(map_sqlite_err)?;
        let in_tok = u64::try_from(r.get::<_, i64>(4).map_err(map_sqlite_err)?).unwrap_or(0);
        let out_tok = u64::try_from(r.get::<_, i64>(5).map_err(map_sqlite_err)?).unwrap_or(0);
        let cost_micros: i64 = r.get(6).map_err(map_sqlite_err)?;

        totals.add(in_tok, out_tok, cost_micros);
        accum_string_key(&mut by_model_map, model_id, in_tok, out_tok, cost_micros);
        accum_string_key(
            &mut by_provider_map,
            provider_id,
            in_tok,
            out_tok,
            cost_micros,
        );
        by_purpose_map
            .entry(purpose)
            .or_default()
            .add(in_tok, out_tok, cost_micros);
        by_day_map
            .entry(utc_day_bucket(created_at_ms))
            .or_default()
            .add(in_tok, out_tok, cost_micros);
    }

    let mut by_purpose: Vec<PurposeUsage> = by_purpose_map
        .into_iter()
        .map(|(purpose, acc)| PurposeUsage {
            purpose,
            requests: acc.requests,
            input_tokens: acc.input_tokens,
            output_tokens: acc.output_tokens,
            cost: MoneyMicros::from_micros(acc.cost_micros),
        })
        .collect();
    bistre_protocol::sort_by_thin(&mut by_purpose, &mut |a, b| {
        b.cost
            .cmp(&a.cost)
            .then_with(|| b.requests.cmp(&a.requests))
            .then_with(|| purpose_rank(a.purpose).cmp(&purpose_rank(b.purpose)))
    });

    let mut by_day: Vec<DailySpendRow> = by_day_map
        .into_iter()
        .map(|(day, acc)| DailySpendRow {
            day_utc: format_utc_day_bucket(day),
            requests: acc.requests,
            input_tokens: acc.input_tokens,
            output_tokens: acc.output_tokens,
            cost: MoneyMicros::from_micros(acc.cost_micros),
        })
        .collect();
    bistre_protocol::sort_by_thin(&mut by_day, &mut |a, b| a.day_utc.cmp(&b.day_utc));

    Ok(WalletSpendBreakdown {
        total_requests: totals.requests,
        total_input_tokens: totals.input_tokens,
        total_output_tokens: totals.output_tokens,
        total_cost: MoneyMicros::from_micros(totals.cost_micros),
        by_model: finalize_breakdown_rows(by_model_map),
        by_provider: finalize_breakdown_rows(by_provider_map),
        by_purpose,
        by_day,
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
