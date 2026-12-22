//! Role-aware SQLite connection setup, typed storage error classification,
//! forensic FTS5/WAL scrubbing, and portable metadata sanitization.

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, NodeRecord, ThreadSummary, restrict_file_permissions,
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

/// Typed storage failure classification so callers and tests distinguish disk-full, read-only,
/// corruption, and downgrade errors instead of collapsing them into generic migration/internal codes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum StorageErrorKind {
    StorageDowngradeUnsupported,
    StorageDiskFull,
    StorageReadOnly,
    StorageCorrupt,
    StorageSearchIndexCorrupt,
    StorageIoError,
    StorageBusy,
    StorageMigrationFailed,
    Other,
}

/// Canonical `detail_code` prefix emitted when `PRAGMA user_version > CURRENT_SCHEMA_VERSION`.
pub const STORAGE_DETAIL_DOWNGRADE_UNSUPPORTED: &str = "storage_downgrade_unsupported";
/// Canonical `detail_code` emitted on `SQLITE_READONLY`.
pub const STORAGE_DETAIL_READONLY: &str = "sqlite_readonly";
/// Canonical `detail_code` prefix emitted on `SQLITE_CORRUPT` / `SQLITE_NOTADB` / integrity failures.
pub const STORAGE_DETAIL_CORRUPT: &str = "sqlite_corrupt";

/// Threshold above which post-migration/bootstrap verification falls back from full
/// `PRAGMA integrity_check` to `PRAGMA quick_check` (`256 MiB`, `A-172`).
pub const FULL_INTEGRITY_CHECK_MAX_BYTES: u64 = 256 * 1024 * 1024;

/// Classifies a [`BistreError`] into its typed [`StorageErrorKind`].
#[must_use]
pub fn classify_storage_error(err: &BistreError) -> StorageErrorKind {
    let detail = err.detail_code.as_deref().unwrap_or("");
    if detail.starts_with(STORAGE_DETAIL_DOWNGRADE_UNSUPPORTED) {
        return StorageErrorKind::StorageDowngradeUnsupported;
    }
    if detail == STORAGE_DETAIL_READONLY {
        return StorageErrorKind::StorageReadOnly;
    }
    if detail.starts_with(STORAGE_DETAIL_CORRUPT) {
        return StorageErrorKind::StorageCorrupt;
    }
    match err.key {
        DiagnosticKey::StorageDiskFull => StorageErrorKind::StorageDiskFull,
        DiagnosticKey::StorageSearchIndexCorrupt => StorageErrorKind::StorageSearchIndexCorrupt,
        DiagnosticKey::StorageIoError => StorageErrorKind::StorageIoError,
        DiagnosticKey::StorageBusy => StorageErrorKind::StorageBusy,
        DiagnosticKey::StorageMigrationFailed => StorageErrorKind::StorageMigrationFailed,
        _ => StorageErrorKind::Other,
    }
}

/// Builds a fail-closed typed error when an on-disk database has a newer `user_version`.
#[must_use]
pub(crate) fn storage_downgrade_error(found: u32, supported: u32) -> BistreError {
    BistreError::with_detail(
        DiagnosticKey::StorageMigrationFailed,
        format!("{STORAGE_DETAIL_DOWNGRADE_UNSUPPORTED}:v{found}>v{supported}"),
    )
}

fn set_pragma<V: rusqlite::types::ToSql>(
    conn: &Connection,
    name: &str,
    value: V,
) -> BistreResult<()> {
    conn.pragma_update(None, name, value)
        .map_err(map_sqlite_err)
}

/// Applies role-aware SQLite PRAGMAs on every connection open (`D3-01..D3-05`, `D4-05`).
pub fn configure_sqlite_connection(conn: &Connection, role: ConnectionRole) -> BistreResult<()> {
    set_pragma(conn, "busy_timeout", 5000_i64)?;
    set_pragma(conn, "foreign_keys", "ON")?;
    set_pragma(conn, "temp_store", "MEMORY")?;
    match role {
        ConnectionRole::ReadWrite => {
            set_pragma(conn, "journal_mode", "WAL")?;
            // `FULL` guarantees WAL commit durability across SIGKILL and OS crash/power loss.
            set_pragma(conn, "synchronous", "FULL")?;
            set_pragma(conn, "journal_size_limit", 8_388_608_i64)?;
            set_pragma(conn, "wal_autocheckpoint", 1000_i64)?;
            set_pragma(conn, "secure_delete", "ON")?;
            set_pragma(conn, "recursive_triggers", "ON")?;
            set_pragma(conn, "cache_size", -8000_i64)?;
        }
        ConnectionRole::ReadOnly => {
            // Never invoke write-mode `PRAGMA journal_mode = WAL` on SQLITE_OPEN_READ_ONLY handles.
            set_pragma(conn, "query_only", "ON")?;
            set_pragma(conn, "cache_size", -2000_i64)?;
        }
    }
    Ok(())
}

