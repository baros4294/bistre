//! Role-aware SQLite connection setup, typed storage error classification,
//! forensic FTS5/WAL scrubbing, and portable metadata sanitization.

use std::ffi::OsString;
use std::io::Read as _;
use std::path::{Path, PathBuf};
use std::time::Duration;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, atomic_write_bytes_private, ensure_private_dir,
    restrict_file_permissions,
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
        (ConnectionRole::ReadWrite, true) => -1024,
        (ConnectionRole::ReadOnly, true) => -256,
        (ConnectionRole::ReadWrite, false) => -8000,
        (ConnectionRole::ReadOnly, false) => -2000,
    }
}

/// Returns the optional SQLite `PRAGMA mmap_size` override for the target OS.
/// Android explicitly pins `mmap_size = 0` so DB pages stay out of resident mmap PSS.
#[must_use]
pub(crate) const fn sqlite_mmap_size(is_android: bool) -> Option<i64> {
    if is_android { Some(0) } else { None }
}

/// Prepared statement cache capacity per connection.
#[must_use]
pub(crate) const fn sqlite_stmt_cache_cap(is_android: bool) -> usize {
    if is_android { 16 } else { 64 }
}

/// Applies role-aware SQLite PRAGMAs on every connection open (`D3-01..D3-05`, `D4-05`).
pub fn configure_sqlite_connection(conn: &Connection, role: ConnectionRole) -> BistreResult<()> {
    configure_sqlite_connection_with_sync(conn, role, false)
}

fn configure_sqlite_connection_with_sync(
    conn: &Connection,
    role: ConnectionRole,
    fast_sync: bool,
) -> BistreResult<()> {
    // `synchronous = FULL` guarantees WAL commit durability across SIGKILL and OS crash/power loss.
    let cache = sqlite_cache_size(role, cfg!(target_os = "android"));
    let mmap_pragma = match sqlite_mmap_size(cfg!(target_os = "android")) {
        Some(bytes) => format!(" PRAGMA mmap_size = {bytes};"),
        None => String::new(),
    };
    let sql = match (role, fast_sync) {
        (ConnectionRole::ReadWrite, false) => format!(
            "PRAGMA busy_timeout = 5000; PRAGMA foreign_keys = ON; PRAGMA temp_store = MEMORY; PRAGMA journal_mode = WAL; PRAGMA synchronous = FULL; PRAGMA journal_size_limit = 8388608; PRAGMA wal_autocheckpoint = 1000; PRAGMA secure_delete = ON; PRAGMA recursive_triggers = ON; PRAGMA cache_size = {cache};{mmap_pragma}"
        ),
        (ConnectionRole::ReadWrite, true) => format!(
            "PRAGMA busy_timeout = 5000; PRAGMA foreign_keys = ON; PRAGMA temp_store = MEMORY; PRAGMA journal_mode = WAL; PRAGMA synchronous = OFF; PRAGMA journal_size_limit = 8388608; PRAGMA wal_autocheckpoint = 1000; PRAGMA secure_delete = ON; PRAGMA recursive_triggers = ON; PRAGMA cache_size = {cache};{mmap_pragma}"
        ),
        (ConnectionRole::ReadOnly, _) => format!(
            "PRAGMA busy_timeout = 5000; PRAGMA temp_store = MEMORY; PRAGMA query_only = ON; PRAGMA cache_size = {cache};{mmap_pragma}"
        ),
    };
    exec_batch(conn, &sql)
}

