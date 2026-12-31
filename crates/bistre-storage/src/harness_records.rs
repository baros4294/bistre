//! Workspace checkpoints, attachments, memory entries, and schedules (`impl StorageHandle`).

use std::sync::Arc;

use bistre_protocol::{
    BistreError, CronJobRecord, DiagnosticKey, MemoryEntryRecord, MemoryScopeKind, ThreadMode,
    UnattendedPolicy, WorkspaceCheckpointRecord,
};
use rusqlite::{params_from_iter, types::Value};

use crate::scoped_search::{
    MemoryAccessScope, MemoryScopeFilter, append_memory_access, append_memory_filter,
};
use crate::search::SqlQuery;

use super::{BistreResult, Connection, StorageHandle, Uuid, now_unix_ms, params};
use crate::thread_repo::exec_cached;

/// Conflict policy for `memory_entries.source_thread_id` on `id` collision.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum MemorySourceThreadConflict {
    /// Overwrite `source_thread_id` with the incoming value (single-record upsert).
    OverwriteSourceThread,
    /// Preserve any existing `source_thread_id` on conflict (settings bundle import).
    PreserveSourceThread,
}

pub(crate) fn upsert_memory_entry_on(
    conn: &Connection,
    entry: &MemoryEntryRecord,
    conflict: MemorySourceThreadConflict,
    fts_active: bool,
) -> BistreResult<()> {
    let overwrite = i64::from(conflict == MemorySourceThreadConflict::OverwriteSourceThread);
    let rowid: i64 = crate::query_one(
        conn,
        "INSERT INTO memory_entries (id, scope, scope_id, key, content, source_thread_id, pinned, updated_at_ms) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8) ON CONFLICT(id) DO UPDATE SET scope = excluded.scope, scope_id = excluded.scope_id, key = excluded.key, content = excluded.content, source_thread_id = CASE WHEN ?9 != 0 THEN excluded.source_thread_id ELSE memory_entries.source_thread_id END, pinned = excluded.pinned, updated_at_ms = excluded.updated_at_ms RETURNING rowid",
        params![
            entry.id,
            entry.scope.as_str(),
            entry.scope_id,
            entry.key,
            entry.content,
            entry.source_thread_id,
            i64::from(entry.pinned),
            entry.updated_at_ms,
            overwrite
        ],
        |r| r.get(0),
    )?;
    crate::search::sync_memory_cjk_upsert(conn, rowid, &entry.key, &entry.content, fts_active)
}

pub(crate) fn upsert_cron_job_on(conn: &Connection, job: &CronJobRecord) -> BistreResult<()> {
    exec_cached(
        conn,
        "INSERT INTO cron_jobs (id, name, workspace_id, assistant_id, schedule_expr, prompt, mode, unattended_policy, use_worktree, enabled, next_run_ms, last_run_id, last_status) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13) ON CONFLICT(id) DO UPDATE SET name = excluded.name, workspace_id = excluded.workspace_id, assistant_id = excluded.assistant_id, schedule_expr = excluded.schedule_expr, prompt = excluded.prompt, mode = excluded.mode, unattended_policy = excluded.unattended_policy, use_worktree = excluded.use_worktree, enabled = excluded.enabled, next_run_ms = excluded.next_run_ms, last_run_id = excluded.last_run_id, last_status = excluded.last_status",
        params![job.id, job.name, job.workspace_id, job.assistant_id, job.schedule_expr, job.prompt, job.mode.as_str(), job.unattended_policy.as_str(), i64::from(job.use_worktree), i64::from(job.enabled), job.next_run_ms, job.last_run_id, job.last_status.to_storage_string()],
    )
    .map(|_| ())
}

pub use bistre_protocol::AttachmentRef;

