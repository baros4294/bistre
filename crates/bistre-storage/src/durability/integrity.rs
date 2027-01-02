//! FTS5 secure-delete / page-size configuration, WAL checkpoint truncation,
//! and synchronous / background SQLite integrity verification.

use std::path::Path;
use std::time::Duration;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, STORAGE_DETAIL_CORRUPT};
use rusqlite::{Connection, Error as SqlErr, ErrorCode, OptionalExtension};

use crate::CheckpointStats;
use crate::read_pool::ReadPool;

use super::{append_os_suffix, map_sqlite_err, query_exists};

/// Threshold above which post-migration/bootstrap verification falls back from full
/// `PRAGMA integrity_check` to `PRAGMA quick_check` (`256 MiB`).
pub const FULL_INTEGRITY_CHECK_MAX_BYTES: u64 = 256 * 1024 * 1024;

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

/// Per-table FTS5 config status tracked independently for word/CJK-indexed FTS5 tables.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct FtsSecureDeleteStatus {
    pub(crate) nodes_word: bool,
    pub(crate) memory_entries: bool,
    cjk_bits: u8,
}

impl FtsSecureDeleteStatus {
    pub(crate) const fn from_bits(bits: u8) -> Self {
        Self {
            nodes_word: bits & 1 != 0,
            memory_entries: bits & 2 != 0,
            cjk_bits: bits >> 2,
        }
    }
}

/// Configures FTS5 `pgsz = 4096` and `secure-delete = 1` on `nodes_fts` and `nodes_fts_cjk`, and
/// `secure-delete = 1` on `memory_entries_fts` and `memory_entries_fts_cjk`.
pub(crate) fn enable_fts5_secure_delete(conn: &Connection) -> BistreResult<FtsSecureDeleteStatus> {
    const SPECS: [(&str, &str, i64, &str, u8); 6] = [
        (
            "nodes_fts",
            "SELECT v FROM nodes_fts_config WHERE k = 'pgsz'",
            4096,
            "INSERT INTO nodes_fts(nodes_fts, rank) VALUES('pgsz', 4096)",
            1,
        ),
        (
            "nodes_fts",
            "SELECT v FROM nodes_fts_config WHERE k = 'secure-delete'",
            1,
            "INSERT INTO nodes_fts(nodes_fts, rank) VALUES('secure-delete', 1)",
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
            "nodes_fts_cjk",
            "SELECT v FROM nodes_fts_cjk_config WHERE k = 'secure-delete'",
            1,
            "INSERT INTO nodes_fts_cjk(nodes_fts_cjk, rank) VALUES('secure-delete', 1)",
            4,
        ),
        (
            "memory_entries_fts",
            "SELECT v FROM memory_entries_fts_config WHERE k = 'secure-delete'",
            1,
            "INSERT INTO memory_entries_fts(memory_entries_fts, rank) VALUES('secure-delete', 1)",
            2,
        ),
        (
            "memory_entries_fts_cjk",
            "SELECT v FROM memory_entries_fts_cjk_config WHERE k = 'secure-delete'",
            1,
            "INSERT INTO memory_entries_fts_cjk(memory_entries_fts_cjk, rank) VALUES('secure-delete', 1)",
            8,
        ),
    ];
    let mut bits = 15_u8;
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
pub(crate) fn checkpoint_truncate_checked_pool(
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
pub(crate) fn verify_db_intg_interruptible(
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
