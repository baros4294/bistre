//! Schema v6 durable long-horizon harness persistence (`agent_runs`, `run_steps`, `steering_queue`,
//! `workspace_checkpoints`, `attachments`, `memory_entries`, `cron_jobs`, and `engine_events_log`).

use bistre_protocol::{
    AgentRunRecord, BistreError, BistreResult, CronJobRecord, CursorEventRecord, DiagnosticKey,
    EngineEvent, EventStreamCursor, MemoryEntryRecord, MemoryScopeKind, MoneyMicros, RunStatus,
    RunStepKind, RunStepRecord, ThreadMode, ToolRiskTier, UnattendedPolicy,
    WorkspaceCheckpointRecord,
};
use std::sync::Arc;
use std::sync::atomic::Ordering;

use rusqlite::{Connection, params};
use uuid::Uuid;

pub(crate) use crate::harness_recovery::map_agent_run_row;
use crate::{StorageHandle, now_unix_ms, thread_repo::exec_cached};

pub(crate) const MAX_RETAINED_EVENT_LOG_ROWS: i64 = 4096;

macro_rules! agent_run_select_sql {
    ($suffix:literal) => {
        concat!(
            "SELECT id, thread_id, parent_run_id, root_node_id, mode, status, step_index, max_steps, unattended_policy, worktree_path, retry_after_ms, last_heartbeat_ms, partial_text_buffer, partial_thinking_buffer, cost_micros, error_key, created_at_ms, updated_at_ms, spawn_depth, sub_run_id, worktree_owner, held_by, stop_reason, base_commit_sha, conflict_diff, profile_name FROM agent_runs",
            $suffix
        )
    };
}
pub(crate) use agent_run_select_sql;

macro_rules! active_run_status_sql {
    () => {
        concat!(
            "status IN (",
            bistre_protocol::active_run_status_sql_list!(),
            ")"
        )
    };
}
pub(crate) use active_run_status_sql;

macro_rules! daemon_keep_alive_run_status_sql {
    () => {
        concat!(
            "status IN (",
            bistre_protocol::daemon_keep_alive_run_status_sql_list!(),
            ")"
        )
    };
}
pub(crate) use daemon_keep_alive_run_status_sql;

pub(crate) const AGENT_RUN_BY_ID_SQL: &str = agent_run_select_sql!(" WHERE id = ?1");
pub(crate) const LIST_AGENT_RUNS_ALL_SQL: &str =
    agent_run_select_sql!(" ORDER BY updated_at_ms DESC LIMIT ?1");
pub(crate) const LIST_AGENT_RUNS_ACTIVE_SQL: &str = concat!(
    agent_run_select_sql!(" WHERE "),
    active_run_status_sql!(),
    " ORDER BY updated_at_ms DESC LIMIT ?1"
);
pub(crate) const LIST_AGENT_RUNS_BY_THREAD_SQL: &str =
    agent_run_select_sql!(" WHERE thread_id = ?1 ORDER BY updated_at_ms DESC LIMIT ?2");
pub(crate) const LIST_AGENT_RUNS_ACTIVE_BY_THREAD_SQL: &str = concat!(
    agent_run_select_sql!(" WHERE thread_id = ?1 AND "),
    active_run_status_sql!(),
    " ORDER BY updated_at_ms DESC LIMIT ?2"
);

pub use bistre_protocol::storage_dto::{
    AgentRunUpdate, CreateAgentRunParams, MAX_INLINE_STEP_OUTPUT_BYTES, spill_step_output,
};