impl StorageHandle {
    /// Stores a pre-edit workspace file snapshot (`workspace_checkpoints`) for instant 1-click Rewind.
    #[expect(
        clippy::too_many_arguments,
        reason = "Explicit workspace checkpoint columns persisted atomically."
    )]
    pub fn save_workspace_checkpoint(
        &self,
        thread_id: String,
        run_id: Option<String>,
        node_id: Option<String>,
        file_path: String,
        before_blake3: String,
        after_blake3: String,
        pre_image_blob: Vec<u8>,
    ) -> BistreResult<WorkspaceCheckpointRecord> {
        let rec = WorkspaceCheckpointRecord {
            id: Uuid::now_v7().to_string(),
            thread_id,
            run_id,
            node_id,
            file_path,
            before_blake3,
            after_blake3,
            pre_image_blob,
            created_at_ms: now_unix_ms(),
        };
        self.write(move |conn| {
            exec_cached(
                conn,
                "INSERT INTO workspace_checkpoints (id, thread_id, run_id, node_id, file_path, before_blake3, after_blake3, pre_image_blob, created_at_ms) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
                params![rec.id, rec.thread_id, rec.run_id, rec.node_id, rec.file_path, rec.before_blake3, rec.after_blake3, rec.pre_image_blob, rec.created_at_ms],
            )?;
            Ok(rec)
        })
    }

    /// Fetches a single workspace checkpoint by ID.
    pub fn get_workspace_checkpoint(
        &self,
        checkpoint_id: &str,
    ) -> BistreResult<Option<WorkspaceCheckpointRecord>> {
        crate::query_opt(
            &*self.open_reader()?,
            "SELECT id, thread_id, run_id, node_id, file_path, before_blake3, after_blake3, pre_image_blob, created_at_ms FROM workspace_checkpoints WHERE id = ?1",
            [checkpoint_id],
            map_checkpoint_row,
        )
    }

    /// Deletes rolled-back speculative workspace checkpoints by ID in one transaction so no
    /// orphaned checkpoint rows remain after a clean speculative rollback.
    pub fn delete_workspace_checkpoints(&self, checkpoint_ids: Vec<String>) -> BistreResult<u64> {
        if checkpoint_ids.is_empty() {
            return Ok(0);
        }
        self.write_tx(move |tx| {
            crate::fail_point_bail!("delete_workspace_checkpoints");
            #[cfg(any(test, feature = "failpoints"))]
            if let Some(path) = tx.path() {
                crate::fail_point_bail!(&format!("delete_workspace_checkpoints:{path}"));
            }
            let mut deleted: u64 = 0;
            for id in &checkpoint_ids {
                let n = exec_cached(tx, "DELETE FROM workspace_checkpoints WHERE id = ?1", [id])?;
                deleted = deleted.saturating_add(u64::try_from(n).unwrap_or(0));
            }
            Ok(deleted)
        })
    }

    /// Lists only `sha256` and `storage_rel_path` for attachments in `thread_id`, skipping
    /// `extracted_text`.
    pub fn list_attachment_refs(&self, thread_id: &str) -> BistreResult<Vec<AttachmentRef>> {
        let sql = "SELECT sha256, storage_rel_path FROM attachments WHERE thread_id = ?1 ORDER BY created_at_ms ASC";
        crate::query_all(&*self.open_reader()?, sql, [thread_id], |r| {
            Ok(AttachmentRef {
                sha256: r.get(0)?,
                storage_rel_path: r.get(1)?,
            })
        })
    }

    /// Upserts a persistent cross-chat / workspace / assistant memory item.
    #[expect(
        clippy::too_many_arguments,
        reason = "Explicit memory_entries columns persisted atomically."
    )]
    pub fn upsert_memory_entry(
        &self,
        id: Option<String>,
        scope: MemoryScopeKind,
        scope_id: String,
        key: String,
        content: String,
        source_thread_id: Option<String>,
        pinned: bool,
    ) -> BistreResult<MemoryEntryRecord> {
        let entry = MemoryEntryRecord {
            id: id.unwrap_or_default(),
            scope,
            scope_id,
            key,
            content,
            source_thread_id,
            pinned,
            updated_at_ms: 0,
        };
        self.upsert_memory_entry_checked(None, entry)
    }

    /// Upserts a memory entry only if both the target `(scope, scope_id)` and any existing row
    /// matching `entry.id` belong to `access`.
    pub fn upsert_memory_entry_scoped(
        &self,
        access: &MemoryAccessScope<'_>,
        mut entry: MemoryEntryRecord,
    ) -> BistreResult<MemoryEntryRecord> {
        entry.source_thread_id = Some(access.thread_id.to_owned());
        self.upsert_memory_entry_checked(Some(access), entry)
    }

    fn upsert_memory_entry_checked(
        &self,
        access: Option<&MemoryAccessScope<'_>>,
        mut entry: MemoryEntryRecord,
    ) -> BistreResult<MemoryEntryRecord> {
        let denied =
            || BistreError::with_detail(DiagnosticKey::ToolPathDenied, "memory_scope_denied");
        if access.is_some_and(|g| !g.allows(entry.scope, &entry.scope_id)) {
            return Err(denied());
        }
        let caller_id = (!entry.id.trim().is_empty()).then(|| entry.id.trim().to_owned());
        entry.id = caller_id
            .clone()
            .unwrap_or_else(|| Uuid::now_v7().to_string());
        entry.updated_at_ms = now_unix_ms();
        let to_write = entry.clone();
        let owner = access.map(|a| (a.thread_id.to_owned(), a.workspace_id.map(str::to_owned)));
        let shared = Arc::clone(&self.shared);
        self.write_node_change_tx(move |tx| {
            if let (Some((tid, wid)), Some(existing_id)) = (&owner, &caller_id) {
                let existing: Option<(String, String)> = crate::query_opt(
                    tx,
                    "SELECT scope, scope_id FROM memory_entries WHERE id = ?1",
                    [existing_id],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )?;
                let guard = MemoryAccessScope::new(tid, wid.as_deref());
                if existing.is_some_and(|(s, id)| {
                    MemoryScopeKind::try_parse(&s).is_none_or(|scope| !guard.allows(scope, &id))
                }) {
                    return Err(denied());
                }
            }
            upsert_memory_entry_on(
                tx,
                &to_write,
                MemorySourceThreadConflict::OverwriteSourceThread,
                shared.fts_active(),
            )
        })?;
        Ok(entry)
    }

    /// Lists persistent memory entries (optionally filtered by scope).
    pub fn list_memory_entries(
        &self,
        scope: Option<MemoryScopeKind>,
    ) -> BistreResult<Vec<MemoryEntryRecord>> {
        self.list_memory_entries_inner(MemoryScopeFilter::Unscoped(scope, None))
    }

    /// Lists persistent memory entries visible within `access` (optionally narrowed to `scope`).
    pub fn list_memory_entries_scoped(
        &self,
        scope: Option<MemoryScopeKind>,
        access: &MemoryAccessScope<'_>,
    ) -> BistreResult<Vec<MemoryEntryRecord>> {
        self.list_memory_entries_inner(MemoryScopeFilter::Scoped(scope, access))
    }

    fn list_memory_entries_inner(
        &self,
        filter: MemoryScopeFilter<'_>,
    ) -> BistreResult<Vec<MemoryEntryRecord>> {
        let mut q = SqlQuery::new(
            "SELECT id, scope, scope_id, key, content, source_thread_id, pinned, updated_at_ms FROM memory_entries WHERE 1=1",
        );
        append_memory_filter(&mut q, "", filter);
        q.sql.push_str(" ORDER BY pinned DESC, updated_at_ms DESC");
        q.query(&*self.open_reader()?, map_memory_row)
    }

    /// Deletes a memory entry by ID.
    pub fn delete_memory_entry(&self, entry_id: String) -> BistreResult<()> {
        let shared = Arc::clone(&self.shared);
        self.write_node_change_tx(move |tx| {
            let rowid: Option<i64> = crate::query_opt(
                tx,
                "DELETE FROM memory_entries WHERE id = ?1 RETURNING rowid",
                [&entry_id],
                |r| r.get(0),
            )?;
            if let Some(rowid) = rowid {
                crate::search::delete_memory_cjk_row(tx, rowid, shared.fts_active())?;
            }
            Ok(())
        })
    }

    /// Deletes a memory entry by ID only if it belongs to `access`; returns `StorageNotFound` when
    /// no owned row matched.
    pub fn delete_memory_entry_scoped(
        &self,
        entry_id: String,
        access: &MemoryAccessScope<'_>,
    ) -> BistreResult<()> {
        let mut q = SqlQuery::new("DELETE FROM memory_entries WHERE id = ?1");
        q.bind.push(Value::Text(entry_id));
        append_memory_access(&mut q, "", None, access);
        q.sql.push_str(" RETURNING rowid");
        let shared = Arc::clone(&self.shared);
        self.write_node_change_tx(move |tx| {
            let rowid: Option<i64> =
                crate::query_opt(tx, &q.sql, params_from_iter(q.bind.iter()), |r| r.get(0))?;
            let Some(rowid) = rowid else {
                return Err(BistreError::with_detail(
                    DiagnosticKey::StorageNotFound,
                    "memory_entry_not_found",
                ));
            };
            crate::search::delete_memory_cjk_row(tx, rowid, shared.fts_active())
        })
    }

    /// Upserts a scheduled cron/timer automation job.
    pub fn upsert_cron_job(&self, mut job: CronJobRecord) -> BistreResult<CronJobRecord> {
        if job.id.trim().is_empty() {
            job.id = Uuid::now_v7().to_string();
        }
        self.write(move |conn| {
            upsert_cron_job_on(conn, &job)?;
            Ok(job)
        })
    }

    /// Updates only the runtime status columns of a scheduled cron job so concurrent edits
    /// to its schedule, prompt, or enabled flag are never overwritten by the daemon runner.
    pub fn update_cron_job_run_state(
        &self,
        job_id: String,
        last_run_id: Option<String>,
        last_status: bistre_protocol::CronJobStatus,
    ) -> BistreResult<()> {
        let sql = "UPDATE cron_jobs SET last_run_id = ?2, last_status = ?3 WHERE id = ?1";
        self.write_exec(
            sql,
            (job_id, last_run_id, last_status.into_storage_string()),
        )
        .map(|_| ())
    }

    /// Lists all configured scheduled cron jobs.
    pub fn list_cron_jobs(&self) -> BistreResult<Vec<CronJobRecord>> {
        crate::query_all(
            &*self.open_reader()?,
            "SELECT id, name, workspace_id, assistant_id, schedule_expr, prompt, mode, unattended_policy, use_worktree, enabled, next_run_ms, last_run_id, last_status FROM cron_jobs ORDER BY enabled DESC, next_run_ms ASC",
            [],
            map_cron_job_row,
        )
    }

    /// Deletes a scheduled cron job by ID.
    pub fn delete_cron_job(&self, job_id: String) -> BistreResult<()> {
        self.write_exec("DELETE FROM cron_jobs WHERE id = ?1", [job_id])
            .map(|_| ())
    }

    /// Reads durable active/parked runs (excluding `indeterminate_halt`) and enabled cron jobs
    /// in a single read-only SQLite snapshot.
    pub fn durable_work_counts(&self) -> BistreResult<DurableWorkCounts> {
        let (runs, crons): (i64, i64) =
            crate::query_one(&*self.open_reader()?, DURABLE_WORK_COUNTS_SQL, [], |row| {
                Ok((row.get(0)?, row.get(1)?))
            })?;
        Ok(DurableWorkCounts {
            active_or_parked_runs: u32::try_from(runs.max(0)).unwrap_or(u32::MAX),
            enabled_cron_jobs: u32::try_from(crons.max(0)).unwrap_or(u32::MAX),
        })
    }

    /// Counts currently enabled scheduled cron jobs (used by active-scoped daemon lifecycle).
    pub fn count_enabled_cron_jobs(&self) -> BistreResult<u32> {
        let sql = "SELECT COUNT(*) FROM cron_jobs WHERE enabled != 0";
        let count: i64 = crate::query_one(&*self.open_reader()?, sql, [], |row| row.get(0))?;
        Ok(u32::try_from(count).unwrap_or(0))
    }
}

