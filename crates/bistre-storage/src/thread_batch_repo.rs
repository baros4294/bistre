//! Atomic batch thread mutations (`impl StorageHandle`): bulk project move, pin/unpin,
//! and forensic bulk delete in one SQLite transaction.

use std::collections::HashSet;

use rusqlite::TransactionBehavior;

use super::thread_repo::{THREAD_KV_PREFIXES, exec_cached};
use super::{
    BistreError, BistreResult, DEFAULT_WORKSPACE_ID, DiagnosticKey, StorageHandle, map_sqlite_err,
    now_unix_ms, params,
};

fn dedup_thread_ids(thread_ids: Vec<String>) -> Vec<String> {
    let mut seen = HashSet::with_capacity(thread_ids.len());
    let mut unique = Vec::with_capacity(thread_ids.len());
    for raw in thread_ids {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        if seen.insert(trimmed.to_owned()) {
            unique.push(trimmed.to_owned());
        }
    }
    unique
}

fn delete_thread_rows_in_tx(tx: &rusqlite::Transaction<'_>, thread_id: &str) -> BistreResult<bool> {
    let has_runs: bool = tx
        .prepare_cached("SELECT EXISTS(SELECT 1 FROM agent_runs WHERE thread_id = ?1)")
        .map_err(map_sqlite_err)?
        .query_row([thread_id], |r| r.get(0))
        .map_err(map_sqlite_err)?;
    if has_runs {
        exec_cached(
            tx,
            "DELETE FROM tool_execution_intents WHERE run_id IN (SELECT id FROM agent_runs WHERE thread_id = ?1)",
            thread_id,
        )?;
        exec_cached(
            tx,
            "DELETE FROM run_steps WHERE run_id IN (SELECT id FROM agent_runs WHERE thread_id = ?1)",
            thread_id,
        )?;
        exec_cached(tx, "DELETE FROM agent_runs WHERE thread_id = ?1", thread_id)?;
    }
    exec_cached(
        tx,
        "DELETE FROM engine_events_log WHERE thread_id = ?1",
        thread_id,
    )?;
    if exec_cached(tx, "DELETE FROM threads WHERE id = ?1", thread_id)? == 0 {
        return Ok(false);
    }
    let mut del_kv = tx
        .prepare_cached("DELETE FROM kv_meta WHERE key = ?1")
        .map_err(map_sqlite_err)?;
    for prefix in THREAD_KV_PREFIXES {
        del_kv
            .execute([format!("{prefix}{thread_id}")])
            .map_err(map_sqlite_err)?;
    }
    Ok(true)
}

impl StorageHandle {
    /// Moves every thread in `thread_ids` into `project_id` (or the default workspace when `None`)
    /// inside a single immediate transaction. Validates the target workspace once before mutating
    /// any thread and returns `StorageNotFound` if the workspace does not exist.
    pub fn move_threads_to_project_batch(
        &self,
        thread_ids: Vec<String>,
        project_id: Option<String>,
    ) -> BistreResult<u32> {
        let ids = dedup_thread_ids(thread_ids);
        let target = project_id
            .map(|s| s.trim().to_owned())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| DEFAULT_WORKSPACE_ID.to_owned());
        self.write(move |conn| {
            let tx = conn
                .transaction_with_behavior(TransactionBehavior::Immediate)
                .map_err(map_sqlite_err)?;
            let known: bool = tx
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM workspaces WHERE id = ?1)",
                    params![target],
                    |row| row.get(0),
                )
                .map_err(map_sqlite_err)?;
            if !known {
                return Err(BistreError::new(DiagnosticKey::StorageNotFound));
            }
            let mut moved = 0u32;
            {
                let mut stmt = tx
                    .prepare_cached("UPDATE threads SET workspace_id = ?1 WHERE id = ?2")
                    .map_err(map_sqlite_err)?;
                for id in &ids {
                    let changed = stmt.execute(params![target, id]).map_err(map_sqlite_err)?;
                    moved = moved.saturating_add(u32::try_from(changed).unwrap_or(u32::MAX));
                }
            }
            tx.commit().map_err(map_sqlite_err)?;
            Ok(moved)
        })
    }

    /// Sets `is_pinned` for every thread in `thread_ids` inside a single immediate transaction.
    pub fn set_threads_pinned_batch(
        &self,
        thread_ids: Vec<String>,
        is_pinned: bool,
    ) -> BistreResult<u32> {
        let ids = dedup_thread_ids(thread_ids);
        if ids.is_empty() {
            return Ok(0);
        }
        let now = now_unix_ms();
        let pin_flag = i64::from(is_pinned);
        self.write(move |conn| {
            let tx = conn
                .transaction_with_behavior(TransactionBehavior::Immediate)
                .map_err(map_sqlite_err)?;
            let mut updated = 0u32;
            {
                let mut stmt = tx
                    .prepare_cached(
                        "UPDATE threads SET is_pinned = ?1, updated_at_ms = ?2 WHERE id = ?3",
                    )
                    .map_err(map_sqlite_err)?;
                for id in &ids {
                    let changed = stmt
                        .execute(params![pin_flag, now, id])
                        .map_err(map_sqlite_err)?;
                    updated = updated.saturating_add(u32::try_from(changed).unwrap_or(u32::MAX));
                }
            }
            tx.commit().map_err(map_sqlite_err)?;
            Ok(updated)
        })
    }

    /// Deletes every thread in `thread_ids` and all derived rows in one immediate transaction,
    /// followed by one FTS5 shadow-table scrub and one forensic `wal_checkpoint(TRUNCATE)` pass.
    pub fn delete_threads_batch(&self, thread_ids: Vec<String>) -> BistreResult<u32> {
        let ids = dedup_thread_ids(thread_ids);
        if ids.is_empty() {
            return Ok(0);
        }
        let db_path = self.db_path.clone();
        let purge_ids = ids.clone();
        let fts_secure_delete = self.fts_secure_delete;
        // Quiesce pooled readers once around the single writer turn so `wal_checkpoint(TRUNCATE)`
        // completes once for the whole batch.
        let _quiesce = self.quiesce_read_pool();
        let deleted = self.write_node_change(move |conn| {
            let tx = conn
                .transaction_with_behavior(TransactionBehavior::Immediate)
                .map_err(map_sqlite_err)?;
            let mut count = 0u32;
            for id in &ids {
                if delete_thread_rows_in_tx(&tx, id)? {
                    count = count.saturating_add(1);
                }
            }
            if count == 0 {
                tx.commit().map_err(map_sqlite_err)?;
                return Ok(0);
            }
            crate::durability::scrub_fts5_after_delete(&tx, fts_secure_delete)?;
            tx.commit().map_err(map_sqlite_err)?;
            crate::durability::finalize_forensic_delete(conn, &db_path)?;
            Ok(count)
        })?;
        for id in &purge_ids {
            self.event_ring.purge_thread(id);
        }
        Ok(deleted)
    }
}
