//! Role-aware SQLite connection setup, typed storage error classification,
//! forensic FTS5/WAL scrubbing, and portable metadata sanitization.

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::time::Duration;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, ensure_private_dir, restrict_file_permissions,
};
pub use bistre_protocol::{
    STORAGE_DETAIL_CORRUPT, STORAGE_DETAIL_DOWNGRADE_UNSUPPORTED, STORAGE_DETAIL_READONLY,
    StorageErrorKind, classify_storage_error, format_exported_thread_json, sanitize_portable_meta,
};
use rusqlite::{Connection, Error as SqlErr, ErrorCode, OpenFlags, OptionalExtension};

use crate::CheckpointStats;
use crate::read_pool::ReadPool;

/// Connection access mode governing which PRAGMAs may run on open (ready for pooled readers).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ConnectionRole {
    /// Single-writer connection: enables WAL, `synchronous = FULL`, `secure_delete = ON`.
    ReadWrite,
    /// Reader connection: sets `query_only = ON` and never invokes write-mode WAL pragmas.
    ReadOnly,
}

/// Threshold above which post-migration/bootstrap verification falls back from full
/// `PRAGMA integrity_check` to `PRAGMA quick_check` (`256 MiB`).
pub const FULL_INTEGRITY_CHECK_MAX_BYTES: u64 = 256 * 1024 * 1024;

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
        (ConnectionRole::ReadWrite, true) | (ConnectionRole::ReadOnly, false) => -2000,
        (ConnectionRole::ReadWrite, false) => -8000,
        (ConnectionRole::ReadOnly, true) => -512,
    }
}

/// Applies role-aware SQLite PRAGMAs on every connection open (`D3-01..D3-05`, `D4-05`).
pub fn configure_sqlite_connection(conn: &Connection, role: ConnectionRole) -> BistreResult<()> {
    // `synchronous = FULL` guarantees WAL commit durability across SIGKILL and OS crash/power loss.
    const COMMON: &str =
        "PRAGMA busy_timeout = 5000; PRAGMA foreign_keys = ON; PRAGMA temp_store = MEMORY;";
    const RW: &str = "PRAGMA journal_mode = WAL; PRAGMA synchronous = FULL; PRAGMA journal_size_limit = 8388608; PRAGMA wal_autocheckpoint = 1000; PRAGMA secure_delete = ON; PRAGMA recursive_triggers = ON;";
    let mode = match role {
        ConnectionRole::ReadWrite => RW,
        ConnectionRole::ReadOnly => "PRAGMA query_only = ON;",
    };
    let cache = sqlite_cache_size(role, cfg!(target_os = "android"));
    exec_batch(
        conn,
        &format!("{COMMON} {mode} PRAGMA cache_size = {cache};"),
    )
}

/// Opens a writer connection without `SQLITE_OPEN_URI`, configures RW PRAGMAs, and sets statement cache.
pub(crate) fn open_configured_writer(
    db_path: &Path,
    create_if_missing: bool,
) -> BistreResult<Connection> {
    if create_if_missing
        && let Some(parent) = db_path.parent().filter(|p| !p.as_os_str().is_empty())
    {
        ensure_private_dir(parent)
            .map_err(|_| err_detail(DiagnosticKey::InternalError, "create_storage_dir"))?;
    }
    let conn = open_writer_connection(db_path, create_if_missing)?;
    configure_sqlite_connection(&conn, ConnectionRole::ReadWrite)?;
    conn.set_prepared_statement_cache_capacity(if cfg!(target_os = "android") { 32 } else { 64 });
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
    Connection::open_with_flags(db_path, flags).map_err(map_sqlite_err)
}

/// Opens a read-only connection without `SQLITE_OPEN_URI` and configures read-only PRAGMAs.
pub(crate) fn open_readonly_connection(db_path: &Path) -> BistreResult<Connection> {
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let conn = Connection::open_with_flags(db_path, flags).map_err(map_sqlite_err)?;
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
    let mut os = OsString::from(path.as_os_str());
    os.push(suffix);
    PathBuf::from(os)
}