impl StorageHandle {
    /// Creates and persists a new durable `agent_runs` row in SQLite WAL.
    pub fn create_agent_run(&self, input: CreateAgentRunParams) -> BistreResult<AgentRunRecord> {
        let now = now_unix_ms();
        let run = AgentRunRecord {
            id: Uuid::now_v7().to_string(),
            thread_id: input.thread_id,
            parent_run_id: input.parent_run_id,
            root_node_id: input.root_node_id,
            mode: input.mode,
            status: RunStatus::Running,
            step_index: 0,
            max_steps: input.max_steps.min(500),
            unattended_policy: input.unattended_policy,
            worktree_path: input.worktree_path,
            retry_after_ms: None,
            last_heartbeat_ms: now,
            partial_text_buffer: String::new(),
            partial_thinking_buffer: String::new(),
            cost_micros: MoneyMicros::ZERO,
            error_key: None,
            created_at_ms: now,
            updated_at_ms: now,
            spawn_depth: 0,
            sub_run_id: None,
            worktree_owner: None,
            held_by: None,
            stop_reason: None,
            base_commit_sha: None,
            conflict_diff: None,
            profile_name: None,
        };
        self.write(move |conn| {
            exec_cached(
                conn,
                "INSERT INTO agent_runs (id, thread_id, parent_run_id, root_node_id, mode, status, step_index, max_steps, unattended_policy, worktree_path, retry_after_ms, last_heartbeat_ms, partial_text_buffer, partial_thinking_buffer, cost_micros, error_key, created_at_ms, updated_at_ms) VALUES (?1, ?2, ?3, ?4, ?5, ?6, 0, ?7, ?8, ?9, NULL, ?10, '', '', 0, NULL, ?10, ?10)",
                params![run.id, run.thread_id, run.parent_run_id, run.root_node_id, run.mode.as_str(), RunStatus::Running.as_str(), i64::from(run.max_steps), run.unattended_policy.as_str(), run.worktree_path, now],
            )?;
            Ok(run)
        })
    }

    /// Non-blocking FIFO group-commit chunk writer for SSE streaming checkpoints (`Schema v15`).
    /// Returns `Ok(true)` if accepted into the writer queue.
    pub fn append_agent_run_chunks_queued(
        &self,
        batch: Vec<crate::wal_maintenance::StagedChunkWrite>,
    ) -> BistreResult<bool> {
        if batch.is_empty() {
            return Ok(true);
        }
        self.try_write_queued("agent_run_chunks", move |c| {
            crate::wal_maintenance::write_staged_chunks(c, &batch, now_unix_ms())
        })
    }

    /// Blocking group-commit flush for final streaming chunks before step completion.
    pub fn append_agent_run_chunks(
        &self,
        batch: Vec<crate::wal_maintenance::StagedChunkWrite>,
    ) -> BistreResult<()> {
        if batch.is_empty() {
            return Ok(());
        }
        self.write(move |c| crate::wal_maintenance::write_staged_chunks(c, &batch, now_unix_ms()))
    }

    pub fn update_agent_run(
        &self,
        run_id: String,
        patch: AgentRunUpdate,
    ) -> BistreResult<AgentRunRecord> {
        let now = now_unix_ms();
        self.write_tx(move |tx| {
            let existing = load_agent_run(tx, &run_id)?
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            apply_validated_agent_run_update(tx, existing, patch, now)
        })
    }

    /// Validates and persists `patch` in one `write_tx` unless `run_id` is missing or already in a
    /// terminal [`RunStatus`], returning `Ok(None)` without modifying SQLite in that case.
    pub fn update_non_terminal_agent_run(
        &self,
        run_id: String,
        patch: AgentRunUpdate,
    ) -> BistreResult<Option<AgentRunRecord>> {
        let now = now_unix_ms();
        self.write_tx(move |tx| {
            let Some(existing) = load_agent_run(tx, &run_id)? else {
                return Ok(None);
            };
            if existing.status.is_terminal() {
                return Ok(None);
            }
            apply_validated_agent_run_update(tx, existing, patch, now).map(Some)
        })
    }

    /// Fetches a single durable run record by ID, hydrating any streamed WAL chunks.
    pub fn get_agent_run(&self, run_id: &str) -> BistreResult<Option<AgentRunRecord>> {
        crate::node_lookup::with_deferred_snapshot(self, "get_agent_run", |snap| {
            let mut run = load_agent_run(&snap, run_id)?;
            if let Some(ref mut rec) = run {
                crate::harness_recovery::hydrate_runs_chunks_batch(
                    &snap,
                    std::slice::from_mut(rec),
                )?;
            }
            Ok(run)
        })
    }

