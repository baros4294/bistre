//! Idempotent `v16 -> v17` SQLite schema migration and durable ephemeral remote-upload deletion queue.
//!
//! Tracks provider-side ephemeral uploaded `file_id`s in `pending_remote_deletions` so interrupted
//! runs, cancelled uploads, or transient provider errors never strand remote files across restarts.

use std::path::Path;

use bistre_protocol::BistreResult;
use rusqlite::{Connection, params};
use uuid::Uuid;

use crate::StorageHandle;
use crate::durability::map_sqlite_err;

const SCHEMA_V17_PENDING_REMOTE_DELETIONS_SQL: &str = r"
CREATE TABLE IF NOT EXISTS pending_remote_deletions (
    id TEXT PRIMARY KEY NOT NULL,
    provider_id TEXT NOT NULL,
    file_id TEXT NOT NULL,
    attempts INTEGER NOT NULL DEFAULT 0,
    next_retry_at_ms INTEGER NOT NULL,
    created_at_ms INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_pending_remote_deletions_due
    ON pending_remote_deletions (next_retry_at_ms, attempts);

CREATE UNIQUE INDEX IF NOT EXISTS idx_pending_remote_deletions_provider_file
    ON pending_remote_deletions (provider_id, file_id);
";

/// Durable row representing a provider-side ephemeral upload awaiting remote `DELETE`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PendingRemoteDeletion {
    pub id: String,
    pub provider_id: String,
    pub file_id: String,
    pub attempts: u32,
    pub next_retry_at_ms: i64,
    pub created_at_ms: i64,
}

/// Runs the idempotent `v16 -> v17` migration step when `current_v < 17`.
pub(crate) fn apply_if_needed(
    conn: &mut Connection,
    db_path: &Path,
    current_v: u32,
) -> BistreResult<()> {
    if current_v < 17 {
        crate::schema::run_tx_migration(conn, db_path, 17, "v16_to_v17", apply_v16_to_v17_tx)?;
    }
    Ok(())
}

/// Applies the idempotent `v16 -> v17` migration inside the caller's `BEGIN IMMEDIATE` transaction.
pub(crate) fn apply_v16_to_v17_tx(tx: &rusqlite::Transaction<'_>) -> BistreResult<()> {
    tx.execute_batch(SCHEMA_V17_PENDING_REMOTE_DELETIONS_SQL)
        .map_err(map_sqlite_err)
}

impl StorageHandle {
    /// Persists an ephemeral provider `file_id` awaiting remote deletion (idempotent on
    /// `(provider_id, file_id)`), returning the canonical queue row `id`.
    pub fn enqueue_pending_remote_deletion(
        &self,
        provider_id: String,
        file_id: String,
        now_ms: i64,
    ) -> BistreResult<String> {
        let candidate_id = Uuid::now_v7().to_string();
        self.write(move |conn| {
            conn.execute(
                "INSERT INTO pending_remote_deletions
                     (id, provider_id, file_id, attempts, next_retry_at_ms, created_at_ms)
                 VALUES (?1, ?2, ?3, 0, ?4, ?4)
                 ON CONFLICT(provider_id, file_id) DO NOTHING",
                params![candidate_id, provider_id, file_id, now_ms],
            )
            .map_err(map_sqlite_err)?;
            conn.query_row(
                "SELECT id FROM pending_remote_deletions WHERE provider_id = ?1 AND file_id = ?2",
                params![provider_id, file_id],
                |row| row.get(0),
            )
            .map_err(map_sqlite_err)
        })
    }

    /// Lists due `pending_remote_deletions` whose retry deadline has passed and attempt count is
    /// strictly below `max_attempts`, oldest due first.
    pub fn list_due_pending_remote_deletions(
        &self,
        now_ms: i64,
        max_attempts: u32,
        limit: usize,
    ) -> BistreResult<Vec<PendingRemoteDeletion>> {
        let conn = self.open_reader()?;
        let mut stmt = conn
            .prepare_cached(
                "SELECT id, provider_id, file_id, attempts, next_retry_at_ms, created_at_ms
                 FROM pending_remote_deletions
                 WHERE next_retry_at_ms <= ?1 AND attempts < ?2
                 ORDER BY next_retry_at_ms ASC, created_at_ms ASC
                 LIMIT ?3",
            )
            .map_err(map_sqlite_err)?;
        let max_att = i64::from(max_attempts);
        let bounded_limit = i64::try_from(limit.clamp(1, 1024)).unwrap_or(64);
        let rows = stmt
            .query_map(params![now_ms, max_att, bounded_limit], |row| {
                let raw_attempts: i64 = row.get(3)?;
                Ok(PendingRemoteDeletion {
                    id: row.get(0)?,
                    provider_id: row.get(1)?,
                    file_id: row.get(2)?,
                    attempts: u32::try_from(raw_attempts.max(0)).unwrap_or(u32::MAX),
                    next_retry_at_ms: row.get(4)?,
                    created_at_ms: row.get(5)?,
                })
            })
            .map_err(map_sqlite_err)?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row.map_err(map_sqlite_err)?);
        }
        Ok(out)
    }

    /// Increments `attempts` for a pending deletion row and schedules its next retry timestamp.
    pub fn mark_pending_remote_deletion_attempt(
        &self,
        id: String,
        next_retry_at_ms: i64,
    ) -> BistreResult<()> {
        self.write(move |conn| {
            conn.execute(
                "UPDATE pending_remote_deletions
                 SET attempts = attempts + 1, next_retry_at_ms = ?2
                 WHERE id = ?1",
                params![id, next_retry_at_ms],
            )
            .map_err(map_sqlite_err)?;
            Ok(())
        })
    }

    /// Removes a completed or unrecoverable pending deletion row by primary key `id`.
    pub fn remove_pending_remote_deletion(&self, id: String) -> BistreResult<()> {
        self.write(move |conn| {
            conn.execute("DELETE FROM pending_remote_deletions WHERE id = ?1", [id])
                .map_err(map_sqlite_err)?;
            Ok(())
        })
    }

    /// Removes a pending deletion row by `(provider_id, file_id)`.
    pub fn remove_pending_remote_deletion_by_file(
        &self,
        provider_id: String,
        file_id: String,
    ) -> BistreResult<()> {
        self.write(move |conn| {
            conn.execute(
                "DELETE FROM pending_remote_deletions WHERE provider_id = ?1 AND file_id = ?2",
                params![provider_id, file_id],
            )
            .map_err(map_sqlite_err)?;
            Ok(())
        })
    }

    /// Deletes all pending deletion rows belonging to `provider_id`, returning the removed count.
    pub fn clear_pending_remote_deletions_for_provider(
        &self,
        provider_id: String,
    ) -> BistreResult<usize> {
        self.write(move |conn| {
            conn.execute(
                "DELETE FROM pending_remote_deletions WHERE provider_id = ?1",
                [provider_id],
            )
            .map_err(map_sqlite_err)
        })
    }
}