/// Enforces `0o600` permissions on the SQLite DB file and its `-wal`/`-shm` sidecars.
pub(crate) fn harden_sqlite_sidecars(db_path: &Path) {
    for suffix in ["", "-wal", "-shm"] {
        if let Err(err) = restrict_file_permissions(&append_os_suffix(db_path, suffix))
            && err.kind() != std::io::ErrorKind::NotFound
        {
            tracing::warn!(error = %err, "could not harden sqlite sidecar permissions");
        }
    }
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

fn fts5_secure_delete_matches(conn: &Connection, select_sql: &str, expected: i64) -> bool {
    conn.prepare_cached(select_sql)
        .and_then(|mut stmt| stmt.query_row([], |r| r.get::<_, i64>(0)).optional())
        .map_or_else(
            |err| {
                tracing::debug!(sql = select_sql, error = %err, "FTS5 secure-delete read failed");
                false
            },
            |v| v == Some(expected),
        )
}

/// Per-table `secure-delete = 1` status tracked independently for word/CJK-indexed FTS5 tables.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct FtsSecureDeleteStatus {
    pub(crate) nodes_word: bool,
    pub(crate) nodes_cjk: bool,
    pub(crate) memory_entries: bool,
}

impl FtsSecureDeleteStatus {
    pub(crate) const fn from_bits(bits: u8) -> Self {
        Self {
            nodes_word: bits & 1 != 0,
            memory_entries: bits & 2 != 0,
            nodes_cjk: bits & 4 != 0,
        }
    }
}

/// Enables FTS5 `secure-delete = 1` on `nodes_fts`, `nodes_fts_cjk`, and `memory_entries_fts` so
/// word/CJK postings are overwritten directly on commit.
pub(crate) fn enable_fts5_secure_delete(conn: &Connection) -> BistreResult<FtsSecureDeleteStatus> {
    const SPECS: [(&str, &str, &str, u8); 3] = [
        (
            "nodes_fts",
            "SELECT v FROM nodes_fts_config WHERE k = 'secure-delete'",
            "INSERT INTO nodes_fts(nodes_fts, rank) VALUES('secure-delete', 1)",
            1,
        ),
        (
            "nodes_fts_cjk",
            "SELECT v FROM nodes_fts_cjk_config WHERE k = 'secure-delete'",
            "INSERT INTO nodes_fts_cjk(nodes_fts_cjk, rank) VALUES('secure-delete', 1)",
            4,
        ),
        (
            "memory_entries_fts",
            "SELECT v FROM memory_entries_fts_config WHERE k = 'secure-delete'",
            "INSERT INTO memory_entries_fts(memory_entries_fts, rank) VALUES('secure-delete', 1)",
            2,
        ),
    ];
    let mut bits = 7_u8;
    for (table, select_sql, insert_sql, mask) in SPECS {
        if fts5_secure_delete_matches(conn, select_sql, 1) {
            continue;
        }
        if fts_table_exists(conn, table)?
            && let Err(err) = conn.execute(insert_sql, [])
        {
            bits &= !mask;
            tracing::warn!(table, error = %err, "FTS5 secure-delete pragma update failed");
        }
    }
    Ok(FtsSecureDeleteStatus::from_bits(bits))
}

pub(crate) fn fts_table_exists(conn: &Connection, table: &str) -> BistreResult<bool> {
    const SQL: &str =
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1)";
    query_exists(conn, SQL, table)
}

/// Runs `PRAGMA wal_checkpoint(TRUNCATE)` and verifies `busy == 0`. When `busy != 0` and a
/// [`ReadPool`] is provided, falls back to draining idle readers before retrying.
pub(crate) fn checkpoint_truncate_checked_with_pool(
    conn: &Connection,
    max_retries: u32,
    read_pool: Option<&ReadPool>,
) -> BistreResult<CheckpointStats> {
    let mut backoff = Duration::from_millis(5);
    let mut pending_pool = read_pool;
    for attempt in 0..=max_retries {
        let stats = conn
            .query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |row| {
                Ok(CheckpointStats {
                    busy: row.get(0)?,
                    log_frames: row.get(1)?,
                    checkpointed_frames: row.get(2)?,
                })
            })
            .map_err(map_sqlite_err)?;
        if stats.busy == 0 {
            return Ok(stats);
        }
        if let Some(pool) = pending_pool.take() {
            pool.drain_idle();
            continue;
        }
        if attempt < max_retries {
            std::thread::park_timeout(backoff);
            backoff = (backoff * 2).min(Duration::from_millis(100));
        }
    }
    Err(BistreError::with_detail(
        DiagnosticKey::StorageBusy,
        "wal_checkpoint_busy",
    ))
}