/// Counts of durable work that keep an active-scoped daemon alive.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct DurableWorkCounts {
    /// Durable runs in keep-alive statuses (`running`, `waiting_approval`, `waiting_for_tasks`,
    /// `backoff_wait`, `sleep_paused`). Excludes `indeterminate_halt`.
    pub active_or_parked_runs: u32,
    /// Currently enabled scheduled cron jobs.
    pub enabled_cron_jobs: u32,
}

const DURABLE_WORK_COUNTS_SQL: &str = concat!(
    "SELECT (SELECT COUNT(*) FROM agent_runs WHERE ",
    crate::harness::daemon_keep_alive_run_status_sql!(),
    "), (SELECT COUNT(*) FROM cron_jobs WHERE enabled != 0)"
);

fn map_checkpoint_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<WorkspaceCheckpointRecord> {
    Ok(WorkspaceCheckpointRecord {
        id: row.get(0)?,
        thread_id: row.get(1)?,
        run_id: row.get(2)?,
        node_id: row.get(3)?,
        file_path: row.get(4)?,
        before_blake3: row.get(5)?,
        after_blake3: row.get(6)?,
        pre_image_blob: row.get(7)?,
        created_at_ms: row.get(8)?,
    })
}

pub(crate) fn map_memory_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<MemoryEntryRecord> {
    Ok(MemoryEntryRecord {
        id: row.get(0)?,
        scope: crate::query_util::parse_sql_enum(
            1,
            &row.get::<_, String>(1)?,
            MemoryScopeKind::try_parse,
            "memory_scope",
        )?,
        scope_id: row.get(2)?,
        key: row.get(3)?,
        content: row.get(4)?,
        source_thread_id: row.get(5)?,
        pinned: row.get::<_, i64>(6)? != 0,
        updated_at_ms: row.get(7)?,
    })
}

fn map_cron_job_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<CronJobRecord> {
    Ok(CronJobRecord {
        id: row.get(0)?,
        name: row.get(1)?,
        workspace_id: row.get(2)?,
        assistant_id: row.get(3)?,
        schedule_expr: row.get(4)?,
        prompt: row.get(5)?,
        mode: crate::query_util::parse_sql_enum(
            6,
            &row.get::<_, String>(6)?,
            ThreadMode::try_parse,
            "thread_mode",
        )?,
        unattended_policy: UnattendedPolicy::parse(&row.get::<_, String>(7)?),
        use_worktree: row.get::<_, i64>(8)? != 0,
        enabled: row.get::<_, i64>(9)? != 0,
        next_run_ms: row.get(10)?,
        last_run_id: row.get(11)?,
        last_status: crate::query_util::parse_sql_enum(
            12,
            &row.get::<_, String>(12)?,
            bistre_protocol::CronJobStatus::try_parse,
            "cron_job_status",
        )?,
    })
}
