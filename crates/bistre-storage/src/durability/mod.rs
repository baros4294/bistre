//! Role-aware SQLite connection setup, typed storage error classification,
//! forensic FTS5/WAL scrubbing, and portable metadata sanitization.

mod integrity;
mod sentinel;

use std::ffi::OsString;
use std::path::{Path, PathBuf};

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, ensure_private_dir};
pub use bistre_protocol::{
    STORAGE_DETAIL_CORRUPT, STORAGE_DETAIL_DOWNGRADE_UNSUPPORTED, STORAGE_DETAIL_READONLY,
    StorageErrorKind, classify_storage_error, format_exported_thread_json, sanitize_portable_meta,
};
use rusqlite::config::DbConfig;
use rusqlite::{Connection, Error as SqlErr, ErrorCode, OpenFlags};

pub use integrity::{
    BackgroundIntegrityOutcome, FULL_INTEGRITY_CHECK_MAX_BYTES, verify_db_integrity,
};
pub(crate) use integrity::{
    checkpoint_truncate_checked_pool, enable_fts5_secure_delete, fts_table_exists,
    verify_db_intg_interruptible,
};
#[cfg(any(test, feature = "test-support"))]
pub use sentinel::inject_orphan_node_for_test;
#[cfg(test)]
pub(crate) use sentinel::read_sqlite_change_counter;
pub use sentinel::{CLEAN_SHUTDOWN_SENTINEL_SUFFIX, clean_shutdown_sentinel_path};
pub(crate) use sentinel::{
    consume_clean_shutdown_sentinel, harden_sqlite_sidecars, remove_clean_shutdown_sentinel,
    wal_is_absent_or_empty, write_clean_shutdown_sentinel,
};

/// Connection access mode governing which PRAGMAs may run on open (ready for pooled readers).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ConnectionRole {
    /// Single-writer connection: enables WAL, `synchronous = FULL`, `secure_delete = ON`.
    ReadWrite,
    /// Reader connection: sets `query_only = ON` and never invokes write-mode WAL pragmas.
    ReadOnly,
}

/// Builds a fail-closed typed error when an on-disk database has a newer `user_version`.
#[must_use]
pub(crate) fn storage_downgrade_error(found: u32, supported: u32) -> BistreError {
    let detail = format!("{STORAGE_DETAIL_DOWNGRADE_UNSUPPORTED}:v{found}>v{supported}");
    BistreError::with_detail(DiagnosticKey::StorageMigrationFailed, detail)
}

/// Returns the SQLite `PRAGMA cache_size` value (negative KiB) for `role` and target OS.
#[must_use]
pub(crate) const fn sqlite_cache_size(role: ConnectionRole, is_android: bool) -> i32 {
    match (role, is_android) {
        (ConnectionRole::ReadWrite, true) => -1024,
        (ConnectionRole::ReadOnly, true) => -256,
        (ConnectionRole::ReadWrite, false) => -2000,
        (ConnectionRole::ReadOnly, false) => -512,
    }
}

/// Returns the SQLite `PRAGMA mmap_size` value (bytes) for the target OS.
/// Both Android and desktop pin `mmap_size = 0` so DB pages stay out of resident mmap RSS/PSS.
#[must_use]
pub(crate) const fn sqlite_mmap_size(_is_android: bool) -> i64 {
    0
}

/// Prepared statement cache capacity per connection.
#[must_use]
pub(crate) const fn sqlite_stmt_cache_cap(is_android: bool) -> usize {
    if is_android { 16 } else { 32 }
}

/// Returns `(slot_size, slot_count)` for `SQLITE_DBCONFIG_LOOKASIDE` by role and target OS.
///
/// Read-only pooled readers disable lookaside (0 bytes) on both Android and desktop so idle
/// readers hold zero private lookaside memory. The single writer uses a compact 8 KiB budget
/// instead of SQLite's untuned ~120 KiB default.
#[must_use]
pub(crate) const fn sqlite_lookaside_config(role: ConnectionRole, _is_android: bool) -> (i32, i32) {
    match role {
        ConnectionRole::ReadOnly => (0, 0),
        ConnectionRole::ReadWrite => (128, 64),
    }
}

