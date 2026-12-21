//! Role-aware SQLite connection setup, typed storage error classification,
//! forensic FTS5/WAL scrubbing, and portable metadata sanitization.

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::time::Duration;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, NodeRecord, ThreadSummary, restrict_file_permissions,
};
use rusqlite::{Connection, ErrorCode, OpenFlags, OptionalExtension};

use crate::CheckpointStats;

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

/// Applies role-aware SQLite PRAGMAs on every connection open (`D3-01..D3-05`, `D4-05`).
pub fn configure_sqlite_connection(conn: &Connection, role: ConnectionRole) -> BistreResult<()> {
    conn.pragma_update(None, "busy_timeout", 5000_i64)
        .map_err(map_sqlite_err)?;
    conn.pragma_update(None, "foreign_keys", "ON")
        .map_err(map_sqlite_err)?;
    conn.pragma_update(None, "temp_store", "MEMORY")
        .map_err(map_sqlite_err)?;
    match role {
        ConnectionRole::ReadWrite => {
            conn.pragma_update(None, "journal_mode", "WAL")
                .map_err(map_sqlite_err)?;
            // `FULL` guarantees WAL commit durability across SIGKILL and OS crash/power loss.
            conn.pragma_update(None, "synchronous", "FULL")
                .map_err(map_sqlite_err)?;
            conn.pragma_update(None, "journal_size_limit", 8_388_608_i64)
                .map_err(map_sqlite_err)?;
            conn.pragma_update(None, "wal_autocheckpoint", 1000_i64)
                .map_err(map_sqlite_err)?;
            conn.pragma_update(None, "secure_delete", "ON")
                .map_err(map_sqlite_err)?;
            conn.pragma_update(None, "cache_size", -8000_i64)
                .map_err(map_sqlite_err)?;
        }
        ConnectionRole::ReadOnly => {
            // Never invoke write-mode `PRAGMA journal_mode = WAL` on SQLITE_OPEN_READ_ONLY handles.
            conn.pragma_update(None, "query_only", "ON")
                .map_err(map_sqlite_err)?;
            conn.pragma_update(None, "cache_size", -2000_i64)
                .map_err(map_sqlite_err)?;
        }
    }
    Ok(())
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
pub fn map_sqlite_err(err: rusqlite::Error) -> BistreError {
    if let rusqlite::Error::SqliteFailure(ffi_err, _) = &err {
        return match ffi_err.code {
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
            ErrorCode::DatabaseCorrupt | ErrorCode::NotADatabase => {
                BistreError::with_detail(DiagnosticKey::StorageIoError, STORAGE_DETAIL_CORRUPT)
            }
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
        };
    }
    BistreError::with_detail(DiagnosticKey::InternalError, "sqlite_error")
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
    match open_writer_connection(db_path, false) {
        Ok(fresh) => {
            if let Err(err) = configure_sqlite_connection(&fresh, ConnectionRole::ReadWrite) {
                tracing::warn!(error = %err, "failed to configure reopened sqlite writer");
                return;
            }
            *conn = fresh;
            tracing::warn!("reopened sqlite writer connection after io error");
        }
        Err(err) => {
            tracing::warn!(error = %err, "could not reopen sqlite writer connection");
        }
    }
}

/// Completes a forensic deletion by verifying `wal_checkpoint(TRUNCATE)` (`busy == 0`)
/// and pruning retained `.pre-v*.bak` snapshots so deleted plaintext cannot survive (`D4-05`, `A-121`).
pub(crate) fn finalize_forensic_delete(conn: &Connection, db_path: &Path) -> BistreResult<()> {
    checkpoint_truncate_checked(conn, 8)?;
    crate::backup::prune_pre_migration_backups(db_path, 0);
    Ok(())
}

/// Enables FTS5 `secure-delete` on `nodes_fts` and `nodes_fts_tri` so deleted plaintext is
/// overwritten directly inside FTS5 shadow B-tree segments (`D4-05`). Returns `true` only when
/// every existing FTS5 table accepted `secure-delete = 1`.
pub(crate) fn enable_fts5_secure_delete(conn: &Connection) -> BistreResult<bool> {
    let mut all_enabled = true;
    for table in ["nodes_fts", "nodes_fts_tri"] {
        if fts_table_exists(conn, table)? {
            let sql = format!("INSERT INTO {table}({table}, rank) VALUES('secure-delete', 1)");
            if let Err(err) = conn.execute(&sql, []) {
                all_enabled = false;
                tracing::warn!(table, error = %err, "FTS5 secure-delete pragma unavailable; will optimize/rebuild on delete");
            }
        }
    }
    Ok(all_enabled)
}

/// Scrubs FTS5 shadow tables after message/thread deletion when `secure-delete = 1` was not
/// enabled at open (`D4-05`). With `secure-delete = 1` active, SQLite removes deleted postings
/// directly in the `AFTER DELETE` trigger without rewriting the entire inverted index.
pub(crate) fn scrub_fts5_after_delete(
    conn: &Connection,
    fts_secure_delete_active: bool,
) -> BistreResult<()> {
    if fts_secure_delete_active {
        return Ok(());
    }
    let stale: Option<String> = conn
        .query_row(
            "SELECT value FROM kv_meta WHERE key = 'search.fts_stale'",
            [],
            |r| r.get(0),
        )
        .optional()
        .map_err(map_sqlite_err)?;
    if stale.as_deref() == Some("1") {
        return Ok(());
    }
    for table in ["nodes_fts", "nodes_fts_tri"] {
        if !fts_table_exists(conn, table)? {
            continue;
        }
        let opt_sql = format!("INSERT INTO {table}({table}) VALUES('optimize')");
        let reb_sql = format!("INSERT INTO {table}({table}) VALUES('rebuild')");
        if conn.execute(&opt_sql, []).is_err() {
            conn.execute(&reb_sql, []).map_err(map_sqlite_err)?;
        }
    }
    Ok(())
}

fn fts_table_exists(conn: &Connection, table: &str) -> BistreResult<bool> {
    let found: Option<String> = conn
        .query_row(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?1",
            [table],
            |r| r.get(0),
        )
        .optional()
        .map_err(map_sqlite_err)?;
    Ok(found.is_some())
}

/// Runs `PRAGMA wal_checkpoint(TRUNCATE)` and verifies `busy == 0`, retrying with bounded backoff
/// if a concurrent reader snapshot blocks truncation (`D4-05`).
pub(crate) fn checkpoint_truncate_checked(
    conn: &Connection,
    max_retries: u32,
) -> BistreResult<CheckpointStats> {
    let mut backoff = Duration::from_millis(5);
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
    let db_bytes = std::fs::metadata(db_path).map_or(0, |m| m.len());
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
        Ok(encoded) => Some(encoded),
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
            let mut obj = serde_json::json!({
                "id": node.id,
                "parent_id": node.parent_id,
                "role": node.role,
                "content": node.content,
            });
            if let Some(meta) = sanitize_portable_meta(node.provider_meta_json.as_deref())
                && let Some(map) = obj.as_object_mut()
            {
                map.insert(
                    "provider_meta_json".to_owned(),
                    serde_json::Value::String(meta),
                );
            }
            obj
        })
        .collect();
    let mut thread_obj = serde_json::json!({
        "title": thread.title,
        "mode": thread.mode,
        "topic": thread.topic,
        "is_pinned": thread.is_pinned,
        "nodes": exported_nodes,
    });
    if let Some(head) = thread.active_head_node_id
        && let Some(map) = thread_obj.as_object_mut()
    {
        map.insert(
            "active_head_node_id".to_owned(),
            serde_json::Value::String(head),
        );
    }
    let payload = serde_json::json!({
        "format_version": 2_u32,
        "exported_at_ms": exported_at_ms,
        "threads": [thread_obj],
    });
    serde_json::to_string_pretty(&payload)
        .map_err(|_| BistreError::new(DiagnosticKey::ExportFailed))
}