/// Applies the two `PragFlg_NeedSchema` writer PRAGMAs (`synchronous = FULL` and `cache_size`)
/// deferred from clean-boot open so `StorageHandle::open` avoids synchronous `sqlite_master`
/// parsing while still guaranteeing `synchronous = FULL` before the first write.
pub(crate) fn apply_deferred_writer_pragmas(conn: &Connection) -> BistreResult<()> {
    crate::fail_point_bail!("apply_deferred_writer_pragmas");
    #[cfg(feature = "failpoints")]
    if let Some(path) = conn.path() {
        crate::fail_point_bail!(&format!("apply_deferred_writer_pragmas:{path}"));
    }
    let cache = sqlite_cache_size(ConnectionRole::ReadWrite, cfg!(target_os = "android"));
    exec_batch(
        conn,
        &format!("PRAGMA synchronous = FULL; PRAGMA cache_size = {cache};"),
    )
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
    configure_sqlite_connection_with_sync(&conn, ConnectionRole::ReadWrite, fast_sync)?;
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
    exec_batch(
        &conn,
        &format!(
            "PRAGMA busy_timeout = 5000; PRAGMA temp_store = MEMORY; PRAGMA journal_mode = MEMORY; PRAGMA synchronous = OFF; PRAGMA cache_size = {cache};"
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
    const CLEAN_RW_FAST_DESKTOP: &str = "PRAGMA busy_timeout = 5000; PRAGMA foreign_keys = ON; PRAGMA temp_store = MEMORY; PRAGMA journal_size_limit = 8388608; PRAGMA wal_autocheckpoint = 1000; PRAGMA secure_delete = ON; PRAGMA recursive_triggers = ON;";
    const CLEAN_RW_FAST_ANDROID: &str = "PRAGMA busy_timeout = 5000; PRAGMA foreign_keys = ON; PRAGMA temp_store = MEMORY; PRAGMA journal_size_limit = 8388608; PRAGMA wal_autocheckpoint = 1000; PRAGMA secure_delete = ON; PRAGMA recursive_triggers = ON; PRAGMA mmap_size = 0;";
    let conn = open_writer_connection(db_path, false)?;
    let sql = if cfg!(target_os = "android") {
        CLEAN_RW_FAST_ANDROID
    } else {
        CLEAN_RW_FAST_DESKTOP
    };
    exec_batch(&conn, sql)?;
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

/// Suffix for the private clean-shutdown sidecar sentinel (`<db_path>.clean`).
pub const CLEAN_SHUTDOWN_SENTINEL_SUFFIX: &str = ".clean";
const CLEAN_SENTINEL_MAGIC: &[u8; 4] = b"BCN2";
const CLEAN_SENTINEL_LEN: usize = 37;
const SQLITE_HEADER_MAGIC: &[u8; 16] = b"SQLite format 3\0";

/// Returns the path to the private clean-shutdown sidecar sentinel (`<db_path>.clean`).
#[must_use]
pub fn clean_shutdown_sentinel_path(db_path: &Path) -> PathBuf {
    append_os_suffix(db_path, CLEAN_SHUTDOWN_SENTINEL_SUFFIX)
}

/// Verified metadata extracted from `<db_path>.clean` and the 64-byte SQLite file header.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct CleanBootSentinel {
    pub(crate) latest_cursor: u64,
    pub(crate) fts_stale: bool,
    pub(crate) wal_mode: bool,
    pub(crate) user_version: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct DbHeaderStamp {
    change_counter: [u8; 4],
    file_len: u64,
    mtime_secs: u64,
    mtime_nanos: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct CleanSentinelRecord {
    stamp: DbHeaderStamp,
    latest_cursor: u64,
    fts_stale: bool,
}

impl CleanSentinelRecord {
    fn encode(self) -> [u8; CLEAN_SENTINEL_LEN] {
        let mut out = [0_u8; CLEAN_SENTINEL_LEN];
        out[0..4].copy_from_slice(CLEAN_SENTINEL_MAGIC);
        out[4..8].copy_from_slice(&self.stamp.change_counter);
        out[8..16].copy_from_slice(&self.stamp.file_len.to_be_bytes());
        out[16..24].copy_from_slice(&self.stamp.mtime_secs.to_be_bytes());
        out[24..28].copy_from_slice(&self.stamp.mtime_nanos.to_be_bytes());
        out[28..36].copy_from_slice(&self.latest_cursor.to_be_bytes());
        out[36] = u8::from(self.fts_stale);
        out
    }

    fn decode(bytes: &[u8]) -> Option<Self> {
        let arr: &[u8; CLEAN_SENTINEL_LEN] = match bytes.try_into() {
            Ok(a) => a,
            Err(_) => return None,
        };
        if &arr[0..4] != CLEAN_SENTINEL_MAGIC || arr[36] > 1 {
            return None;
        }
        Some(Self {
            stamp: DbHeaderStamp {
                change_counter: [arr[4], arr[5], arr[6], arr[7]],
                file_len: u64::from_be_bytes([
                    arr[8], arr[9], arr[10], arr[11], arr[12], arr[13], arr[14], arr[15],
                ]),
                mtime_secs: u64::from_be_bytes([
                    arr[16], arr[17], arr[18], arr[19], arr[20], arr[21], arr[22], arr[23],
                ]),
                mtime_nanos: u32::from_be_bytes([arr[24], arr[25], arr[26], arr[27]]),
            },
            latest_cursor: u64::from_be_bytes([
                arr[28], arr[29], arr[30], arr[31], arr[32], arr[33], arr[34], arr[35],
            ]),
            fts_stale: arr[36] == 1,
        })
    }
}

fn read_db_header_info(db_path: &Path) -> std::io::Result<Option<(DbHeaderStamp, bool, u32)>> {
    let mut file = std::fs::File::open(db_path)?;
    let meta = file.metadata()?;
    let mut hdr = [0_u8; 64];
    if let Err(err) = file.read_exact(&mut hdr) {
        if err.kind() == std::io::ErrorKind::UnexpectedEof {
            return Ok(None);
        }
        return Err(err);
    }
    if &hdr[..16] != SQLITE_HEADER_MAGIC {
        return Ok(None);
    }
    let mtime = match meta.modified()?.duration_since(std::time::UNIX_EPOCH) {
        Ok(d) => d,
        Err(_) => Duration::ZERO,
    };
    let stamp = DbHeaderStamp {
        change_counter: [hdr[24], hdr[25], hdr[26], hdr[27]],
        file_len: meta.len(),
        mtime_secs: mtime.as_secs(),
        mtime_nanos: mtime.subsec_nanos(),
    };
    let wal_mode = hdr[18] == 2 && hdr[19] == 2;
    let user_version = u32::from_be_bytes([hdr[60], hdr[61], hdr[62], hdr[63]]);
    Ok(Some((stamp, wal_mode, user_version)))
}

/// Reads the 4-byte SQLite file change counter (bytes 24..28) from `db_path`, verifying the
/// 16-byte SQLite header magic.
#[cfg(test)]
pub(crate) fn read_sqlite_change_counter(db_path: &Path) -> std::io::Result<Option<[u8; 4]>> {
    Ok(read_db_header_info(db_path)?.map(|(stamp, _, _)| stamp.change_counter))
}

pub(crate) fn wal_is_absent_or_empty(db_path: &Path) -> bool {
    let wal_path = append_os_suffix(db_path, "-wal");
    match std::fs::metadata(&wal_path) {
        Ok(meta) => meta.is_file() && meta.len() == 0,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => true,
        Err(err) => {
            tracing::debug!(error = %err, "wal stat failed during clean sentinel check");
            false
        }
    }
}

/// Writes a private `0o600` `<db_path>.clean` sentinel recording the current 4-byte SQLite
/// file change counter (bytes 24..28), file metadata stamp, event cursor, and FTS stale flag.
pub(crate) fn write_clean_shutdown_sentinel(
    db_path: &Path,
    latest_cursor: u64,
    fts_stale: bool,
) -> BistreResult<()> {
    let (stamp, _, _) = read_db_header_info(db_path)
        .map_err(|_| err_detail(DiagnosticKey::StorageIoError, "clean_sentinel_read_header"))?
        .ok_or_else(|| err_detail(DiagnosticKey::StorageIoError, STORAGE_DETAIL_CORRUPT))?;
    let payload = CleanSentinelRecord {
        stamp,
        latest_cursor,
        fts_stale,
    }
    .encode();
    let sentinel = clean_shutdown_sentinel_path(db_path);
    atomic_write_bytes_private(&sentinel, &payload)
        .map_err(|_| err_detail(DiagnosticKey::StorageIoError, "clean_sentinel_write"))
}

/// Removes `<db_path>.clean` if present.
pub(crate) fn remove_clean_shutdown_sentinel(db_path: &Path) {
    let sentinel = clean_shutdown_sentinel_path(db_path);
    if let Err(err) = std::fs::remove_file(&sentinel)
        && err.kind() != std::io::ErrorKind::NotFound
    {
        tracing::debug!(error = %err, "clean sentinel removal skipped");
    }
}

/// Reads and unlinks `<db_path>.clean` before returning, returning `Some` only when the sentinel
/// is a valid regular file, unlinking succeeds, no non-empty `-wal` file exists, and the recorded
/// SQLite header change counter and file stamp match `db_path`. Fails closed on any error.
pub(crate) fn consume_clean_shutdown_sentinel(db_path: &Path) -> Option<CleanBootSentinel> {
    let sentinel = clean_shutdown_sentinel_path(db_path);
    let meta = match std::fs::symlink_metadata(&sentinel) {
        Ok(m) => m,
        Err(err) => {
            if err.kind() != std::io::ErrorKind::NotFound {
                tracing::debug!(error = %err, "clean sentinel stat failed; failing closed");
            }
            return None;
        }
    };
    let expected_len = u64::try_from(CLEAN_SENTINEL_LEN).unwrap_or(0);
    let raw = if !meta.file_type().is_symlink() && meta.is_file() && meta.len() == expected_len {
        let mut buf = [0_u8; CLEAN_SENTINEL_LEN];
        match std::fs::File::open(&sentinel).and_then(|mut f| f.read_exact(&mut buf)) {
            Ok(()) => Some(buf),
            Err(err) => {
                tracing::debug!(error = %err, "clean sentinel read failed; failing closed");
                None
            }
        }
    } else {
        None
    };
    if let Err(err) = std::fs::remove_file(&sentinel) {
        tracing::debug!(error = %err, "clean sentinel unlink failed; failing closed");
        return None;
    }
    let expected = raw.as_ref().and_then(|b| CleanSentinelRecord::decode(b))?;
    if !wal_is_absent_or_empty(db_path) {
        return None;
    }
    match read_db_header_info(db_path) {
        Ok(Some((actual, wal_mode, user_version))) if actual == expected.stamp => {
            Some(CleanBootSentinel {
                latest_cursor: expected.latest_cursor,
                fts_stale: expected.fts_stale,
                wal_mode,
                user_version,
            })
        }
        Ok(_) => None,
        Err(err) => {
            tracing::debug!(error = %err, "sqlite header change counter read failed");
            None
        }
    }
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

/// Configures FTS5 `pgsz = 4096` (non-secure-delete) on `nodes_fts` and `nodes_fts_cjk`, and
/// `secure-delete = 1` on `memory_entries_fts`.
pub(crate) fn enable_fts5_secure_delete(conn: &Connection) -> BistreResult<FtsSecureDeleteStatus> {
    const SPECS: [(&str, &str, i64, &str, u8); 3] = [
        (
            "nodes_fts",
            "SELECT v FROM nodes_fts_config WHERE k = 'pgsz'",
            4096,
            "INSERT INTO nodes_fts(nodes_fts, rank) VALUES('pgsz', 4096)",
            1,
        ),
        (
            "nodes_fts_cjk",
            "SELECT v FROM nodes_fts_cjk_config WHERE k = 'pgsz'",
            4096,
            "INSERT INTO nodes_fts_cjk(nodes_fts_cjk, rank) VALUES('pgsz', 4096)",
            4,
        ),
        (
            "memory_entries_fts",
            "SELECT v FROM memory_entries_fts_config WHERE k = 'secure-delete'",
            1,
            "INSERT INTO memory_entries_fts(memory_entries_fts, rank) VALUES('secure-delete', 1)",
            2,
        ),
    ];
    let mut bits = 7_u8;
    for (table, select_sql, expected, insert_sql, mask) in SPECS {
        if fts5_secure_delete_matches(conn, select_sql, expected) {
            continue;
        }
        if fts_table_exists(conn, table)?
            && let Err(err) = conn.execute(insert_sql, [])
        {
            bits &= !mask;
            tracing::warn!(table, error = %err, "FTS5 config pragma update failed");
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
/// latent on-disk corruption while keeping any existing `.clean` sentinel synchronized.
#[cfg(any(test, feature = "test-support"))]
pub fn inject_orphan_node_for_test(db_path: &Path) -> BistreResult<()> {
    let had_sentinel = match std::fs::symlink_metadata(clean_shutdown_sentinel_path(db_path)) {
        Ok(meta) => !meta.file_type().is_symlink() && meta.is_file(),
        Err(_) => false,
    };
    {
        let conn = open_writer_connection(db_path, false)?;
        conn.pragma_update(None, "foreign_keys", "OFF")
            .map_err(map_sqlite_err)?;
        conn.execute(
            "INSERT INTO nodes (id, thread_id, parent_id, role, content, payload_json, created_at_ms)
             VALUES ('orphan-bg', 'missing-thread', NULL, 'user', 'latent', '{\"kind\":\"message\",\"role\":\"user\",\"content\":\"latent\"}', 1)",
            [],
        )
        .map_err(map_sqlite_err)?;
        let _stats = checkpoint_truncate_checked_with_pool(&conn, 4, None)?;
    }
    if had_sentinel {
        write_clean_shutdown_sentinel(db_path, 0, false)?;
    }
    Ok(())
}