#[expect(
    unsafe_code,
    reason = "SQLITE_DBCONFIG_LOOKASIDE has no safe rusqlite wrapper; NULL buffer lets SQLite manage lifetime."
)]
fn configure_sqlite_lookaside(conn: &Connection, role: ConnectionRole) -> BistreResult<()> {
    let (slot_size, slot_count) = sqlite_lookaside_config(role, cfg!(target_os = "android"));
    // SAFETY: `conn.handle()` returns a valid `sqlite3*` owned by `conn` for the duration of
    // this call. Passing a null buffer pointer tells SQLite to allocate and free the lookaside
    // buffer internally, and `(c_int, c_int)` matches `SQLITE_DBCONFIG_LOOKASIDE`.
    let rc = unsafe {
        rusqlite::ffi::sqlite3_db_config(
            conn.handle(),
            rusqlite::ffi::SQLITE_DBCONFIG_LOOKASIDE,
            std::ptr::null_mut::<std::ffi::c_void>(),
            slot_size,
            slot_count,
        )
    };
    if rc != rusqlite::ffi::SQLITE_OK {
        return Err(map_sqlite_err(SqlErr::SqliteFailure(
            rusqlite::ffi::Error::new(rc),
            None,
        )));
    }
    Ok(())
}

/// Asks SQLite to free all non-essential cached pages across the process.
#[expect(
    unsafe_code,
    reason = "sqlite3_release_memory(i32::MAX) is a thread-safe SQLite C API with no safe rusqlite wrapper."
)]
pub(crate) fn release_sqlite_memory() {
    // SAFETY: `sqlite3_release_memory` accepts any signed byte count and is safe from any thread.
    unsafe {
        let _released = rusqlite::ffi::sqlite3_release_memory(core::ffi::c_int::MAX);
    }
}

/// Enables SQLite defensive mode and disables `trusted_schema` on `conn` via safe `DbConfig` calls.
pub(crate) fn harden_sqlite_connection(conn: &Connection) -> BistreResult<()> {
    conn.set_db_config(DbConfig::SQLITE_DBCONFIG_DEFENSIVE, true)
        .map_err(map_sqlite_err)?;
    conn.set_db_config(DbConfig::SQLITE_DBCONFIG_TRUSTED_SCHEMA, false)
        .map_err(map_sqlite_err)?;
    Ok(())
}

/// Applies role-aware SQLite PRAGMAs on every connection open (`D3-01..D3-05`, `D4-05`).
pub fn configure_sqlite_connection(conn: &Connection, role: ConnectionRole) -> BistreResult<()> {
    configure_sqlite_connection_sync(conn, role, false)
}

fn configure_sqlite_connection_sync(
    conn: &Connection,
    role: ConnectionRole,
    fast_sync: bool,
) -> BistreResult<()> {
    harden_sqlite_connection(conn)?;
    // `synchronous = FULL` guarantees WAL commit durability across SIGKILL and OS crash/power loss.
    let cache = sqlite_cache_size(role, cfg!(target_os = "android"));
    let mmap = sqlite_mmap_size(cfg!(target_os = "android"));
    let sql = match (role, fast_sync) {
        (ConnectionRole::ReadWrite, false) => format!(
            "PRAGMA trusted_schema = OFF; PRAGMA busy_timeout = 5000; PRAGMA foreign_keys = ON; PRAGMA temp_store = MEMORY; PRAGMA journal_mode = WAL; PRAGMA synchronous = FULL; PRAGMA journal_size_limit = 8388608; PRAGMA wal_autocheckpoint = 1000; PRAGMA secure_delete = ON; PRAGMA recursive_triggers = ON; PRAGMA cache_size = {cache}; PRAGMA mmap_size = {mmap};"
        ),
        (ConnectionRole::ReadWrite, true) => format!(
            "PRAGMA trusted_schema = OFF; PRAGMA busy_timeout = 5000; PRAGMA foreign_keys = ON; PRAGMA temp_store = MEMORY; PRAGMA journal_mode = WAL; PRAGMA synchronous = OFF; PRAGMA journal_size_limit = 8388608; PRAGMA wal_autocheckpoint = 1000; PRAGMA secure_delete = ON; PRAGMA recursive_triggers = ON; PRAGMA cache_size = {cache}; PRAGMA mmap_size = {mmap};"
        ),
        (ConnectionRole::ReadOnly, _) => format!(
            "PRAGMA query_only = ON; PRAGMA trusted_schema = OFF; PRAGMA busy_timeout = 5000; PRAGMA temp_store = MEMORY; PRAGMA cache_size = {cache}; PRAGMA mmap_size = {mmap};"
        ),
    };
    exec_batch(conn, &sql)
}

