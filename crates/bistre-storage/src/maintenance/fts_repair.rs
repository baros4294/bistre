//! Declarative FTS5 manifest, post-boot logical verification, `DROP`+`CREATE` rebuild fallback,
//! and bounded exponential backoff for coalesced online background repair.

use std::sync::atomic::{AtomicBool, AtomicU8, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, lock_or_recover};
use rusqlite::{Connection, Error as SqlErr, ErrorCode, Transaction};

use crate::durability::{FtsSecureDeleteStatus, fts_table_exists, map_sqlite_err, query_exists};

/// Idle coalescing window before the single-writer actor runs online FTS5 repair.
pub(crate) const FTS_REPAIR_COALESCE_DELAY: Duration = Duration::from_millis(150);
/// Initial exponential backoff delay after a failed online FTS5 repair attempt.
pub(crate) const FTS_REPAIR_INITIAL_BACKOFF: Duration = Duration::from_millis(200);
/// Maximum backoff delay between online FTS5 repair retries.
pub(crate) const FTS_REPAIR_MAX_BACKOFF: Duration = Duration::from_secs(30);
/// Maximum automatic background repair retries per session before stopping.
pub(crate) const MAX_FTS_REPAIR_RETRIES: u32 = 5;

/// Declarative specification for a canonical FTS5 virtual table.
pub(crate) struct Fts5TableSpec {
    pub(crate) table: &'static str,
    pub(crate) backing_table: &'static str,
    pub(crate) create_vtab_sql: &'static str,
    pub(crate) trigger_names: &'static [&'static str],
    pub(crate) create_triggers_sql: &'static str,
    pub(crate) expected_secure_delete: i64,
    pub(crate) external_content: bool,
}

/// Single source of truth for all FTS5 virtual tables, sync triggers, and `secure-delete` settings.
pub(crate) const FTS5_MANIFEST: [Fts5TableSpec; 4] = [
    Fts5TableSpec {
        table: "nodes_fts",
        backing_table: "nodes",
        create_vtab_sql: "CREATE VIRTUAL TABLE IF NOT EXISTS nodes_fts USING fts5(content, content='nodes', content_rowid='rowid', tokenize='unicode61');",
        trigger_names: &["nodes_ai", "nodes_ad", "nodes_au"],
        create_triggers_sql: "CREATE TRIGGER IF NOT EXISTS nodes_ai AFTER INSERT ON nodes BEGIN INSERT INTO nodes_fts(rowid, content) VALUES (new.rowid, new.content); END; CREATE TRIGGER IF NOT EXISTS nodes_ad AFTER DELETE ON nodes BEGIN INSERT INTO nodes_fts(nodes_fts, rowid, content) VALUES('delete', old.rowid, old.content); END; CREATE TRIGGER IF NOT EXISTS nodes_au AFTER UPDATE OF content ON nodes WHEN OLD.content IS NOT NEW.content BEGIN INSERT INTO nodes_fts(nodes_fts, rowid, content) VALUES('delete', old.rowid, old.content); INSERT INTO nodes_fts(rowid, content) VALUES (new.rowid, new.content); END;",
        expected_secure_delete: 1,
        external_content: true,
    },
    Fts5TableSpec {
        table: "nodes_fts_tri",
        backing_table: "nodes",
        create_vtab_sql: "CREATE VIRTUAL TABLE IF NOT EXISTS nodes_fts_tri USING fts5(content, content='nodes', content_rowid='rowid', tokenize='trigram');",
        trigger_names: &["nodes_tri_ai", "nodes_tri_ad", "nodes_tri_au"],
        create_triggers_sql: "CREATE TRIGGER IF NOT EXISTS nodes_tri_ai AFTER INSERT ON nodes BEGIN INSERT INTO nodes_fts_tri(rowid, content) VALUES (new.rowid, new.content); END; CREATE TRIGGER IF NOT EXISTS nodes_tri_ad AFTER DELETE ON nodes BEGIN INSERT INTO nodes_fts_tri(nodes_fts_tri, rowid, content) VALUES('delete', old.rowid, old.content); END; CREATE TRIGGER IF NOT EXISTS nodes_tri_au AFTER UPDATE OF content ON nodes WHEN OLD.content IS NOT NEW.content BEGIN INSERT INTO nodes_fts_tri(nodes_fts_tri, rowid, content) VALUES('delete', old.rowid, old.content); INSERT INTO nodes_fts_tri(rowid, content) VALUES (new.rowid, new.content); END;",
        expected_secure_delete: 0,
        external_content: true,
    },
    Fts5TableSpec {
        table: "nodes_fts_cjk",
        backing_table: "nodes",
        create_vtab_sql: "CREATE VIRTUAL TABLE IF NOT EXISTS nodes_fts_cjk USING fts5(content, tokenize='unicode61');",
        trigger_names: &["nodes_cjk_ad"],
        create_triggers_sql: "CREATE TRIGGER IF NOT EXISTS nodes_cjk_ad AFTER DELETE ON nodes BEGIN DELETE FROM nodes_fts_cjk WHERE rowid = old.rowid; END;",
        expected_secure_delete: 1,
        external_content: false,
    },
    Fts5TableSpec {
        table: "memory_entries_fts",
        backing_table: "memory_entries",
        create_vtab_sql: "CREATE VIRTUAL TABLE IF NOT EXISTS memory_entries_fts USING fts5(key, content, content='memory_entries', content_rowid='rowid', tokenize='unicode61');",
        trigger_names: &[
            "memory_entries_ai",
            "memory_entries_ad",
            "memory_entries_au",
        ],
        create_triggers_sql: "CREATE TRIGGER IF NOT EXISTS memory_entries_ai AFTER INSERT ON memory_entries BEGIN INSERT INTO memory_entries_fts(rowid, key, content) VALUES (new.rowid, new.key, new.content); END; CREATE TRIGGER IF NOT EXISTS memory_entries_ad AFTER DELETE ON memory_entries BEGIN INSERT INTO memory_entries_fts(memory_entries_fts, rowid, key, content) VALUES('delete', old.rowid, old.key, old.content); END; CREATE TRIGGER IF NOT EXISTS memory_entries_au AFTER UPDATE OF key, content ON memory_entries WHEN OLD.key IS NOT NEW.key OR OLD.content IS NOT NEW.content BEGIN INSERT INTO memory_entries_fts(memory_entries_fts, rowid, key, content) VALUES('delete', old.rowid, old.key, old.content); INSERT INTO memory_entries_fts(rowid, key, content) VALUES (new.rowid, new.key, new.content); END;",
        expected_secure_delete: 1,
        external_content: true,
    },
];

