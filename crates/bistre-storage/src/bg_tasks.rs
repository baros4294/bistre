//! SQLite persistence for event-driven background shell and async tasks (Schema v14).

use bistre_protocol::{BackgroundTaskRecord, BackgroundTaskStatus, BistreResult};
use rusqlite::params;

use crate::{StorageHandle, thread_repo::exec_cached};

macro_rules! bg_task_select_sql {
    ($suffix:literal) => {
        concat!(
            "SELECT id, thread_id, run_id, label, command, status, is_daemon, exit_code, output_tail, output_overflow_path, started_at_ms, finished_at_ms FROM background_tasks",
            $suffix
        )
    };
}

const BG_TASK_BY_ID_SQL: &str = bg_task_select_sql!(" WHERE id = ?1");

fn map_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<BackgroundTaskRecord> {
    let is_daemon_raw: i64 = row.get(6)?;
    Ok(BackgroundTaskRecord {
        id: row.get(0)?,
        thread_id: row.get(1)?,
        run_id: row.get(2)?,
        label: row.get(3)?,
        command: row.get(4)?,
        status: crate::query_util::parse_sql_enum(
            5,
            &row.get::<_, String>(5)?,
            BackgroundTaskStatus::try_parse,
            "background_task_status",
        )?,
        is_daemon: is_daemon_raw != 0,
        exit_code: row.get(7)?,
        output_tail: row.get(8)?,
        output_overflow_path: row.get(9)?,
        started_at_ms: row.get(10)?,
        finished_at_ms: row.get(11)?,
    })
}

impl StorageHandle {
    /// Persists a background task row, rejecting updates once the row reaches a terminal status.
    /// Returns `true` when the insert or update modified a row.
    pub fn upsert_background_task(&self, task: BackgroundTaskRecord) -> BistreResult<bool> {
        self.write(move |conn| {
            exec_cached(
                conn,
                "INSERT INTO background_tasks (id, thread_id, run_id, label, command, status, is_daemon, exit_code, output_tail, output_overflow_path, started_at_ms, finished_at_ms) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12) ON CONFLICT(id) DO UPDATE SET status = excluded.status, exit_code = excluded.exit_code, output_tail = excluded.output_tail, output_overflow_path = excluded.output_overflow_path, finished_at_ms = excluded.finished_at_ms WHERE background_tasks.status = 'running'",
                params![task.id, task.thread_id, task.run_id, task.label, task.command, task.status.as_str(), i64::from(task.is_daemon), task.exit_code, task.output_tail, task.output_overflow_path, task.started_at_ms, task.finished_at_ms],
            )
            .map(|changed| changed > 0)
        })
    }

    /// Loads one background task by id.
    pub fn get_background_task(&self, task_id: &str) -> BistreResult<Option<BackgroundTaskRecord>> {
        crate::query_opt(
            &*self.open_reader()?,
            BG_TASK_BY_ID_SQL,
            params![task_id],
            map_row,
        )
    }

    /// Lists background tasks (newest first), optionally scoped to one thread.
    pub fn list_background_tasks(
        &self,
        thread_id: Option<&str>,
        limit: usize,
    ) -> BistreResult<Vec<BackgroundTaskRecord>> {
        list_background_tasks_on(&*self.open_reader()?, thread_id, limit)
    }

    /// Reconciles any `running` rows left behind by a prior crashed process as `interrupted`.
    pub fn reconcile_stale_background_tasks(&self, now_ms: i64) -> BistreResult<u64> {
        let has_running: bool = crate::query_one(
            &*self.open_reader()?,
            "SELECT EXISTS(SELECT 1 FROM background_tasks WHERE status = 'running')",
            [],
            |row| row.get(0),
        )?;
        if !has_running {
            return Ok(0);
        }
        let sql = "UPDATE background_tasks SET status = 'interrupted', finished_at_ms = COALESCE(finished_at_ms, ?1) WHERE status = 'running'";
        Ok(u64::try_from(self.write_exec(sql, [now_ms])?).unwrap_or(0))
    }
}

pub(crate) const LIST_BG_TASKS_ALL_SQL: &str =
    bg_task_select_sql!(" ORDER BY started_at_ms DESC LIMIT ?1");
pub(crate) const LIST_BG_TASKS_BY_THREAD_SQL: &str =
    bg_task_select_sql!(" WHERE thread_id = ?1 ORDER BY started_at_ms DESC LIMIT ?2");

pub(crate) fn list_background_tasks_on(
    conn: &rusqlite::Connection,
    thread_id: Option<&str>,
    limit: usize,
) -> BistreResult<Vec<BackgroundTaskRecord>> {
    let capped = i64::try_from(limit.clamp(1, 200)).unwrap_or(50);
    if let Some(tid) = thread_id {
        crate::query_all(
            conn,
            LIST_BG_TASKS_BY_THREAD_SQL,
            params![tid, capped],
            map_row,
        )
    } else {
        crate::query_all(conn, LIST_BG_TASKS_ALL_SQL, [capped], map_row)
    }
}