/// Runs SQLite's bounded connection-open optimizer (`PRAGMA optimize(0x10002)` = `65538`,
/// written in decimal because bundled SQLite compiles with `-DSQLITE_OMIT_HEX_INTEGER`) outside
/// any transaction so missing `sqlite_stat1` entries populate within SQLite's `analysis_limit`.
pub(crate) fn run_writer_open_optimize(conn: &Connection) {
    if let Err(err) = conn.execute_batch("PRAGMA optimize(65538);") {
        tracing::warn!(error = %err, "writer open PRAGMA optimize(65538) skipped");
    }
}

/// Applies the two `PragFlg_NeedSchema` writer PRAGMAs (`synchronous = FULL` and `cache_size`)
/// deferred from clean-boot open so `StorageHandle::open` avoids synchronous `sqlite_master`
/// parsing while still guaranteeing `synchronous = FULL` before the first write.
pub(crate) fn apply_deferred_writer_pragmas(conn: &Connection) -> BistreResult<()> {
    crate::fail_point_bail!("apply_deferred_writer_pragmas");
    #[cfg(any(test, feature = "failpoints"))]
    if let Some(path) = conn.path() {
        crate::fail_point_bail!(&format!("apply_deferred_writer_pragmas:{path}"));
    }
    let cache = sqlite_cache_size(ConnectionRole::ReadWrite, cfg!(target_os = "android"));
    exec_batch(
        conn,
        &format!("PRAGMA synchronous = FULL; PRAGMA cache_size = {cache};"),
    )?;
    run_writer_open_optimize(conn);
    Ok(())
}

/// Opens a writer connection without `SQLITE_OPEN_URI`, configures RW PRAGMAs, and sets statement cache.
pub(crate) fn open_configured_writer(
    db_path: &Path,
    create_if_missing: bool,
) -> BistreResult<Connection> {
    open_configured_writer_with_sync(db_path, create_if_missing, false)
}

/// Opens a writer connection with optional ephemeral `synchronous = OFF` in a single PRAGMA batch.
pub(crate) fn open_configured_writer_with_sync(
    db_path: &Path,
    create_if_missing: bool,
    fast_sync: bool,
) -> BistreResult<Connection> {
    if create_if_missing
        && let Some(parent) = db_path.parent().filter(|p| !p.as_os_str().is_empty())
    {
        ensure_private_dir(parent)
            .map_err(|_| err_detail(DiagnosticKey::InternalError, "create_storage_dir"))?;
    }
    let conn = open_writer_connection(db_path, create_if_missing)?;
    configure_sqlite_connection_sync(&conn, ConnectionRole::ReadWrite, fast_sync)?;
    conn.set_prepared_statement_cache_capacity(sqlite_stmt_cache_cap(cfg!(target_os = "android")));
    Ok(conn)
}

/// Opens a brand-new writer connection in `journal_mode = MEMORY` + `synchronous = OFF` so
/// empty-database Schema v1 creation avoids WAL frame hashing and sync overhead before
/// [`finalize_fresh_writer_wal`] enables WAL and canonical durability pragmas.
pub(crate) fn open_fresh_writer_pre_wal(db_path: &Path) -> BistreResult<Connection> {
    if let Some(parent) = db_path.parent().filter(|p| !p.as_os_str().is_empty()) {
        ensure_private_dir(parent)
            .map_err(|_| err_detail(DiagnosticKey::InternalError, "create_storage_dir"))?;
    }
    let conn = open_writer_connection(db_path, true)?;
    let cache = sqlite_cache_size(ConnectionRole::ReadWrite, cfg!(target_os = "android"));
    let mmap = sqlite_mmap_size(cfg!(target_os = "android"));
    exec_batch(
        &conn,
        &format!(
            "PRAGMA auto_vacuum = INCREMENTAL; PRAGMA trusted_schema = OFF; PRAGMA busy_timeout = 5000; PRAGMA temp_store = MEMORY; PRAGMA journal_mode = MEMORY; PRAGMA synchronous = OFF; PRAGMA cache_size = {cache}; PRAGMA mmap_size = {mmap};"
        ),
    )?;
    conn.set_prepared_statement_cache_capacity(sqlite_stmt_cache_cap(cfg!(target_os = "android")));
    Ok(conn)
}