/// Opens a writer connection without `SQLITE_OPEN_URI`, configures RW PRAGMAs, and sets statement cache.
pub(crate) fn open_configured_writer(
    db_path: &Path,
    create_if_missing: bool,
) -> BistreResult<Connection> {
    let conn = open_writer_connection(db_path, create_if_missing)?;
    configure_sqlite_connection(&conn, ConnectionRole::ReadWrite)?;
    conn.set_prepared_statement_cache_capacity(64);
    Ok(conn)
}

/// Opens a writer connection without `SQLITE_OPEN_URI` so raw paths containing `?`/`#` work (`A-173`).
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

/// Opens a read-only connection without `SQLITE_OPEN_URI` (`A-173`) and configures read-only PRAGMAs.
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
    let corrupt =
        || BistreError::with_detail(DiagnosticKey::StorageIoError, STORAGE_DETAIL_CORRUPT);
    match err {
        SqlErr::SqliteFailure(ffi_err, _) => match ffi_err.code {
            ErrorCode::DiskFull => {
                BistreError::with_detail(DiagnosticKey::StorageDiskFull, "sqlite_full")
            }
            ErrorCode::ReadOnly => {
                BistreError::with_detail(DiagnosticKey::StorageIoError, STORAGE_DETAIL_READONLY)
            }
            // SQLITE_CORRUPT_VTAB (267): FTS5 virtual table corruption, distinct from canonical DB.
            ErrorCode::DatabaseCorrupt if ffi_err.extended_code == 267 => {
                BistreError::new(DiagnosticKey::StorageSearchIndexCorrupt)
            }
            ErrorCode::DatabaseCorrupt | ErrorCode::NotADatabase => corrupt(),
            ErrorCode::SystemIoFailure => BistreError::with_detail(
                DiagnosticKey::StorageIoError,
                format!("sqlite_{}", ffi_err.extended_code),
            ),
            ErrorCode::DatabaseBusy | ErrorCode::DatabaseLocked => {
                BistreError::new(DiagnosticKey::StorageBusy)
            }
            _ => BistreError::with_detail(
                DiagnosticKey::InternalError,
                format!("sqlite_{}", ffi_err.extended_code),
            ),
        },
        SqlErr::FromSqlConversionFailure(..)
        | SqlErr::InvalidColumnType(..)
        | SqlErr::IntegralValueOutOfRange(..)
        | SqlErr::Utf8Error(..) => corrupt(),
        _ => BistreError::with_detail(DiagnosticKey::InternalError, "sqlite_error"),
    }
}

/// Appends an ASCII `suffix` directly to an arbitrary `OsStr` path without lossy UTF-8 (`A-171`).
#[must_use]
pub(crate) fn append_os_suffix(path: &Path, suffix: &str) -> PathBuf {
    let mut os = OsString::from(path.as_os_str());
    os.push(suffix);
    PathBuf::from(os)
}

/// Enforces `0o600` permissions on the SQLite DB file and its `-wal`/`-shm` sidecars (`A-049`).
pub(crate) fn harden_sqlite_sidecars(db_path: &Path) {
    let paths = [
        db_path.to_path_buf(),
        append_os_suffix(db_path, "-wal"),
        append_os_suffix(db_path, "-shm"),
    ];
    for path in paths {
        if let Err(err) = restrict_file_permissions(&path)
            && err.kind() != std::io::ErrorKind::NotFound
        {
            tracing::warn!(error = %err, "could not harden sqlite sidecar permissions");
        }
    }
}

/// Attempts to reopen the writer connection without `SQLITE_OPEN_CREATE` (`A-121`)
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

/// Completes a forensic deletion by verifying `wal_checkpoint(TRUNCATE)` (`busy == 0`)
/// and pruning retained `.pre-v*.bak` snapshots when `has_pre_migration_backups` indicates
/// any exist on disk so steady-state deletes skip `read_dir` walks (`EVO-01`, `D4-05`, `A-121`).
pub(crate) fn finalize_forensic_delete(
    conn: &Connection,
    db_path: &Path,
    read_pool: Option<&ReadPool>,
    has_pre_migration_backups: Option<&AtomicBool>,
) -> BistreResult<()> {
    checkpoint_truncate_checked_with_pool(conn, 8, read_pool)?;
    let should_prune = has_pre_migration_backups.is_none_or(|flag| flag.load(Ordering::Acquire));
    if should_prune {
        crate::backup::prune_pre_migration_backups(db_path, 0);
        if let Some(flag) = has_pre_migration_backups {
            flag.store(false, Ordering::Release);
        }
    }
    Ok(())
}