/// Shared FTS5 health and background-repair coordination state between [`crate::StorageHandle`],
/// the post-boot maintenance thread, and the single-writer actor loop.
#[derive(Debug, Clone)]
pub(crate) struct FtsRepairContext {
    pub(crate) fts_stale: Arc<AtomicBool>,
    pub(crate) fts_secure_delete: Arc<AtomicU8>,
    pub(crate) repair_deadline: Arc<Mutex<Option<Instant>>>,
}

impl FtsRepairContext {
    pub(crate) fn new(fts_stale: bool, status: FtsSecureDeleteStatus) -> Self {
        let initial = fts_stale.then(|| Instant::now() + FTS_REPAIR_COALESCE_DELAY);
        Self {
            fts_stale: Arc::new(AtomicBool::new(fts_stale)),
            fts_secure_delete: Arc::new(AtomicU8::new(status.to_bits())),
            repair_deadline: Arc::new(Mutex::new(initial)),
        }
    }

    pub(crate) fn secure_delete_status(&self) -> FtsSecureDeleteStatus {
        FtsSecureDeleteStatus::from_bits(self.fts_secure_delete.load(Ordering::Acquire))
    }

    pub(crate) fn set_secure_delete_status(&self, status: FtsSecureDeleteStatus) {
        self.fts_secure_delete
            .store(status.to_bits(), Ordering::Release);
    }

    /// Arms the coalesced background repair deadline if not already armed.
    /// Returns `true` if a new deadline was armed (caller should wake the writer thread).
    pub(crate) fn arm_repair(&self, delay: Duration) -> bool {
        let mut guard = lock_or_recover(&self.repair_deadline, "fts_repair_deadline");
        if guard.is_some() {
            return false;
        }
        *guard = Some(Instant::now() + delay);
        true
    }

    /// Marks `fts_stale = true` in memory and arms the coalesced repair deadline.
    pub(crate) fn mark_stale_and_arm(&self) -> bool {
        self.fts_stale.store(true, Ordering::Release);
        self.arm_repair(FTS_REPAIR_COALESCE_DELAY)
    }

    pub(crate) fn schedule_retry(&self, delay: Duration) {
        *lock_or_recover(&self.repair_deadline, "fts_repair_deadline") =
            Some(Instant::now() + delay);
    }

    pub(crate) fn clear_deadline(&self) {
        *lock_or_recover(&self.repair_deadline, "fts_repair_deadline") = None;
    }
}

/// Computes bounded exponential backoff for a failed repair `attempt` (`1`-indexed).
/// Returns `None` once [`MAX_FTS_REPAIR_RETRIES`] is reached.
#[must_use]
pub(crate) fn compute_repair_backoff(attempt: u32) -> Option<Duration> {
    (1..=MAX_FTS_REPAIR_RETRIES).contains(&attempt).then(|| {
        let factor = 1_u32.checked_shl((attempt - 1).min(16)).unwrap_or(u32::MAX);
        FTS_REPAIR_INITIAL_BACKOFF
            .saturating_mul(factor)
            .min(FTS_REPAIR_MAX_BACKOFF)
    })
}

fn fts_corrupt(detail: String) -> BistreError {
    BistreError::with_detail(DiagnosticKey::StorageSearchIndexCorrupt, detail)
}

