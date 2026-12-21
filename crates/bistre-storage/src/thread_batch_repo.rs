//! Atomic batch thread mutations (`impl StorageHandle`): bulk project move, pin/unpin,
//! and forensic bulk delete in one SQLite transaction.

use std::collections::HashSet;

use super::durability::{immediate_tx, query_exists};
use super::thread_repo::{THREAD_KV_PREFIXES, exec_cached};
use super::{
    BistreError, BistreResult, DEFAULT_WORKSPACE_ID, DiagnosticKey, StorageHandle, map_sqlite_err,
    now_unix_ms, params,
};

fn dedup_thread_ids(thread_ids: Vec<String>) -> Vec<String> {
    let mut seen = HashSet::with_capacity(thread_ids.len());
    thread_ids
        .into_iter()
        .filter_map(|raw| {
            let trimmed = raw.trim();
            (!trimmed.is_empty() && seen.insert(trimmed.to_owned())).then(|| trimmed.to_owned())
        })
        .collect()
}

fn delete_thread_rows_in_tx(tx: &rusqlite::Transaction<'_>, thread_id: &str) -> BistreResult<bool> {
    if query_exists(
        tx,
        "SELECT EXISTS(SELECT 1 FROM agent_runs WHERE thread_id = ?1)",
        thread_id,
    )? {
        exec_cached(
            tx,
            "DELETE FROM tool_execution_intents WHERE run_id IN (SELECT id FROM agent_runs WHERE thread_id = ?1)",
            [thread_id],
        )?;
        exec_cached(
            tx,
            "DELETE FROM run_steps WHERE run_id IN (SELECT id FROM agent_runs WHERE thread_id = ?1)",
            [thread_id],
        )?;
        exec_cached(
            tx,
            "DELETE FROM agent_runs WHERE thread_id = ?1",
            [thread_id],
        )?;
    }
    exec_cached(
        tx,
        "DELETE FROM engine_events_log WHERE thread_id = ?1",
        [thread_id],
    )?;
    exec_cached(
        tx,
        "DELETE FROM memory_entries WHERE scope = 'thread' AND scope_id = ?1",
        [thread_id],
    )?;
    if exec_cached(tx, "DELETE FROM threads WHERE id = ?1", [thread_id])? == 0 {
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

fn exec_batch<F>(
    tx: &rusqlite::Transaction<'_>,
    sql: &str,
    ids: &[String],
    mut run: F,
) -> BistreResult<u32>
where
    F: FnMut(&mut rusqlite::CachedStatement<'_>, &str) -> rusqlite::Result<usize>,
{
    let mut stmt = tx.prepare_cached(sql).map_err(map_sqlite_err)?;
    let mut total = 0u32;
    for id in ids {
        let changed = run(&mut stmt, id).map_err(map_sqlite_err)?;
        total = total.saturating_add(u32::try_from(changed).unwrap_or(u32::MAX));
    }
    Ok(total)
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
        self.write_tx(move |tx| {
            if !query_exists(
                tx,
                "SELECT EXISTS(SELECT 1 FROM workspaces WHERE id = ?1)",
                &target,
            )? {
                return Err(BistreError::new(DiagnosticKey::StorageNotFound));
            }
            exec_batch(
                tx,
                "UPDATE threads SET workspace_id = ?1 WHERE id = ?2",
                &ids,
                |s, id| s.execute(params![target, id]),
            )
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
        let (now, pin_flag) = (now_unix_ms(), i64::from(is_pinned));
        self.write_tx(move |tx| {
            exec_batch(
                tx,
                "UPDATE threads SET is_pinned = ?1, updated_at_ms = ?2 WHERE id = ?3",
                &ids,
                |s, id| s.execute(params![pin_flag, now, id]),
            )
        })
    }

    /// Deletes every thread in `thread_ids` and all derived rows in one immediate transaction,
    /// followed by one FTS5 shadow-table scrub and one forensic `wal_checkpoint(TRUNCATE)` pass.
    pub fn delete_threads_batch(&self, thread_ids: Vec<String>) -> BistreResult<u32> {
        let ids = dedup_thread_ids(thread_ids);
        if ids.is_empty() {
            return Ok(0);
        }
        let (db_path, read_pool, event_ring, has_pre_mig, fts_secure_delete) = (
            self.db_path.clone(),
            self.read_pool.clone(),
            std::sync::Arc::clone(&self.event_ring),
            std::sync::Arc::clone(&self.has_pre_migration_backups),
            self.fts_secure_delete,
        );
        let deleted = self.write_node_change(move |conn| {
            let tx = immediate_tx(conn)?;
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
            crate::forensic_scrub::scrub_fts5_for_forensic_delete(&tx, fts_secure_delete)?;
            tx.commit().map_err(map_sqlite_err)?;
            for id in &ids {
                event_ring.purge_thread(id);
            }
            let _quiesce = read_pool.quiesce();
            crate::durability::finalize_forensic_delete(
                conn,
                &db_path,
                Some(&read_pool),
                Some(&has_pre_mig),
            )?;
            Ok(count)
        })?;
        Ok(deleted)
    }
}