fn fts5_secure_delete_matches(conn: &Connection, config_table: &str, expected: i64) -> bool {
    let sql = format!("SELECT v FROM {config_table} WHERE k = 'secure-delete'");
    match conn.query_row(&sql, [], |r| r.get::<_, i64>(0)).optional() {
        Ok(v) => v == Some(expected),
        Err(err) => {
            tracing::debug!(table = config_table, error = %err, "could not read FTS5 secure-delete config");
            false
        }
    }
}

/// Per-table `secure-delete = 1` status tracked independently for word-indexed FTS5 tables.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct FtsSecureDeleteStatus {
    pub(crate) nodes_word: bool,
    pub(crate) memory_entries: bool,
}

impl FtsSecureDeleteStatus {
    pub(crate) const fn is_hardened(self, table: &str) -> bool {
        match table.as_bytes() {
            b"nodes_fts" => self.nodes_word,
            b"memory_entries_fts" => self.memory_entries,
            _ => false,
        }
    }

    pub(crate) const fn to_bits(self) -> u8 {
        (self.nodes_word as u8) + ((self.memory_entries as u8) << 1)
    }

    pub(crate) const fn from_bits(bits: u8) -> Self {
        Self {
            nodes_word: (bits & 1) != 0,
            memory_entries: (bits & 2) != 0,
        }
    }
}

/// Enables FTS5 `secure-delete = 1` on `nodes_fts` and `memory_entries_fts` so word postings
/// are overwritten directly on commit, and explicitly disables `secure-delete` on
/// `nodes_fts_tri` (`0`) so `nodes_tri_ad` appends tombstones on commit and defers expensive
/// trigram segment rewrites to the coalesced background scrub (`D4-05`).
pub(crate) fn enable_fts5_secure_delete(conn: &Connection) -> BistreResult<FtsSecureDeleteStatus> {
    let mut status = FtsSecureDeleteStatus {
        nodes_word: true,
        memory_entries: true,
    };
    for entry in &crate::maintenance::fts_repair::FTS5_MANIFEST {
        let table = entry.table;
        let expected = entry.expected_secure_delete;
        let config_table = format!("{table}_config");
        if fts_table_exists(conn, table)?
            && !fts5_secure_delete_matches(conn, &config_table, expected)
            && let Err(err) = conn.execute(
                &format!("INSERT INTO {table}({table}, rank) VALUES('secure-delete', {expected})"),
                [],
            )
        {
            if table == "nodes_fts" {
                status.nodes_word = false;
            } else if table == "memory_entries_fts" {
                status.memory_entries = false;
            }
            tracing::warn!(table, expected, error = %err, "FTS5 secure-delete pragma update failed");
        }
    }
    Ok(status)
}

pub(crate) fn fts_table_exists(conn: &Connection, table: &str) -> BistreResult<bool> {
    query_exists(
        conn,
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1)",
        table,
    )
}

/// Runs `PRAGMA wal_checkpoint(TRUNCATE)` and verifies `busy == 0`, retrying with bounded backoff
/// if a concurrent reader snapshot blocks truncation (`D4-05`).
pub(crate) fn checkpoint_truncate_checked(
    conn: &Connection,
    max_retries: u32,
) -> BistreResult<CheckpointStats> {
    checkpoint_truncate_checked_with_pool(conn, max_retries, None)
}

/// Runs `PRAGMA wal_checkpoint(TRUNCATE)` and verifies `busy == 0`. When `busy != 0` and a
/// [`ReadPool`] is provided, falls back to draining idle readers before retrying (`EVO-01`).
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

/// Verifies foreign-key integrity and database structural/index integrity (`D3-02`, `A-172`).
/// Runs full `PRAGMA integrity_check` for databases `<= 256 MiB`, falling back to
/// `PRAGMA quick_check` for multi-GB databases.
pub fn verify_db_integrity(conn: &Connection, db_path: &Path) -> BistreResult<()> {
    let fk_violations: i64 = conn
        .query_row("SELECT COUNT(*) FROM pragma_foreign_key_check", [], |r| {
            r.get(0)
        })
        .map_err(map_sqlite_err)?;
    if fk_violations != 0 {
        return Err(BistreError::with_detail(
            DiagnosticKey::StorageIoError,
            format!("{STORAGE_DETAIL_CORRUPT}_foreign_key"),
        ));
    }
    let main_bytes = std::fs::metadata(db_path).map_or(0, |m| m.len());
    let wal_bytes = std::fs::metadata(append_os_suffix(db_path, "-wal")).map_or(0, |m| m.len());
    let db_bytes = main_bytes.saturating_add(wal_bytes);
    let pragma = if db_bytes <= FULL_INTEGRITY_CHECK_MAX_BYTES {
        "integrity_check"
    } else {
        "quick_check"
    };
    let status: String = conn
        .pragma_query_value(None, pragma, |r| r.get(0))
        .map_err(map_sqlite_err)?;
    if !status.eq_ignore_ascii_case("ok") {
        return Err(BistreError::with_detail(
            DiagnosticKey::StorageIoError,
            format!("{STORAGE_DETAIL_CORRUPT}_{pragma}"),
        ));
    }
    Ok(())
}

