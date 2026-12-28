//! Batched crash recovery and batched chunk hydration for durable agent runs.
//!
//! - `recover_interrupted_runs_atomic`: collapses boot recovery of unfinished runs, in-flight
//!   `NonIdempotent` and `ReplaySafe` tool steps, `engine_events_log` entries, and orphaned
//!   `"started"` cron jobs into ONE `BEGIN IMMEDIATE` transaction (200 runs in `<= 15 ms`).
//! - `hydrate_runs_chunks_batch`: hydrates `agent_run_chunks` across a slice of runs in one
//!   batched query so `list_agent_runs` matches `get_agent_run`.

use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::sync::atomic::Ordering;

pub use bistre_protocol::storage_dto::InterruptedRecoveryBatch;
pub(crate) use bistre_protocol::storage_dto::{EventReplayRing, apply_agent_run_patch};
use bistre_protocol::{
    AgentRunRecord, BistreError, BistreResult, CursorEventRecord, DiagnosticKey, EngineEvent,
    MoneyMicros, RunStatus, ThreadMode, UnattendedPolicy,
};
use rusqlite::params;
use serde::Serialize;

use crate::harness::{active_run_status_sql, agent_run_select_sql};
use crate::thread_repo::exec_cached;
use crate::{StorageHandle, now_unix_ms};

const LIST_ACTIVE_AGENT_RUNS_SQL: &str = concat!(
    agent_run_select_sql!(" WHERE "),
    active_run_status_sql!(),
    " ORDER BY updated_at_ms DESC"
);
const FAIL_ACTIVE_AGENT_RUNS_SQL: &str = concat!(
    "UPDATE agent_runs SET status = CASE WHEN worktree_owner = 'subagent' THEN 'interrupted' ELSE 'failed' END, stop_reason = CASE WHEN worktree_owner = 'subagent' THEN 'daemon_restart' ELSE stop_reason END, error_key = ?1, last_heartbeat_ms = ?2, updated_at_ms = ?2 WHERE ",
    active_run_status_sql!()
);
const LIST_RUNNING_TOOL_STEPS_SQL: &str =
    "SELECT id, tool_name FROM run_steps WHERE kind = 'tool_call' AND status = 'running'";
const HAS_INTERRUPTED_RECOVERY_WORK_SQL: &str = concat!(
    "SELECT EXISTS(SELECT 1 FROM agent_runs WHERE ",
    active_run_status_sql!(),
    ") OR EXISTS(SELECT 1 FROM run_steps WHERE kind = 'tool_call' AND status = 'running') OR EXISTS(SELECT 1 FROM tool_execution_intents WHERE state IN ('pending', 'executing')) OR EXISTS(SELECT 1 FROM cron_jobs WHERE last_status IN ('started', 'triggered'))"
);

pub(crate) fn write_agent_run_update(
    tx: &rusqlite::Transaction<'_>,
    updated: &AgentRunRecord,
    touch_buffers: bool,
    clear_chunks: bool,
) -> BistreResult<()> {
    exec_cached(
        tx,
        "UPDATE agent_runs SET status = ?1, step_index = ?2, retry_after_ms = ?3, last_heartbeat_ms = ?4, partial_text_buffer = CASE WHEN ?18 != 0 THEN ?5 ELSE partial_text_buffer END, partial_thinking_buffer = CASE WHEN ?18 != 0 THEN ?6 ELSE partial_thinking_buffer END, cost_micros = ?7, error_key = ?8, worktree_path = ?9, updated_at_ms = ?4, spawn_depth = ?10, sub_run_id = ?11, worktree_owner = ?12, held_by = ?13, stop_reason = ?14, base_commit_sha = ?15, conflict_diff = ?16, profile_name = ?17 WHERE id = ?19",
        params![
            updated.status.as_str(),
            i64::from(updated.step_index),
            updated.retry_after_ms,
            updated.updated_at_ms,
            &updated.partial_text_buffer,
            &updated.partial_thinking_buffer,
            updated.cost_micros.as_micros(),
            &updated.error_key,
            &updated.worktree_path,
            i64::from(updated.spawn_depth),
            &updated.sub_run_id,
            &updated.worktree_owner,
            &updated.held_by,
            &updated.stop_reason,
            &updated.base_commit_sha,
            &updated.conflict_diff,
            &updated.profile_name,
            i64::from(touch_buffers),
            &updated.id
        ],
    )?;
    if clear_chunks {
        let sql = "DELETE FROM agent_run_chunks WHERE run_id = ?1";
        exec_cached(tx, sql, [&updated.id])?;
    }
    Ok(())
}