/// Outcome of a cancellable background integrity verification pass.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BackgroundIntegrityOutcome {
    /// Foreign-key and structural integrity checks completed with zero errors.
    Verified,
    /// Verification yielded early because `ReadPool::quiesce` or shutdown interrupted it.
    Cancelled,
}

fn is_sql_interrupted(err: &SqlErr) -> bool {
    matches!(err, SqlErr::SqliteFailure(e, _) if e.code == ErrorCode::OperationInterrupted)
}

/// Verifies foreign-key integrity and database structural/index integrity (`D3-02`).
/// Runs full `PRAGMA integrity_check` for databases `<= 256 MiB`, falling back to
/// `PRAGMA quick_check` for multi-GB databases.
pub fn verify_db_integrity(conn: &Connection, db_path: &Path) -> BistreResult<()> {
    let _outcome = verify_db_integrity_mode(conn, db_path, false)?;
    Ok(())
}

/// Interruptible variant of [`verify_db_integrity`] for post-boot background verification on a
/// pooled read-only connection. Treats `SQLITE_INTERRUPT` as [`BackgroundIntegrityOutcome::Cancelled`].
pub(crate) fn verify_db_integrity_interruptible(
    conn: &Connection,
    db_path: &Path,
) -> BistreResult<BackgroundIntegrityOutcome> {
    verify_db_integrity_mode(conn, db_path, true)
}

fn verify_db_integrity_mode(
    conn: &Connection,
    db_path: &Path,
    allow_interrupt: bool,
) -> BistreResult<BackgroundIntegrityOutcome> {
    let corrupt = |tag| {
        let detail = format!("{STORAGE_DETAIL_CORRUPT}_{tag}");
        BistreError::with_detail(DiagnosticKey::StorageIoError, detail)
    };
    let fk_res = conn
        .prepare_cached("SELECT COUNT(*) FROM pragma_foreign_key_check")
        .and_then(|mut stmt| stmt.query_row([], |r| r.get::<_, i64>(0)));
    let fk_count = match fk_res {
        Ok(n) => n,
        Err(err) if allow_interrupt && is_sql_interrupted(&err) => {
            return Ok(BackgroundIntegrityOutcome::Cancelled);
        }
        Err(err) => return Err(map_sqlite_err(err)),
    };
    if fk_count != 0 {
        return Err(corrupt("foreign_key"));
    }
    let db_bytes = ["", "-wal"].into_iter().fold(0_u64, |acc, s| {
        acc.saturating_add(std::fs::metadata(append_os_suffix(db_path, s)).map_or(0, |m| m.len()))
    });
    let pragma = if db_bytes <= FULL_INTEGRITY_CHECK_MAX_BYTES {
        "integrity_check"
    } else {
        "quick_check"
    };
    let status = match conn.pragma_query_value(None, pragma, |r| r.get::<_, String>(0)) {
        Ok(s) => s,
        Err(err) if allow_interrupt && is_sql_interrupted(&err) => {
            return Ok(BackgroundIntegrityOutcome::Cancelled);
        }
        Err(err) => return Err(map_sqlite_err(err)),
    };
    if !status.eq_ignore_ascii_case("ok") {
        return Err(corrupt(pragma));
    }
    Ok(BackgroundIntegrityOutcome::Verified)
}

/// Test-only helper injecting a dangling `nodes` row with `foreign_keys = OFF` to simulate
/// latent on-disk corruption without modifying `storage.clean_shutdown`.
#[cfg(any(test, feature = "test-support"))]
pub fn inject_orphan_node_for_test(db_path: &Path) -> BistreResult<()> {
    let conn = open_writer_connection(db_path, false)?;
    conn.pragma_update(None, "foreign_keys", "OFF")
        .map_err(map_sqlite_err)?;
    conn.execute(
        "INSERT INTO nodes (id, thread_id, parent_id, role, content, created_at_ms)
         VALUES ('orphan-bg', 'missing-thread', NULL, 'user', 'latent', 1)",
        [],
    )
    .map_err(map_sqlite_err)?;
    Ok(())
}
