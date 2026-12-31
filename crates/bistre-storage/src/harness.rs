//! Schema v6 durable long-horizon harness persistence (`agent_runs`, `run_steps`, `steering_queue`,
//! `workspace_checkpoints`, `attachments`, `memory_entries`, `cron_jobs`, and `engine_events_log`).

use bistre_protocol::{
    AgentRunRecord, BistreError, BistreResult, DiagnosticKey, MoneyMicros, RunStatus,
};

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
    /// Returns `Ok(None)` when accepted into the writer queue, or `Ok(Some(batch))` when the
    /// queue is full so the caller can restage without cloning on the happy path.
    pub fn append_agent_run_chunks_queued(
        &self,
        mut batch: Vec<crate::wal_maintenance::StagedChunkWrite>,
    ) -> BistreResult<Option<Vec<crate::wal_maintenance::StagedChunkWrite>>> {
        if batch.is_empty() {
            return Ok(None);
        }
        let accepted = self.try_write_queued_with("agent_run_chunks", || {
            let chunks = std::mem::take(&mut batch);
            move |c| crate::wal_maintenance::write_staged_chunks(c, &chunks, now_unix_ms())
        })?;
        Ok((!accepted).then_some(batch))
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

#[path = "harness_events.rs"]
mod events;
pub(crate) use events::load_incomplete_tool_steps_batch;

#[path = "harness_records.rs"]
mod records;

pub use records::{AttachmentRef, DurableWorkCounts};
pub(crate) use records::{
    MemorySourceThreadConflict, map_memory_row, upsert_cron_job_on, upsert_memory_entry_on,
};

#[cfg(test)]
use bistre_protocol::{CursorEventRecord, EngineEvent, RunStepKind, ToolRiskTier};
#[cfg(test)]
use std::sync::Arc;
#[cfg(test)]
use std::sync::atomic::Ordering;

#[cfg(test)]
#[path = "tests/harness_tests.rs"]
mod spill_tests;