    /// Lists recent durable agent runs (optionally filtered to active/recoverable statuses),
    /// consistently hydrating any streamed `agent_run_chunks`.
    pub fn list_agent_runs(
        &self,
        thread_id: Option<&str>,
        only_active: bool,
        limit: u32,
    ) -> BistreResult<Vec<AgentRunRecord>> {
        let capped = i64::from(limit.clamp(1, 200));
        crate::node_lookup::with_deferred_snapshot(self, "list_agent_runs", |snap| {
            let mut runs = match (thread_id, only_active) {
                (Some(tid), true) => crate::query_all(
                    &snap,
                    LIST_AGENT_RUNS_ACTIVE_BY_THREAD_SQL,
                    params![tid, capped],
                    map_agent_run_row,
                )?,
                (Some(tid), false) => crate::query_all(
                    &snap,
                    LIST_AGENT_RUNS_BY_THREAD_SQL,
                    params![tid, capped],
                    map_agent_run_row,
                )?,
                (None, true) => crate::query_all(
                    &snap,
                    LIST_AGENT_RUNS_ACTIVE_SQL,
                    [capped],
                    map_agent_run_row,
                )?,
                (None, false) => {
                    crate::query_all(&snap, LIST_AGENT_RUNS_ALL_SQL, [capped], map_agent_run_row)?
                }
            };
            crate::harness_recovery::hydrate_runs_chunks_batch(&snap, &mut runs)?;
            Ok(runs)
        })
    }

    /// Marks `running` runs and expired `backoff_wait` runs as `sleep_paused` prior to OS suspend/timeout,
    /// preserving active `backoff_wait` cooldown windows (`retry_after_ms > now`).
    pub fn mark_active_runs_sleep_paused(&self) -> BistreResult<u32> {
        let sql = "UPDATE agent_runs SET status = 'sleep_paused', last_heartbeat_ms = ?1, updated_at_ms = ?1 WHERE status = 'running' OR (status = 'backoff_wait' AND (retry_after_ms IS NULL OR retry_after_ms <= ?1))";
        Ok(u32::try_from(self.write_exec(sql, [now_unix_ms()])?).unwrap_or(u32::MAX))
    }

