//! Shared SQLite query wrappers, row mappers, settings clamping, and timestamp helpers.

use std::time::{SystemTime, UNIX_EPOCH};

use bistre_protocol::{
    AppSettings, BistreError, BistreResult, DiagnosticKey, MoneyMicros, ThreadMode, ThreadSummary,
};
use rusqlite::{Connection, OptionalExtension};

use crate::durability::{immediate_tx, map_sqlite_err};

pub(crate) type ErasedValue = Box<dyn std::any::Any + Send>;

#[cold]
#[inline(never)]
pub(crate) fn writer_downcast_error() -> BistreError {
    BistreError::with_detail(DiagnosticKey::StorageIoError, "storage_writer_downcast")
}

pub(crate) fn downcast_erased<T: Send + 'static>(raw: ErasedValue) -> BistreResult<T> {
    raw.downcast::<T>()
        .map(|boxed| *boxed)
        .map_err(|_| writer_downcast_error())
}

pub(crate) fn run_tx_mut_erased(
    conn: &mut Connection,
    op: &mut dyn FnMut(&rusqlite::Transaction<'_>) -> BistreResult<ErasedValue>,
) -> BistreResult<ErasedValue> {
    let tx = immediate_tx(conn)?;
    let out = op(&tx)?;
    tx.commit().map_err(map_sqlite_err)?;
    Ok(out)
}

pub(crate) fn run_tx<T>(
    conn: &mut Connection,
    op: impl FnOnce(&rusqlite::Transaction<'_>) -> BistreResult<T>,
) -> BistreResult<T> {
    let tx = immediate_tx(conn)?;
    let out = op(&tx)?;
    tx.commit().map_err(map_sqlite_err)?;
    Ok(out)
}

pub(crate) fn clamp_settings(settings: &mut AppSettings) {
    settings.font_size_px = settings.font_size_px.clamp(12, 28);
    settings.line_height_bps = settings.line_height_bps.clamp(13_000, 20_000);
    settings.reading_width_px = settings.reading_width_px.clamp(600, 1120);
    settings.wallet_daily_ceiling_micros = settings
        .wallet_daily_ceiling_micros
        .map(|ceiling| ceiling.max(MoneyMicros::ZERO));
}

pub(crate) fn clean_opt_string(opt: Option<String>) -> Option<String> {
    opt.map(|s| s.trim().to_owned()).filter(|s| !s.is_empty())
}

#[cfg(test)]
std::thread_local! {
    static CAPTURED_SQL: std::cell::RefCell<Option<Vec<String>>> = const { std::cell::RefCell::new(None) };
}

#[cfg(test)]
pub(crate) fn record_sql_for_test(sql: &str) {
    CAPTURED_SQL.with(|cell| {
        if let Some(log) = cell.borrow_mut().as_mut() {
            log.push(sql.to_owned());
        }
    });
}

#[cfg(test)]
pub(crate) fn capture_sql_queries<R>(f: impl FnOnce() -> R) -> (R, Vec<String>) {
    CAPTURED_SQL.with(|cell| *cell.borrow_mut() = Some(Vec::new()));
    let result = f();
    let captured = CAPTURED_SQL.with(|cell| cell.borrow_mut().take().unwrap_or_default());
    (result, captured)
}

pub(crate) fn query_all<T, P: rusqlite::Params>(
    conn: &Connection,
    sql: &str,
    p: P,
    f: impl FnMut(&rusqlite::Row<'_>) -> rusqlite::Result<T>,
) -> BistreResult<Vec<T>> {
    #[cfg(test)]
    record_sql_for_test(sql);
    conn.prepare_cached(sql)
        .map_err(map_sqlite_err)?
        .query_map(p, f)
        .map_err(map_sqlite_err)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(map_sqlite_err)
}

pub(crate) fn query_opt<
    T,
    P: rusqlite::Params,
    F: FnOnce(&rusqlite::Row<'_>) -> rusqlite::Result<T>,
>(
    conn: &Connection,
    sql: &str,
    p: P,
    f: F,
) -> BistreResult<Option<T>> {
    #[cfg(test)]
    record_sql_for_test(sql);
    conn.prepare_cached(sql)
        .map_err(map_sqlite_err)?
        .query_row(p, f)
        .optional()
        .map_err(map_sqlite_err)
}

pub(crate) fn query_one<
    T,
    P: rusqlite::Params,
    F: FnOnce(&rusqlite::Row<'_>) -> rusqlite::Result<T>,
>(
    conn: &Connection,
    sql: &str,
    p: P,
    f: F,
) -> BistreResult<T> {
    #[cfg(test)]
    record_sql_for_test(sql);
    conn.prepare_cached(sql)
        .map_err(map_sqlite_err)?
        .query_row(p, f)
        .map_err(map_sqlite_err)
}

pub(crate) fn opt_i64_to_u32(val: Option<i64>) -> Option<u32> {
    match u32::try_from(val?) {
        Ok(n) => Some(n),
        Err(_) => None,
    }
}

pub(crate) fn parse_sql_enum<T>(
    col: usize,
    raw: &str,
    parse: fn(&str) -> Option<T>,
    label: &'static str,
) -> rusqlite::Result<T> {
    parse(raw).ok_or_else(|| {
        rusqlite::Error::FromSqlConversionFailure(
            col,
            rusqlite::types::Type::Text,
            Box::new(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                format!("invalid {label}: {raw:?}"),
            )),
        )
    })
}

pub(crate) fn map_thread_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<ThreadSummary> {
    Ok(ThreadSummary {
        id: row.get(0)?,
        workspace_id: row.get(1)?,
        title: row.get(2)?,
        mode: parse_sql_enum(
            3,
            &row.get::<_, String>(3)?,
            ThreadMode::try_parse,
            "thread_mode",
        )?,
        topic: row.get(4)?,
        assistant_id: row.get(5)?,
        is_pinned: row.get::<_, i64>(6)? != 0,
        active_head_node_id: row.get(7)?,
        provider_id_override: row.get(8)?,
        model_id_override: row.get(9)?,
        system_prompt_override: row.get(10)?,
        temperature_milli: opt_i64_to_u32(row.get(11)?),
        max_output_tokens: opt_i64_to_u32(row.get(12)?),
        top_p_milli: opt_i64_to_u32(row.get(13)?),
        created_at_ms: row.get(14)?,
        updated_at_ms: row.get(15)?,
    })
}

pub(crate) fn now_unix_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
}