/// Returns `true` strictly for variants whose payload is NOT cleared by `EngineEvent::without_content()`.
fn is_unstripped_audit_kind(kind: &str) -> bool {
    matches!(
        kind,
        "run_started"
            | "run_finished"
            | "steering_queue_changed"
            | "power_status_changed"
            | "draft_saved"
            | "diagnostic_raised"
            | "live_voice_state"
            | "update_download_progress"
    )
}

impl StorageHandle {
    /// Atomically recovers every unfinished agent run, stuck `ToolCall` step (`NonIdempotent`
    /// and `ReplaySafe`), and orphaned `"started"` cron job inside a single `BEGIN IMMEDIATE`
    /// SQLite transaction.
    pub fn recover_interrupted_runs_atomic(
        &self,
        replay_safe_tools: &[&str],
    ) -> BistreResult<InterruptedRecoveryBatch> {
        let has_work: bool = crate::query_one(
            &*self.open_reader()?,
            HAS_INTERRUPTED_RECOVERY_WORK_SQL,
            [],
            |row| row.get(0),
        )?;
        if !has_work {
            return Ok(InterruptedRecoveryBatch {
                recovered_runs: Vec::new(),
                interrupted_non_idempotent_steps: 0,
                interrupted_replay_safe_steps: 0,
                recovered_cron_jobs: 0,
                indeterminate_tool_intents: 0,
                replayable_tool_intents: Vec::new(),
            });
        }
        let safe_set: HashSet<String> = replay_safe_tools.iter().map(|&s| s.to_owned()).collect();
        let now = now_unix_ms();
        let shared = Arc::clone(&self.shared);

        self.write(move |conn| {
            let (batch, logged_events) = crate::run_tx(conn, |tx| {
                let mut runs = crate::query_all(
                    tx,
                    LIST_ACTIVE_AGENT_RUNS_SQL,
                    [],
                    map_agent_run_row,
                )?;
                let (non_idempotent_steps, replay_safe_steps) =
                    interrupt_running_tool_steps(tx, &safe_set)?;
                let mut logged_events = Vec::new();

                if !runs.is_empty() {
                    hydrate_runs_chunks_batch(tx, &mut runs)?;
                    exec_cached(
                        tx,
                        FAIL_ACTIVE_AGENT_RUNS_SQL,
                        params![DiagnosticKey::RunInterrupted.as_key(), now],
                    )?;
                    let err_key = DiagnosticKey::RunInterrupted.as_key().to_owned();
                    for run in &mut runs {
                        if run.worktree_owner.as_deref() == Some("subagent") {
                            run.status = RunStatus::Interrupted;
                            run.stop_reason = Some("daemon_restart".to_owned());
                        } else {
                            run.status = RunStatus::Failed;
                        }
                        run.error_key = Some(err_key.clone());
                        run.last_heartbeat_ms = now;
                        run.updated_at_ms = now;
                    }
                    logged_events = append_recovery_event_logs(tx, &runs, now)?;
                }

                let (indeterminate_tool_intents, replayable_tool_intents) =
                    crate::tool_intents::recover_tool_intents_in_tx(tx, now)?;

                let cron_sql = "UPDATE cron_jobs SET last_status = 'interrupted' WHERE last_status IN ('started', 'triggered')";
                let recovered_cron = exec_cached(tx, cron_sql, [])?;

                Ok((
                    InterruptedRecoveryBatch {
                        recovered_runs: runs,
                        interrupted_non_idempotent_steps: non_idempotent_steps,
                        interrupted_replay_safe_steps: replay_safe_steps,
                        recovered_cron_jobs: u32::try_from(recovered_cron).unwrap_or(u32::MAX),
                        indeterminate_tool_intents,
                        replayable_tool_intents,
                    },
                    logged_events,
                ))
            })?;
            for rec in logged_events {
                shared.latest_cursor.fetch_max(rec.cursor, Ordering::Release);
                shared.event_ring.push(rec);
            }
            Ok(batch)
        })
    }

