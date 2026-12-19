//! SQLite persistence for event-driven background shell and async tasks (Schema v14).

use bistre_protocol::{BackgroundTaskRecord, BackgroundTaskStatus, BistreResult};
use rusqlite::{OptionalExtension, params};

use crate::{StorageHandle, map_sqlite_err};

/// v13 -> v14 (additive): durable `background_tasks` table linked to `threads`.
pub(crate) const SCHEMA_V14_BG_TASKS_SQL: &str = r"
CREATE TABLE IF NOT EXISTS background_tasks (
    id TEXT PRIMARY KEY,
    thread_id TEXT NOT NULL,
    run_id TEXT,
    label TEXT NOT NULL DEFAULT '',
    command TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'running',
    is_daemon INTEGER NOT NULL DEFAULT 0,
    exit_code INTEGER,
    output_tail TEXT NOT NULL DEFAULT '',
    output_overflow_path TEXT,
    started_at_ms INTEGER NOT NULL,
    finished_at_ms INTEGER,
    FOREIGN KEY (thread_id) REFERENCES threads(id) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_bg_tasks_thread_started
    ON background_tasks (thread_id, started_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_bg_tasks_status
    ON background_tasks (status, started_at_ms DESC);
";

fn map_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<BackgroundTaskRecord> {
    let status_raw: String = row.get(5)?;
    let is_daemon_raw: i64 = row.get(6)?;
    Ok(BackgroundTaskRecord {
        id: row.get(0)?,
        thread_id: row.get(1)?,
        run_id: row.get(2)?,
        label: row.get(3)?,
        command: row.get(4)?,
        status: BackgroundTaskStatus::parse(&status_raw),
        is_daemon: is_daemon_raw != 0,
        exit_code: row.get(7)?,
        output_tail: row.get(8)?,
        output_overflow_path: row.get(9)?,
        started_at_ms: row.get(10)?,
        finished_at_ms: row.get(11)?,
    })
}

impl StorageHandle {
    /// Persists a newly spawned background task row.
    pub fn upsert_background_task(&self, task: BackgroundTaskRecord) -> BistreResult<()> {
        self.write(move |conn| {
            conn.execute(
                "INSERT INTO background_tasks (
                    id, thread_id, run_id, label, command, status, is_daemon,
                    exit_code, output_tail, output_overflow_path, started_at_ms, finished_at_ms
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)
                 ON CONFLICT(id) DO UPDATE SET
                    status = excluded.status,
                    exit_code = excluded.exit_code,
                    output_tail = excluded.output_tail,
                    output_overflow_path = excluded.output_overflow_path,
                    finished_at_ms = excluded.finished_at_ms",
                params![
                    task.id,
                    task.thread_id,
                    task.run_id,
                    task.label,
                    task.command,
                    task.status.as_str(),
                    i64::from(task.is_daemon),
                    task.exit_code,
                    task.output_tail,
                    task.output_overflow_path,
                    task.started_at_ms,
                    task.finished_at_ms,
                ],
            )
            .map_err(map_sqlite_err)?;
            Ok(())
        })
    }

    /// Loads one background task by id.
    pub fn get_background_task(&self, task_id: &str) -> BistreResult<Option<BackgroundTaskRecord>> {
        let conn = self.open_reader()?;
        let mut stmt = conn
            .prepare_cached(
                "SELECT id, thread_id, run_id, label, command, status, is_daemon,
                        exit_code, output_tail, output_overflow_path, started_at_ms, finished_at_ms
                 FROM background_tasks WHERE id = ?1",
            )
            .map_err(map_sqlite_err)?;
        stmt.query_row(params![task_id], map_row)
            .optional()
            .map_err(map_sqlite_err)
    }

    /// Lists background tasks (newest first), optionally scoped to one thread.
    pub fn list_background_tasks(
        &self,
        thread_id: Option<&str>,
        limit: usize,
    ) -> BistreResult<Vec<BackgroundTaskRecord>> {
        let conn = self.open_reader()?;
        let capped = i64::try_from(limit.clamp(1, 200)).unwrap_or(50);
        let mut out = Vec::new();
        if let Some(tid) = thread_id {
            let mut stmt = conn
                .prepare_cached(
                    "SELECT id, thread_id, run_id, label, command, status, is_daemon,
                            exit_code, output_tail, output_overflow_path, started_at_ms, finished_at_ms
                     FROM background_tasks
                     WHERE thread_id = ?1
                     ORDER BY started_at_ms DESC
                     LIMIT ?2",
                )
                .map_err(map_sqlite_err)?;
            let rows = stmt
                .query_map(params![tid, capped], map_row)
                .map_err(map_sqlite_err)?;
            for row in rows {
                out.push(row.map_err(map_sqlite_err)?);
            }
        } else {
            let mut stmt = conn
                .prepare(
                    "SELECT id, thread_id, run_id, label, command, status, is_daemon,
                            exit_code, output_tail, output_overflow_path, started_at_ms, finished_at_ms
                     FROM background_tasks
                     ORDER BY started_at_ms DESC
                     LIMIT ?1",
                )
                .map_err(map_sqlite_err)?;
            let rows = stmt
                .query_map(params![capped], map_row)
                .map_err(map_sqlite_err)?;
            for row in rows {
                out.push(row.map_err(map_sqlite_err)?);
            }
        }
        Ok(out)
    }

    /// Reconciles any `running` rows left behind by a prior crashed process as `interrupted`.
    pub fn reconcile_stale_background_tasks(&self, now_ms: i64) -> BistreResult<u64> {
        self.write(move |conn| {
            let changed = conn
                .execute(
                    "UPDATE background_tasks
                     SET status = 'interrupted', finished_at_ms = COALESCE(finished_at_ms, ?1)
                     WHERE status = 'running'",
                    params![now_ms],
                )
                .map_err(map_sqlite_err)?;
            Ok(u64::try_from(changed).unwrap_or(0))
        })
    }
}