    /// Records a journaled execution step with deterministic idempotency key.
    #[expect(
        clippy::too_many_arguments,
        reason = "Explicit step journal columns mapped cleanly into run_steps table."
    )]
    pub fn record_run_step(
        &self,
        run_id: String,
        step_index: u32,
        kind: RunStepKind,
        tool_name: String,
        risk_tier: ToolRiskTier,
        idempotency_key: String,
        status: String,
        input_json: String,
        output_json: String,
        duration_ms: i64,
        completed_at_ms: Option<i64>,
    ) -> BistreResult<RunStepRecord> {
        let (output_json, overflow) = spill_step_output(output_json);
        let rec = RunStepRecord {
            id: Uuid::now_v7().to_string(),
            run_id,
            step_index,
            kind,
            tool_name,
            risk_tier,
            idempotency_key,
            status,
            input_json,
            output_json,
            duration_ms,
            created_at_ms: now_unix_ms(),
            completed_at_ms,
        };
        self.write(move |conn| {
            crate::tool_commit::insert_run_step_on(conn, &rec, overflow.as_deref())?;
            Ok(rec)
        })
    }

    /// Updates a `run_steps` row once a tool or LLM step settles.
    pub fn complete_run_step(
        &self,
        id: String,
        status: String,
        out: String,
        dur: i64,
    ) -> BistreResult<()> {
        let now = now_unix_ms();
        self.write(move |c| {
            crate::tool_commit::complete_run_step_on(c, &id, &status, out, dur, now)
        })
    }

    /// Lists all steps for an `agent_runs` execution in order.
    pub fn list_run_steps(&self, run_id: &str) -> BistreResult<Vec<RunStepRecord>> {
        let sql = "SELECT id, run_id, step_index, kind, tool_name, risk_tier, idempotency_key, status, input_json, output_json, duration_ms, created_at_ms, completed_at_ms FROM run_steps WHERE run_id = ?1 ORDER BY step_index ASC, created_at_ms ASC";
        crate::query_all(&*self.open_reader()?, sql, [run_id], map_run_step_row)
    }

    /// Appends an `EngineEvent` into the bounded monotonic `engine_events_log` table and returns its cursor.
    pub fn append_engine_event_log(
        &self,
        thread_id: Option<String>,
        event: &EngineEvent,
    ) -> BistreResult<u64> {
        // The disk log keeps ids and states only; full frames live only in the bounded RAM ring.
        let event_json = crate::tool_commit::serialize_stripped_event(event)?;
        let (full, ring_tid, now) = (event.clone(), thread_id.clone(), now_unix_ms());
        let shared = Arc::clone(&self.shared);
        self.write(move |conn| {
            let cur = crate::run_tx(conn, |tx| {
                crate::tool_commit::append_event_log_on(tx, thread_id.as_deref(), &event_json, now)
            })?;
            crate::tool_commit::publish_cursor_event(
                &shared.latest_cursor,
                &shared.event_ring,
                cur,
                ring_tid,
                &full,
                now,
            );
            Ok(cur)
        })
    }

    /// Replays persisted engine events strictly newer than `after_cursor` (`resume_after_cursor`).
    /// Corrupt JSON rows are logged and skipped while continuing to scan so replay never stalls.
    pub fn read_engine_events_after(
        &self,
        after_cursor: u64,
        limit: u32,
    ) -> BistreResult<Vec<CursorEventRecord>> {
        let conn = self.open_reader()?;
        let capped = usize::try_from(limit.clamp(1, 500)).unwrap_or(500);
        let batch_size = i64::try_from(capped).unwrap_or(500);
        let mut scan_after = i64::try_from(after_cursor).unwrap_or(i64::MAX);
        let mut out = Vec::with_capacity(capped);
        while out.len() < capped {
            let rows: Vec<(i64, Option<String>, String, i64)> = crate::query_all(
                &conn,
                "SELECT cursor, thread_id, event_json, created_at_ms FROM engine_events_log WHERE cursor > ?1 ORDER BY cursor ASC LIMIT ?2",
                params![scan_after, batch_size],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )?;
            let scanned = rows.len();
            for (raw_cur, thread_id, event_json, created_at_ms) in rows {
                scan_after = raw_cur;
                match CursorEventRecord::parse_event_kind(&event_json) {
                    Ok(Some(kind)) if EngineEvent::is_known_kind(&kind) => {
                        match serde_json::value::RawValue::from_string(event_json) {
                            Ok(event) => {
                                let cursor = u64::try_from(raw_cur).unwrap_or(0);
                                out.push(CursorEventRecord {
                                    cursor,
                                    thread_id,
                                    event,
                                    created_at_ms,
                                });
                                if out.len() >= capped {
                                    break;
                                }
                            }
                            Err(err) => {
                                tracing::warn!(cursor = raw_cur, error = %err, "skip corrupt row");
                            }
                        }
                    }
                    Ok(Some(_)) => {
                        tracing::debug!(cursor = raw_cur, "skip unknown engine_events_log row");
                    }
                    Ok(None) => {
                        tracing::warn!(cursor = raw_cur, "skip event row missing kind tag");
                    }
                    Err(err) => tracing::warn!(cursor = raw_cur, error = %err, "skip corrupt row"),
                }
            }
            if scanned < capped {
                break;
            }
        }
        Ok(out)
    }

    /// Returns the latest persisted event cursor paired with the active `storage_epoch`.
    /// Uses a lock-free seqlock over `restore_seq` so readers never observe a torn
    /// `(storage_epoch, latest_cursor)` pair across a concurrent `commit_staged_restore`.
    pub fn latest_event_cursor(&self) -> BistreResult<EventStreamCursor> {
        loop {
            let seq1 = self.shared.restore_seq.load(Ordering::Acquire);
            if seq1 & 1 != 0 {
                std::hint::spin_loop();
                continue;
            }
            let epoch = self.shared.storage_epoch.load(Ordering::Acquire);
            let cursor = self.shared.latest_cursor.load(Ordering::Acquire);
            std::sync::atomic::fence(Ordering::Acquire);
            let seq2 = self.shared.restore_seq.load(Ordering::Acquire);
            if seq1 == seq2 {
                return Ok(EventStreamCursor::new(epoch, cursor));
            }
            std::hint::spin_loop();
        }
    }
}