    /// Serves full unstripped live events from the bounded in-memory ring buffer when
    /// `after_cursor` is covered, or returns `None` on ring miss so async callers can offload
    /// [`Self::replay_persisted_events_after`] to a blocking worker.
    #[must_use]
    pub fn try_replay_live_events_from_ring(
        &self,
        after_cursor: u64,
        limit: u32,
    ) -> Option<Vec<CursorEventRecord>> {
        self.shared.event_ring.read_after(
            after_cursor,
            usize::try_from(limit.clamp(1, 500)).unwrap_or(500),
        )
    }

    /// Synchronous SQLite fallback for [`Self::replay_live_events_after`] when the in-memory
    /// ring misses (e.g., after daemon restart). Omits stripped content-bearing events and
    /// emits a single `events_resync_required` signal so callers reload authoritative state.
    pub fn replay_persisted_events_after(
        &self,
        after_cursor: u64,
        limit: u32,
    ) -> BistreResult<Vec<CursorEventRecord>> {
        let persisted = self.read_engine_events_after(after_cursor, limit)?;
        let mut out = Vec::with_capacity(persisted.len());
        let mut skipped_max = 0_u64;
        for rec in persisted {
            if rec
                .event_kind()
                .is_some_and(|kind| is_unstripped_audit_kind(&kind))
            {
                out.push(rec);
            } else {
                skipped_max = skipped_max.max(rec.cursor);
            }
        }
        if skipped_max > 0 {
            let resync = EngineEvent::DiagnosticRaised {
                key: DiagnosticKey::RunInterrupted,
                detail_code: Some("events_resync_required".to_owned()),
            };
            out.push(CursorEventRecord::from_event(
                skipped_max,
                None,
                &resync,
                now_unix_ms(),
            )?);
        }
        Ok(out)
    }

    /// Replays live events strictly newer than `after_cursor` without ever emitting
    /// content-stripped audit records as live state transitions.
    ///
    /// Serves full events from the bounded in-memory ring buffer whenever `after_cursor` is
    /// covered; on SQLite fallback (e.g., after daemon restart), omits stripped content-bearing
    /// events and emits a single `events_resync_required` signal so callers reload authoritative state.
    pub fn replay_live_events_after(
        &self,
        after_cursor: u64,
        limit: u32,
    ) -> BistreResult<Vec<CursorEventRecord>> {
        self.try_replay_live_events_from_ring(after_cursor, limit)
            .map_or_else(
                || self.replay_persisted_events_after(after_cursor, limit),
                Ok,
            )
    }
}

pub(crate) fn map_agent_run_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<AgentRunRecord> {
    Ok(AgentRunRecord {
        id: row.get(0)?,
        thread_id: row.get(1)?,
        parent_run_id: row.get(2)?,
        root_node_id: row.get(3)?,
        mode: crate::query_util::parse_sql_enum(
            4,
            &row.get::<_, String>(4)?,
            ThreadMode::try_parse,
            "thread_mode",
        )?,
        status: crate::query_util::parse_sql_enum(
            5,
            &row.get::<_, String>(5)?,
            RunStatus::try_parse,
            "run_status",
        )?,
        step_index: u32::try_from(row.get::<_, i64>(6)?).unwrap_or(0),
        max_steps: u32::try_from(row.get::<_, i64>(7)?).unwrap_or(40),
        unattended_policy: UnattendedPolicy::parse(&row.get::<_, String>(8)?),
        worktree_path: row.get(9)?,
        retry_after_ms: row.get(10)?,
        last_heartbeat_ms: row.get(11)?,
        partial_text_buffer: row.get(12)?,
        partial_thinking_buffer: row.get(13)?,
        cost_micros: MoneyMicros::from_micros(row.get::<_, i64>(14)?),
        error_key: row.get(15)?,
        created_at_ms: row.get(16)?,
        updated_at_ms: row.get(17)?,
        spawn_depth: u32::try_from(row.get::<_, i64>(18).unwrap_or(0)).unwrap_or(0),
        sub_run_id: row.get(19)?,
        worktree_owner: row.get(20)?,
        held_by: row.get(21)?,
        stop_reason: row.get(22)?,
        base_commit_sha: row.get(23)?,
        conflict_diff: row.get(24)?,
        profile_name: row.get(25)?,
    })
}