/// Switches a freshly initialized database to canonical WAL + durability pragmas before returning.
pub(crate) fn finalize_fresh_writer_wal(conn: &Connection, fast_sync: bool) -> BistreResult<()> {
    let sync = if fast_sync { "OFF" } else { "FULL" };
    exec_batch(
        conn,
        &format!(
            "PRAGMA foreign_keys = ON; PRAGMA journal_mode = WAL; PRAGMA synchronous = {sync}; PRAGMA journal_size_limit = 8388608; PRAGMA wal_autocheckpoint = 1000; PRAGMA secure_delete = ON; PRAGMA recursive_triggers = ON;"
        ),
    )
}

/// Opens an existing WAL-mode writer connection on the clean-shutdown fast path, applying only
/// zero-schema-load PRAGMAs now in a single `execute_batch` and deferring `synchronous`/`cache_size`
/// until the first write.
pub(crate) fn open_configured_writer_clean(db_path: &Path) -> BistreResult<Connection> {
    const CLEAN_RW_FAST: &str = "PRAGMA trusted_schema = OFF; PRAGMA busy_timeout = 5000; PRAGMA foreign_keys = ON; PRAGMA temp_store = MEMORY; PRAGMA journal_size_limit = 8388608; PRAGMA wal_autocheckpoint = 1000; PRAGMA secure_delete = ON; PRAGMA recursive_triggers = ON; PRAGMA mmap_size = 0;";
    let conn = open_writer_connection(db_path, false)?;
    exec_batch(&conn, CLEAN_RW_FAST)?;
    conn.set_prepared_statement_cache_capacity(sqlite_stmt_cache_cap(cfg!(target_os = "android")));
    Ok(conn)
}

/// Opens a writer connection without `SQLITE_OPEN_URI` so raw paths containing `?`/`#` work.
pub(crate) fn open_writer_connection(
    db_path: &Path,
    create_if_missing: bool,
) -> BistreResult<Connection> {
    let mut flags = OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    if create_if_missing {
        flags |= OpenFlags::SQLITE_OPEN_CREATE;
    }
    let conn = Connection::open_with_flags(db_path, flags).map_err(map_sqlite_err)?;
    harden_sqlite_connection(&conn)?;
    configure_sqlite_lookaside(&conn, ConnectionRole::ReadWrite)?;
    Ok(conn)
}

/// Opens a read-only connection without `SQLITE_OPEN_URI` and configures read-only PRAGMAs.
pub(crate) fn open_readonly_connection(db_path: &Path) -> BistreResult<Connection> {
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let conn = Connection::open_with_flags(db_path, flags).map_err(map_sqlite_err)?;
    harden_sqlite_connection(&conn)?;
    configure_sqlite_lookaside(&conn, ConnectionRole::ReadOnly)?;
    configure_sqlite_connection(&conn, ConnectionRole::ReadOnly)?;
    Ok(conn)
}

/// Opens a quarantined read-only connection for auditing untrusted SQLite files with defensive
/// mode enabled and `trusted_schema`, triggers, and views disabled before any query runs.
pub(crate) fn open_isolated_readonly_conn(db_path: &Path) -> BistreResult<Connection> {
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let conn = Connection::open_with_flags(db_path, flags).map_err(map_sqlite_err)?;
    harden_sqlite_connection(&conn)?;
    conn.set_db_config(DbConfig::SQLITE_DBCONFIG_ENABLE_TRIGGER, false)
        .map_err(map_sqlite_err)?;
    conn.set_db_config(DbConfig::SQLITE_DBCONFIG_ENABLE_VIEW, false)
        .map_err(map_sqlite_err)?;
    configure_sqlite_lookaside(&conn, ConnectionRole::ReadOnly)?;
    configure_sqlite_connection(&conn, ConnectionRole::ReadOnly)?;
    Ok(conn)
}