fn apply_validated_agent_run_update(
    tx: &rusqlite::Transaction<'_>,
    existing: AgentRunRecord,
    patch: AgentRunUpdate,
    now: i64,
) -> BistreResult<AgentRunRecord> {
    if let Some(target) = patch.status {
        bistre_protocol::run_machine::transitions::validate_run_status_transition(
            &existing.id,
            existing.status,
            target,
        )
        .map_err(|err| {
            tracing::warn!(
                run_id = %err.run_id,
                from = err.from.as_str(),
                to = err.to.as_str(),
                "rejected illegal agent run status transition"
            );
            BistreError::from(err)
        })?;
    }
    let clear_chunks = patch.partial_text_buffer.as_deref() == Some("")
        || patch.status.is_some_and(RunStatus::is_terminal);
    let touch_buffers =
        patch.partial_text_buffer.is_some() || patch.partial_thinking_buffer.is_some();
    let updated = crate::harness_recovery::apply_agent_run_patch(existing, patch, now);
    crate::harness_recovery::write_agent_run_update(tx, &updated, touch_buffers, clear_chunks)?;
    Ok(updated)
}

fn load_agent_run(conn: &Connection, id: &str) -> BistreResult<Option<AgentRunRecord>> {
    crate::query_opt(conn, AGENT_RUN_BY_ID_SQL, [id], map_agent_run_row)
}

fn map_run_step_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<RunStepRecord> {
    Ok(RunStepRecord {
        id: row.get(0)?,
        run_id: row.get(1)?,
        step_index: u32::try_from(row.get::<_, i64>(2)?).unwrap_or(0),
        kind: RunStepKind::parse(&row.get::<_, String>(3)?),
        tool_name: row.get(4)?,
        risk_tier: ToolRiskTier::from_u8(u8::try_from(row.get::<_, i64>(5)?).unwrap_or(3)),
        idempotency_key: row.get(6)?,
        status: row.get(7)?,
        input_json: row.get(8)?,
        output_json: row.get(9)?,
        duration_ms: row.get(10)?,
        created_at_ms: row.get(11)?,
        completed_at_ms: row.get(12)?,
    })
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

pub(crate) fn map_memory_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<MemoryEntryRecord> {
    Ok(MemoryEntryRecord {
        id: row.get(0)?,
        scope: MemoryScopeKind::parse(&row.get::<_, String>(1)?),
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
        mode: ThreadMode::parse(&row.get::<_, String>(6)?),
        unattended_policy: UnattendedPolicy::parse(&row.get::<_, String>(7)?),
        use_worktree: row.get::<_, i64>(8)? != 0,
        enabled: row.get::<_, i64>(9)? != 0,
        next_run_ms: row.get(10)?,
        last_run_id: row.get(11)?,
        last_status: row.get(12)?,
    })
}

#[path = "harness_records.rs"]
mod records;

pub use records::{AttachmentRef, DurableWorkCounts};
pub(crate) use records::{MemorySourceThreadConflict, upsert_cron_job_on, upsert_memory_entry_on};

#[cfg(test)]
#[path = "tests/harness_tests.rs"]
mod spill_tests;
