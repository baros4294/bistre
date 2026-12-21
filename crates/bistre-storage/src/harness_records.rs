//! Workspace checkpoints, attachments, memory entries, and schedules (`impl StorageHandle`).

use bistre_protocol::{
    CronJobRecord, MemoryEntryRecord, ThreadMode, UnattendedPolicy, WorkspaceCheckpointRecord,
};

use super::{BistreResult, Connection, StorageHandle, Uuid, map_sqlite_err, now_unix_ms, params};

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
) -> BistreResult<()> {
    let overwrite_source_thread = i64::from(matches!(
        conflict,
        MemorySourceThreadConflict::OverwriteSourceThread
    ));
    conn.execute(
        "INSERT INTO memory_entries (id, scope, scope_id, key, content, source_thread_id, pinned, updated_at_ms)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
         ON CONFLICT(id) DO UPDATE SET
            scope = excluded.scope,
            scope_id = excluded.scope_id,
            key = excluded.key,
            content = excluded.content,
            source_thread_id = CASE WHEN ?9 != 0 THEN excluded.source_thread_id ELSE memory_entries.source_thread_id END,
            pinned = excluded.pinned,
            updated_at_ms = excluded.updated_at_ms",
        params![
            entry.id,
            entry.scope,
            entry.scope_id,
            entry.key,
            entry.content,
            entry.source_thread_id,
            i64::from(entry.pinned),
            entry.updated_at_ms,
            overwrite_source_thread,
        ],
    )
    .map_err(map_sqlite_err)?;
    Ok(())
}

pub(crate) fn upsert_cron_job_on(conn: &Connection, job: &CronJobRecord) -> BistreResult<()> {
    conn.execute(
        "INSERT INTO cron_jobs (
            id, name, workspace_id, assistant_id, schedule_expr, prompt, mode,
            unattended_policy, use_worktree, enabled, next_run_ms, last_run_id, last_status
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)
         ON CONFLICT(id) DO UPDATE SET
            name = excluded.name,
            workspace_id = excluded.workspace_id,
            assistant_id = excluded.assistant_id,
            schedule_expr = excluded.schedule_expr,
            prompt = excluded.prompt,
            mode = excluded.mode,
            unattended_policy = excluded.unattended_policy,
            use_worktree = excluded.use_worktree,
            enabled = excluded.enabled,
            next_run_ms = excluded.next_run_ms,
            last_run_id = excluded.last_run_id,
            last_status = excluded.last_status",
        params![
            job.id,
            job.name,
            job.workspace_id,
            job.assistant_id,
            job.schedule_expr,
            job.prompt,
            job.mode.as_str(),
            job.unattended_policy.as_str(),
            i64::from(job.use_worktree),
            i64::from(job.enabled),
            job.next_run_ms,
            job.last_run_id,
            job.last_status,
        ],
    )
    .map_err(map_sqlite_err)?;
    Ok(())
}