/// Read-only FTS5 manifest check: verifies virtual table existence, all sync triggers in
/// `sqlite_master`, and row-count parity against each backing table via `{table}_docsize`
/// inside a single deferred read transaction snapshot.
pub(crate) fn verify_fts5_read_only(conn: &Connection) -> BistreResult<()> {
    const TRIGGER_SQL: &str =
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'trigger' AND name = ?1)";
    let tx = conn
        .is_autocommit()
        .then(|| conn.unchecked_transaction().map_err(map_sqlite_err))
        .transpose()?;
    let read_conn: &Connection = tx.as_deref().unwrap_or(conn);
    let count_rows = |table: &str| -> BistreResult<i64> {
        crate::query_one(
            read_conn,
            &format!("SELECT COUNT(*) FROM {table}"),
            [],
            |r| r.get(0),
        )
    };
    for entry in &FTS5_MANIFEST {
        if !fts_table_exists(read_conn, entry.backing_table)? {
            continue;
        }
        if !fts_table_exists(read_conn, entry.table)? {
            return Err(fts_corrupt(format!("fts5_missing_table:{}", entry.table)));
        }
        for trigger in entry.trigger_names {
            if !query_exists(read_conn, TRIGGER_SQL, trigger)? {
                return Err(fts_corrupt(format!("fts5_missing_trigger:{trigger}")));
            }
        }
        let backing_count = count_rows(entry.backing_table)?;
        let fts_count = count_rows(&format!("{}_docsize", entry.table))
            .map_err(|_| fts_corrupt(format!("fts5_docsize_unreadable:{}", entry.table)))?;
        let drifted = (entry.external_content && backing_count != fts_count)
            || (!entry.external_content && fts_count > backing_count);
        if drifted {
            return Err(fts_corrupt(format!("fts5_row_count_drift:{}", entry.table)));
        }
    }
    Ok(())
}

/// Runs FTS5 `VALUES('integrity-check')` for every manifest entry whose backing table exists.
/// On read-only connections (`SQLITE_READONLY`), skips cleanly so callers can pair this with
/// [`verify_fts5_read_only`] without false positives.
pub(crate) fn verify_fts5_integrity_commands(conn: &Connection) -> BistreResult<()> {
    for entry in &FTS5_MANIFEST {
        if !fts_table_exists(conn, entry.backing_table)? {
            continue;
        }
        if !fts_table_exists(conn, entry.table)? {
            return Err(fts_corrupt(format!("fts5_missing_table:{}", entry.table)));
        }
        let sql = format!(
            "INSERT INTO {t}({t}) VALUES('integrity-check')",
            t = entry.table
        );
        match conn.execute(&sql, []) {
            Ok(_) => {}
            Err(SqlErr::SqliteFailure(e, _)) if e.code == ErrorCode::ReadOnly => return Ok(()),
            Err(_) => return Err(fts_corrupt(format!("fts5_integrity_check:{}", entry.table))),
        }
    }
    Ok(())
}

/// Rebuilds every manifest FTS5 index inside an active `BEGIN IMMEDIATE` transaction, falling back
/// to `DROP TABLE IF EXISTS` + `CREATE VIRTUAL TABLE` when an index is missing or `rebuild` fails.
pub(crate) fn rebuild_fts5_manifest_tx(tx: &mut Transaction<'_>) -> BistreResult<()> {
    for entry in &FTS5_MANIFEST {
        if !fts_table_exists(tx, entry.backing_table)? {
            continue;
        }
        if entry.external_content {
            let rebuild_sql = format!("INSERT INTO {t}({t}) VALUES('rebuild');", t = entry.table);
            let fast_ok = if fts_table_exists(tx, entry.table)? {
                let mut sp = tx.savepoint().map_err(map_sqlite_err)?;
                match sp.execute_batch(&rebuild_sql) {
                    Ok(()) => {
                        sp.commit().map_err(map_sqlite_err)?;
                        true
                    }
                    Err(err) => {
                        tracing::warn!(table = entry.table, error = %err, "FTS5 rebuild failed; falling back to DROP+CREATE");
                        if let Err(rb) = sp.rollback() {
                            tracing::debug!(table = entry.table, error = %rb, "FTS5 rebuild savepoint rollback failed");
                        }
                        false
                    }
                }
            } else {
                false
            };
            if !fast_ok {
                tx.execute_batch(&format!(
                    "DROP TABLE IF EXISTS {}; {}; {}",
                    entry.table, entry.create_vtab_sql, rebuild_sql
                ))
                .map_err(map_sqlite_err)?;
            }
        } else {
            crate::schema_v22::rebuild_cjk_index_tx(tx)?;
        }
        tx.execute_batch(entry.create_triggers_sql)
            .map_err(map_sqlite_err)?;
    }
    crate::boot_snapshot::delete_kv_meta_on(tx, crate::boot_snapshot::KV_BOOTSTRAP_VERSION_KEY)?;
    crate::boot_snapshot::delete_kv_meta_on(tx, "search.fts_stale")
}