/// Verifies FTS5 virtual table existence, all nine sync triggers, backing-table row-count parity,
/// and `VALUES('integrity-check')` across every entry in the declarative FTS5 manifest.
pub fn verify_fts5_integrity(conn: &Connection) -> BistreResult<()> {
    crate::maintenance::fts_repair::verify_fts5_manifest(conn)
}

/// Volatile/provider-opaque metadata keys stripped during portable export/import (`A-070`, `A-127`).
const VOLATILE_PORTABLE_META_KEYS: [&str; 10] = [
    "server_state",
    "reasoning_blocks",
    "reasoning_details",
    "signature",
    "encrypted_content",
    "thought_signature",
    "redacted_thinking",
    "response_id",
    "interaction_id",
    "provider_response_id",
];

fn scrub_volatile_meta_object(obj: &mut serde_json::Map<String, serde_json::Value>, depth: u8) {
    for volatile in VOLATILE_PORTABLE_META_KEYS {
        obj.remove(volatile);
    }
    if let Some(serde_json::Value::Array(calls)) = obj.get_mut("tool_calls") {
        for call in calls
            .iter_mut()
            .filter_map(serde_json::Value::as_object_mut)
        {
            call.remove("thought_signature");
            call.remove("signature");
            call.remove("encrypted_content");
        }
    }
    if depth < 4
        && let Some(serde_json::Value::Array(segments)) = obj.get_mut("continuation_segments")
    {
        segments.retain_mut(|seg| {
            let Some(seg_obj) = seg.as_object_mut() else {
                return false;
            };
            scrub_volatile_meta_object(seg_obj, depth.saturating_add(1));
            !seg_obj.is_empty()
        });
        if segments.is_empty() {
            obj.remove("continuation_segments");
        }
    }
}

/// Strips volatile/provider-opaque keys (signatures, server response IDs, encrypted blobs) from
/// `provider_meta_json` while preserving portable thinking text, attachments, usage, and safe
/// `continuation_segments` fields (`A-070`, `A-127`).
#[must_use]
pub fn sanitize_portable_meta(raw: Option<&str>) -> Option<String> {
    let text = raw?;
    let Ok(mut val) = serde_json::from_str::<serde_json::Value>(text) else {
        return None;
    };
    if let Some(obj) = val.as_object_mut() {
        scrub_volatile_meta_object(obj, 0);
        if obj.is_empty() {
            return None;
        }
    }
    match serde_json::to_string(&val) {
        Ok(s) => Some(s),
        Err(err) => {
            tracing::debug!(error = %err, "portable metadata serialization failed");
            None
        }
    }
}

/// Formats a single thread and its nodes as the unified v2 portable JSON chat archive (`A-127`)
/// so `export_thread(..., "json")` round-trips cleanly through `import_threads_json`.
pub(crate) fn format_exported_thread_json(
    thread: ThreadSummary,
    nodes: Vec<NodeRecord>,
    exported_at_ms: i64,
) -> BistreResult<String> {
    let exported_nodes: Vec<serde_json::Value> = nodes
        .into_iter()
        .map(|node| {
            let mut obj = serde_json::json!({ "id": node.id, "parent_id": node.parent_id, "role": node.role, "content": node.content });
            if let (Some(meta), Some(map)) = (
                sanitize_portable_meta(node.provider_meta_json.as_deref()),
                obj.as_object_mut(),
            ) {
                map.insert("provider_meta_json".into(), meta.into());
            }
            obj
        })
        .collect();
    let mut thread_obj = serde_json::json!({ "title": thread.title, "mode": thread.mode, "topic": thread.topic, "is_pinned": thread.is_pinned, "nodes": exported_nodes });
    if let (Some(head), Some(map)) = (thread.active_head_node_id, thread_obj.as_object_mut()) {
        map.insert("active_head_node_id".into(), head.into());
    }
    let payload = serde_json::json!({ "format_version": 2_u32, "exported_at_ms": exported_at_ms, "threads": [thread_obj] });
    serde_json::to_string_pretty(&payload)
        .map_err(|_| BistreError::new(DiagnosticKey::ExportFailed))
}