/// Opens an `IMMEDIATE` SQLite transaction, mapping SQLite errors to `BistreError`.
pub(crate) fn immediate_tx(conn: &mut Connection) -> BistreResult<rusqlite::Transaction<'_>> {
    conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
        .map_err(map_sqlite_err)
}

/// Runs a multi-statement SQL batch, mapping SQLite errors to `BistreError`.
pub(crate) fn exec_batch(conn: &Connection, sql: &str) -> BistreResult<()> {
    conn.execute_batch(sql).map_err(map_sqlite_err)
}

/// Builds a typed `BistreError` with a detail code.
pub(crate) fn err_detail(key: DiagnosticKey, detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(key, detail)
}

/// Builds a canonical `DiagnosticKey::StorageNotFound` error.
pub(crate) fn not_found() -> BistreError {
    BistreError::new(DiagnosticKey::StorageNotFound)
}

/// Runs a cached single-parameter `SELECT EXISTS(...)` query.
pub(crate) fn query_exists(conn: &Connection, sql: &str, arg: &str) -> BistreResult<bool> {
    conn.prepare_cached(sql)
        .map_err(map_sqlite_err)?
        .query_row([arg], |r| r.get(0))
        .map_err(map_sqlite_err)
}

/// Maps `rusqlite::Error` to distinct typed storage errors without swallowing `SQLITE_FULL`,
/// `SQLITE_READONLY`, or `SQLITE_CORRUPT` (`D3-04`).
#[expect(
    clippy::needless_pass_by_value,
    reason = "Passed directly as Result::map_err callback."
)]
pub fn map_sqlite_err(err: SqlErr) -> BistreError {
    let corrupt = || err_detail(DiagnosticKey::StorageIoError, STORAGE_DETAIL_CORRUPT);
    match err {
        SqlErr::SqliteFailure(e, _) => {
            let code = || format!("sqlite_{}", e.extended_code);
            match e.code {
                ErrorCode::DiskFull => err_detail(DiagnosticKey::StorageDiskFull, "sqlite_full"),
                ErrorCode::ReadOnly => {
                    err_detail(DiagnosticKey::StorageIoError, STORAGE_DETAIL_READONLY)
                }
                // SQLITE_CORRUPT_VTAB (267): FTS5 virtual table corruption, distinct from canonical DB.
                ErrorCode::DatabaseCorrupt if e.extended_code == 267 => {
                    BistreError::new(DiagnosticKey::StorageSearchIndexCorrupt)
                }
                ErrorCode::DatabaseCorrupt | ErrorCode::NotADatabase => corrupt(),
                ErrorCode::SystemIoFailure => err_detail(DiagnosticKey::StorageIoError, code()),
                ErrorCode::DatabaseBusy | ErrorCode::DatabaseLocked => {
                    BistreError::new(DiagnosticKey::StorageBusy)
                }
                _ => err_detail(DiagnosticKey::InternalError, code()),
            }
        }
        SqlErr::FromSqlConversionFailure(..)
        | SqlErr::InvalidColumnType(..)
        | SqlErr::IntegralValueOutOfRange(..)
        | SqlErr::Utf8Error(..) => corrupt(),
        _ => err_detail(DiagnosticKey::InternalError, "sqlite_error"),
    }
}

/// Appends an ASCII `suffix` directly to an arbitrary `OsStr` path without lossy UTF-8.
#[must_use]
pub(crate) fn append_os_suffix(path: &Path, suffix: &str) -> PathBuf {
    let base = path.as_os_str();
    let mut os = OsString::with_capacity(base.len() + suffix.len());
    os.push(base);
    os.push(suffix);
    PathBuf::from(os)
}

/// Attempts to reopen the writer connection without `SQLITE_OPEN_CREATE`
/// after a transient `SQLITE_IOERR`, preventing silent creation of an unmigrated DB.
pub(crate) fn reopen_writer(conn: &mut Connection, db_path: &Path) {
    match open_configured_writer(db_path, false) {
        Ok(fresh) => {
            *conn = fresh;
            tracing::warn!("reopened sqlite writer connection after io error");
        }
        Err(err) => tracing::warn!(error = %err, "could not reopen sqlite writer connection"),
    }
}