/// Lightweight attachment hash and storage path reference without `extracted_text`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AttachmentRef {
    pub sha256: String,
    pub storage_rel_path: String,
}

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
        let id = Uuid::now_v7().to_string();
        let now = now_unix_ms();
        self.write(move |conn| {
            conn.execute(
                "INSERT INTO workspace_checkpoints (
                    id, thread_id, run_id, node_id, file_path, before_blake3, after_blake3, pre_image_blob, created_at_ms
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
                params![
                    id,
                    thread_id,
                    run_id,
                    node_id,
                    file_path,
                    before_blake3,
                    after_blake3,
                    pre_image_blob,
                    now
                ],
            )
            .map_err(map_sqlite_err)?;

            Ok(WorkspaceCheckpointRecord {
                id,
                thread_id,
                run_id,
                node_id,
                file_path,
                before_blake3,
                after_blake3,
                pre_image_blob,
                created_at_ms: now,
            })
        })
    }

    /// Fetches a single workspace checkpoint by ID.
    pub fn get_workspace_checkpoint(
        &self,
        checkpoint_id: &str,
    ) -> BistreResult<Option<WorkspaceCheckpointRecord>> {
        let conn = self.open_reader()?;
        crate::query_opt(
            &conn,
            "SELECT id, thread_id, run_id, node_id, file_path, before_blake3, after_blake3, pre_image_blob, created_at_ms
             FROM workspace_checkpoints WHERE id = ?1",
            [checkpoint_id],
            map_checkpoint_row,
        )
    }

    /// Lists only `sha256` and `storage_rel_path` for attachments in `thread_id`, skipping
    /// `extracted_text`.
    pub fn list_attachment_refs(&self, thread_id: &str) -> BistreResult<Vec<AttachmentRef>> {
        let conn = self.open_reader()?;
        crate::query_all(
            &conn,
            "SELECT sha256, storage_rel_path
             FROM attachments WHERE thread_id = ?1 ORDER BY created_at_ms ASC",
            [thread_id],
            |row| {
                Ok(AttachmentRef {
                    sha256: row.get(0)?,
                    storage_rel_path: row.get(1)?,
                })
            },
        )
    }

    /// Upserts a persistent cross-chat / workspace / assistant memory item.
    #[expect(
        clippy::too_many_arguments,
        reason = "Explicit memory_entries columns persisted atomically."
    )]
    pub fn upsert_memory_entry(
        &self,
        id: Option<String>,
        scope: String,
        scope_id: String,
        key: String,
        content: String,
        source_thread_id: Option<String>,
        pinned: bool,
    ) -> BistreResult<MemoryEntryRecord> {
        let entry_id = id
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| Uuid::now_v7().to_string());
        let now = now_unix_ms();
        let entry = MemoryEntryRecord {
            id: entry_id,
            scope,
            scope_id,
            key,
            content,
            source_thread_id,
            pinned,
            updated_at_ms: now,
        };
        self.write(move |conn| {
            upsert_memory_entry_on(
                conn,
                &entry,
                MemorySourceThreadConflict::OverwriteSourceThread,
            )?;
            Ok(entry)
        })
    }

    /// Lists persistent memory entries (optionally filtered by scope).
    pub fn list_memory_entries(&self, scope: Option<&str>) -> BistreResult<Vec<MemoryEntryRecord>> {
        let conn = self.open_reader()?;
        if let Some(sc) = scope {
            crate::query_all(
                &conn,
                "SELECT id, scope, scope_id, key, content, source_thread_id, pinned, updated_at_ms
                 FROM memory_entries WHERE scope = ?1 ORDER BY pinned DESC, updated_at_ms DESC",
                [sc],
                map_memory_row,
            )
        } else {
            crate::query_all(
                &conn,
                "SELECT id, scope, scope_id, key, content, source_thread_id, pinned, updated_at_ms
                 FROM memory_entries ORDER BY pinned DESC, updated_at_ms DESC",
                [],
                map_memory_row,
            )
        }
    }

    /// Deletes a memory entry by ID.
    pub fn delete_memory_entry(&self, entry_id: String) -> BistreResult<()> {
        self.write(move |conn| {
            conn.execute("DELETE FROM memory_entries WHERE id = ?1", [&entry_id])
                .map_err(map_sqlite_err)?;
            Ok(())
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
        last_status: String,
    ) -> BistreResult<()> {
        self.write(move |conn| {
            conn.execute(
                "UPDATE cron_jobs SET last_run_id = ?2, last_status = ?3 WHERE id = ?1",
                params![job_id, last_run_id, last_status],
            )
            .map_err(map_sqlite_err)?;
            Ok(())
        })
    }

    /// Lists all configured scheduled cron jobs.
    pub fn list_cron_jobs(&self) -> BistreResult<Vec<CronJobRecord>> {
        let conn = self.open_reader()?;
        crate::query_all(
            &conn,
            "SELECT id, name, workspace_id, assistant_id, schedule_expr, prompt, mode,
                    unattended_policy, use_worktree, enabled, next_run_ms, last_run_id, last_status
             FROM cron_jobs ORDER BY enabled DESC, next_run_ms ASC",
            [],
            map_cron_job_row,
        )
    }

    /// Deletes a scheduled cron job by ID.
    pub fn delete_cron_job(&self, job_id: String) -> BistreResult<()> {
        self.write(move |conn| {
            crate::thread_repo::exec_cached(
                conn,
                "DELETE FROM cron_jobs WHERE id = ?1",
                [&job_id],
            )?;
            Ok(())
        })
    }

    /// Counts currently enabled scheduled cron jobs (used by active-scoped daemon lifecycle).
    pub fn count_enabled_cron_jobs(&self) -> BistreResult<u32> {
        let conn = self.open_reader()?;
        let count: i64 = crate::query_one(
            &conn,
            "SELECT COUNT(*) FROM cron_jobs WHERE enabled != 0",
            [],
            |row| row.get(0),
        )?;
        Ok(u32::try_from(count).unwrap_or(0))
    }
}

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

fn map_memory_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<MemoryEntryRecord> {
    let pinned: i64 = row.get(6)?;
    Ok(MemoryEntryRecord {
        id: row.get(0)?,
        scope: row.get(1)?,
        scope_id: row.get(2)?,
        key: row.get(3)?,
        content: row.get(4)?,
        source_thread_id: row.get(5)?,
        pinned: pinned != 0,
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
        mode: ThreadMode::parse(&row.get::<_, String>(6)?),
        unattended_policy: UnattendedPolicy::parse(&row.get::<_, String>(7)?),
        use_worktree: row.get::<_, i64>(8)? != 0,
        enabled: row.get::<_, i64>(9)? != 0,
        next_run_ms: row.get(10)?,
        last_run_id: row.get(11)?,
        last_status: row.get(12)?,
    })
}

#[cfg(any(test, feature = "test-support"))]
impl StorageHandle {
    /// Seeds a legacy `attachments` table row directly via SQL for cross-crate storage tests.
    pub fn seed_legacy_attachment_for_test(
        &self,
        thread_id: &str,
        sha256: &str,
        storage_rel_path: &str,
        extracted_text: &str,
    ) -> BistreResult<()> {
        let id = Uuid::now_v7().to_string();
        let thread_id = thread_id.to_owned();
        let sha256 = sha256.to_owned();
        let storage_rel_path = storage_rel_path.to_owned();
        let extracted_text = extracted_text.to_owned();
        let byte_len = i64::try_from(extracted_text.len()).unwrap_or(i64::MAX);
        let now = now_unix_ms();
        self.write(move |conn| {
            conn.execute(
                "INSERT INTO attachments (
                    id, thread_id, node_id, kind, filename, mime_type, byte_len, sha256, storage_rel_path, extracted_text, created_at_ms
                 ) VALUES (?1, ?2, NULL, 'file', 'attachment.bin', 'application/octet-stream', ?3, ?4, ?5, ?6, ?7)",
                params![id, thread_id, byte_len, sha256, storage_rel_path, extracted_text, now],
            )
            .map_err(map_sqlite_err)?;
            Ok(())
        })
    }

    /// Reads full legacy `attachments` rows (`(count, total_bytes)`) via SQL for projection benchmarks.
    pub fn read_legacy_attachments_bytes_for_test(
        &self,
        thread_id: &str,
    ) -> BistreResult<(usize, usize)> {
        let conn = self.open_reader()?;
        let rows = crate::query_all(
            &conn,
            "SELECT id, thread_id, node_id, kind, filename, mime_type, byte_len, sha256, storage_rel_path, extracted_text, created_at_ms
             FROM attachments WHERE thread_id = ?1 ORDER BY created_at_ms ASC",
            [thread_id],
            |row| {
                Ok((
                    row.get::<_, String>(7)?,
                    row.get::<_, String>(8)?,
                    row.get::<_, String>(9)?,
                ))
            },
        )?;
        let total_bytes = rows
            .iter()
            .map(|(sha, rel, text)| sha.len() + rel.len() + text.len())
            .sum();
        Ok((rows.len(), total_bytes))
    }
}