#[derive(Serialize)]
struct InterruptedToolStepDetail<'a> {
    interrupted_by_restart: bool,
    replay_policy: &'a str,
    tool: &'a str,
}

fn interrupt_running_tool_steps(
    tx: &rusqlite::Transaction<'_>,
    replay_safe: &HashSet<String>,
) -> BistreResult<(u32, u32)> {
    let running_steps: Vec<(String, String)> =
        crate::query_all(tx, LIST_RUNNING_TOOL_STEPS_SQL, [], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })?;
    let (mut non_idempotent, mut replay_safe_count) = (0_u32, 0_u32);
    for (step_id, tool_name) in running_steps {
        let policy = if !tool_name.is_empty() && replay_safe.contains(&tool_name) {
            replay_safe_count = replay_safe_count.saturating_add(1);
            "replay_safe_interrupted"
        } else {
            non_idempotent = non_idempotent.saturating_add(1);
            "non_idempotent_not_replayed"
        };
        let detail = serde_json::to_string(&InterruptedToolStepDetail {
            interrupted_by_restart: true,
            replay_policy: policy,
            tool: &tool_name,
        })
        .map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InternalError, "serialize_interrupted_step")
        })?;
        exec_cached(
            tx,
            "UPDATE run_steps SET status = 'interrupted', output_json = ?2, result_overflow = NULL, duration_ms = 0 WHERE id = ?1",
            params![step_id, detail],
        )?;
    }
    Ok((non_idempotent, replay_safe_count))
}

fn append_recovery_event_logs(
    tx: &rusqlite::Transaction<'_>,
    runs: &[AgentRunRecord],
    now: i64,
) -> BistreResult<Vec<CursorEventRecord>> {
    runs.iter()
        .map(|run| {
            let full_event = EngineEvent::RunStateChanged { run: run.clone() };
            let event_json = crate::tool_commit::serialize_stripped_event(&full_event)?;
            let cursor = crate::tool_commit::append_event_log_on(
                tx,
                Some(&run.thread_id),
                &event_json,
                now,
            )?;
            CursorEventRecord::from_event(cursor, Some(run.thread_id.clone()), &full_event, now)
        })
        .collect()
}

/// Hydrates `agent_run_chunks` for every run in `runs` in batched queries.
pub(crate) fn hydrate_runs_chunks_batch(
    conn: &rusqlite::Connection,
    runs: &mut [AgentRunRecord],
) -> BistreResult<()> {
    if runs.is_empty() {
        return Ok(());
    }
    let ids: Vec<String> = runs.iter().map(|r| r.id.clone()).collect();
    let by_id: HashMap<&str, usize> = ids
        .iter()
        .enumerate()
        .map(|(i, id)| (id.as_str(), i))
        .collect();
    // Chunk IN-clauses to 64 IDs per query to stay strictly below SQLite parameter limits.
    for chunk_ids in ids.chunks(64) {
        let placeholders = vec!["?"; chunk_ids.len()].join(", ");
        let sql = format!(
            "SELECT run_id, kind, chunk FROM agent_run_chunks WHERE run_id IN ({placeholders}) ORDER BY run_id ASC, kind ASC, seq ASC"
        );
        let rows: Vec<(String, String, String)> = crate::query_all(
            conn,
            &sql,
            rusqlite::params_from_iter(chunk_ids.iter()),
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )?;
        for (run_id, kind, payload) in rows {
            if let Some(&idx) = by_id.get(run_id.as_str())
                && let Some(run) = runs.get_mut(idx)
            {
                if kind == "thinking" {
                    run.partial_thinking_buffer.push_str(&payload);
                } else {
                    run.partial_text_buffer.push_str(&payload);
                }
            }
        }
    }
    Ok(())
}
