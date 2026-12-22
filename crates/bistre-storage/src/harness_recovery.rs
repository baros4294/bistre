//! Batched crash recovery and batched chunk hydration for durable agent runs.
//!
//! - `recover_interrupted_runs_atomic`: collapses boot recovery of unfinished runs, in-flight
//!   `NonIdempotent` and `ReplaySafe` tool steps, `engine_events_log` entries, and orphaned
//!   `"started"` cron jobs into ONE `BEGIN IMMEDIATE` transaction (200 runs in `<= 15 ms`).
//! - `hydrate_runs_chunks_batch`: hydrates `agent_run_chunks` across a slice of runs in one
//!   batched query (`A-123`) so `list_agent_runs` matches `get_agent_run`.

use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::Mutex;
use std::sync::atomic::Ordering;

use bistre_protocol::{
    AgentRunRecord, BistreResult, CursorEventRecord, DiagnosticKey, EngineEvent, MoneyMicros,
    RunStatus, ThreadMode, UnattendedPolicy, lock_or_recover,
};
use rusqlite::params;

use crate::durability::map_sqlite_err;
use crate::harness::{AgentRunUpdate, MAX_RETAINED_EVENT_LOG_ROWS};
use crate::{StorageHandle, ToolExecutionIntent, now_unix_ms};

/// Reads the highest persisted `engine_events_log.cursor` once during `StorageHandle::open`.
pub(crate) fn seed_latest_cursor(conn: &rusqlite::Connection) -> BistreResult<u64> {
    let raw: i64 = conn
        .query_row(
            "SELECT COALESCE(MAX(cursor), 0) FROM engine_events_log",
            [],
            |row| row.get(0),
        )
        .map_err(map_sqlite_err)?;
    Ok(u64::try_from(raw).unwrap_or(0))
}

pub(crate) fn apply_agent_run_patch(
    existing: AgentRunRecord,
    patch: AgentRunUpdate,
    now: i64,
) -> AgentRunRecord {
    AgentRunRecord {
        status: patch.status.unwrap_or(existing.status),
        step_index: patch.step_index.unwrap_or(existing.step_index),
        worktree_path: patch.worktree_path.unwrap_or(existing.worktree_path),
        retry_after_ms: patch.retry_after_ms.unwrap_or(existing.retry_after_ms),
        last_heartbeat_ms: now,
        partial_text_buffer: patch
            .partial_text_buffer
            .unwrap_or(existing.partial_text_buffer),
        partial_thinking_buffer: patch
            .partial_thinking_buffer
            .unwrap_or(existing.partial_thinking_buffer),
        cost_micros: patch.cost_micros.unwrap_or(existing.cost_micros),
        error_key: patch.error_key.unwrap_or(existing.error_key),
        updated_at_ms: now,
        spawn_depth: patch.spawn_depth.unwrap_or(existing.spawn_depth),
        sub_run_id: patch.sub_run_id.unwrap_or(existing.sub_run_id),
        worktree_owner: patch.worktree_owner.unwrap_or(existing.worktree_owner),
        held_by: patch.held_by.unwrap_or(existing.held_by),
        stop_reason: patch.stop_reason.unwrap_or(existing.stop_reason),
        base_commit_sha: patch.base_commit_sha.unwrap_or(existing.base_commit_sha),
        conflict_diff: patch.conflict_diff.unwrap_or(existing.conflict_diff),
        profile_name: patch.profile_name.unwrap_or(existing.profile_name),
        ..existing
    }
}

pub(crate) fn write_agent_run_update(
    tx: &rusqlite::Transaction<'_>,
    updated: &AgentRunRecord,
    touch_buffers: bool,
    clear_chunks: bool,
) -> BistreResult<()> {
    if touch_buffers {
        tx.execute(
            "UPDATE agent_runs SET status = ?1, step_index = ?2, retry_after_ms = ?3, last_heartbeat_ms = ?4, partial_text_buffer = ?5, partial_thinking_buffer = ?6, cost_micros = ?7, error_key = ?8, worktree_path = ?9, updated_at_ms = ?4, spawn_depth = ?10, sub_run_id = ?11, worktree_owner = ?12, held_by = ?13, stop_reason = ?14, base_commit_sha = ?15, conflict_diff = ?16, profile_name = ?17 WHERE id = ?18",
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
                &updated.id
            ],
        )
        .map_err(map_sqlite_err)?;
    } else {
        tx.execute(
            "UPDATE agent_runs SET status = ?1, step_index = ?2, retry_after_ms = ?3, last_heartbeat_ms = ?4, cost_micros = ?5, error_key = ?6, worktree_path = ?7, updated_at_ms = ?4, spawn_depth = ?8, sub_run_id = ?9, worktree_owner = ?10, held_by = ?11, stop_reason = ?12, base_commit_sha = ?13, conflict_diff = ?14, profile_name = ?15 WHERE id = ?16",
            params![
                updated.status.as_str(),
                i64::from(updated.step_index),
                updated.retry_after_ms,
                updated.updated_at_ms,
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
                &updated.id
            ],
        )
        .map_err(map_sqlite_err)?;
    }
    if clear_chunks {
        tx.execute(
            "DELETE FROM agent_run_chunks WHERE run_id = ?1",
            [&updated.id],
        )
        .map_err(map_sqlite_err)?;
    }
    Ok(())
}

/// Maximum unstripped live events retained in RAM for lossless reconnect replay (`A-034`).
const LIVE_EVENT_RING_CAP: usize = 2_048;

/// Bounded in-memory ring buffer of full (unstripped) events paired with exact SQLite cursors.
/// Persisted `engine_events_log` rows stay content-stripped for privacy, while live reconnects
/// within the ring window replay full frames without blanking goals or approvals (`A-034`).
#[derive(Debug, Default)]
pub(crate) struct EventReplayRing {
    entries: Mutex<VecDeque<CursorEventRecord>>,
}

impl EventReplayRing {
    pub(crate) fn push(&self, record: CursorEventRecord) {
        let mut ring = lock_or_recover(&self.entries, "event_replay_ring");
        ring.push_back(record);
        while ring.len() > LIVE_EVENT_RING_CAP {
            ring.pop_front();
        }
    }

    pub(crate) fn purge_thread(&self, thread_id: &str) {
        let mut ring = lock_or_recover(&self.entries, "event_replay_ring");
        ring.retain(|rec| rec.thread_id.as_deref() != Some(thread_id));
    }

    pub(crate) fn clear(&self) {
        let mut ring = lock_or_recover(&self.entries, "event_replay_ring");
        ring.clear();
    }

    pub(crate) fn read_after(
        &self,
        after_cursor: u64,
        limit: usize,
    ) -> Option<Vec<CursorEventRecord>> {
        let ring = lock_or_recover(&self.entries, "event_replay_ring");
        let oldest = ring.front()?.cursor;
        if after_cursor.saturating_add(1) < oldest {
            return None;
        }
        let items: Vec<CursorEventRecord> = ring
            .iter()
            .filter(|rec| rec.cursor > after_cursor)
            .take(limit)
            .cloned()
            .collect();
        Some(items)
    }
}

/// Returns `true` strictly for variants whose payload is NOT cleared by `EngineEvent::without_content()`.
const fn is_unstripped_audit_event(ev: &EngineEvent) -> bool {
    matches!(
        ev,
        EngineEvent::RunStarted { .. }
            | EngineEvent::RunFinished { .. }
            | EngineEvent::SteeringQueueChanged { .. }
            | EngineEvent::PowerStatusChanged { .. }
            | EngineEvent::DraftSaved { .. }
            | EngineEvent::DiagnosticRaised { .. }
            | EngineEvent::LiveVoiceState { .. }
            | EngineEvent::UpdateDownloadProgress { .. }
    )
}

/// Outcome of one atomic boot-time recovery sweep.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct InterruptedRecoveryBatch {
    /// Runs that were active at restart, now marked `interrupted` (`daemon_restart`) for
    /// subagent writers or `failed` otherwise (all with `diag.run.interrupted`).
    pub recovered_runs: Vec<AgentRunRecord>,
    /// In-flight non-idempotent tool steps marked `interrupted` (never replayed).
    pub interrupted_non_idempotent_steps: u32,
    /// In-flight replay-safe tool steps marked `interrupted` so none remain stuck `running`.
    pub interrupted_replay_safe_steps: u32,
    /// Orphaned `"started"` cron jobs transitioned to `"interrupted"`.
    pub recovered_cron_jobs: u32,
    /// Non-replay-safe `executing` tool intents transitioned fail-closed to `indeterminate`.
    pub indeterminate_tool_intents: u32,
    /// Replay-safe `pending`/`executing` tool intents reset to `pending` for explicit caller replay.
    pub replayable_tool_intents: Vec<ToolExecutionIntent>,
}

impl StorageHandle {
    /// Atomically recovers every unfinished agent run, stuck `ToolCall` step (`NonIdempotent`
    /// and `ReplaySafe`), and orphaned `"started"` cron job inside a single `BEGIN IMMEDIATE`
    /// SQLite transaction.
    pub fn recover_interrupted_runs_atomic(
        &self,
        replay_safe_tools: &[&str],
    ) -> BistreResult<InterruptedRecoveryBatch> {
        let safe_set: HashSet<String> = replay_safe_tools
            .iter()
            .map(|name| (*name).to_owned())
            .collect();
        let now = now_unix_ms();
        let latest_cursor = std::sync::Arc::clone(&self.latest_cursor);
        let event_ring = std::sync::Arc::clone(&self.event_ring);

        self.write(move |conn| {
            let (batch, logged_events) = crate::run_tx(conn, |tx| {
                let mut runs = load_active_runs(tx)?;
                let mut non_idempotent_steps: u32 = 0;
                let mut replay_safe_steps: u32 = 0;
                let mut logged_events: Vec<CursorEventRecord> = Vec::new();

                if !runs.is_empty() {
                    hydrate_runs_chunks_batch(tx, &mut runs)?;
                    let (non_idem, replay_safe) = interrupt_running_tool_steps(tx, &safe_set)?;
                    non_idempotent_steps = non_idem;
                    replay_safe_steps = replay_safe;
                    fail_active_runs(tx, now)?;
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
                    crate::schema_v18::recover_tool_intents_in_tx(tx, now)?;

                let recovered_cron = tx
                    .execute(
                        "UPDATE cron_jobs SET last_status = 'interrupted' WHERE last_status IN ('started', 'triggered')",
                        [],
                    )
                    .map_err(map_sqlite_err)?;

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
            if let Some(last) = logged_events.last() {
                latest_cursor.fetch_max(last.cursor, Ordering::Release);
            }
            for rec in logged_events {
                event_ring.push(rec);
            }
            Ok(batch)
        })
    }

    /// Replays live events strictly newer than `after_cursor` without ever emitting
    /// content-stripped audit records as live state transitions (`A-034`).
    ///
    /// Serves full events from the bounded in-memory ring buffer whenever `after_cursor` is
    /// covered; on SQLite fallback (e.g., after daemon restart), omits stripped content-bearing
    /// events and emits a single `events_resync_required` signal so callers reload authoritative state.
    pub fn replay_live_events_after(
        &self,
        after_cursor: u64,
        limit: u32,
    ) -> BistreResult<Vec<CursorEventRecord>> {
        let capped = usize::try_from(limit.clamp(1, 500)).unwrap_or(500);
        if let Some(full) = self.event_ring.read_after(after_cursor, capped) {
            return Ok(full);
        }
        let persisted = self.read_engine_events_after(after_cursor, limit)?;
        let mut out = Vec::with_capacity(persisted.len());
        let mut skipped_max_cursor: Option<u64> = None;
        for rec in persisted {
            if is_unstripped_audit_event(&rec.event) {
                out.push(rec);
            } else {
                skipped_max_cursor =
                    Some(skipped_max_cursor.map_or(rec.cursor, |prev| prev.max(rec.cursor)));
            }
        }
        if let Some(resync_cursor) = skipped_max_cursor {
            out.push(CursorEventRecord {
                cursor: resync_cursor,
                thread_id: None,
                event: EngineEvent::DiagnosticRaised {
                    key: DiagnosticKey::RunInterrupted,
                    detail_code: Some("events_resync_required".to_owned()),
                },
                created_at_ms: now_unix_ms(),
            });
        }
        Ok(out)
    }
}

pub(crate) fn map_agent_run_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<AgentRunRecord> {
    Ok(AgentRunRecord {
        id: row.get(0)?,
        thread_id: row.get(1)?,
        parent_run_id: row.get(2)?,
        root_node_id: row.get(3)?,
        mode: ThreadMode::parse(&row.get::<_, String>(4)?),
        status: RunStatus::parse(&row.get::<_, String>(5)?),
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

fn load_active_runs(tx: &rusqlite::Transaction<'_>) -> BistreResult<Vec<AgentRunRecord>> {
    crate::query_all(
        tx,
        "SELECT id, thread_id, parent_run_id, root_node_id, mode, status, step_index, max_steps, unattended_policy, worktree_path, retry_after_ms, last_heartbeat_ms, partial_text_buffer, partial_thinking_buffer, cost_micros, error_key, created_at_ms, updated_at_ms, spawn_depth, sub_run_id, worktree_owner, held_by, stop_reason, base_commit_sha, conflict_diff, profile_name FROM agent_runs WHERE status IN ('running', 'waiting_approval', 'backoff_wait', 'sleep_paused', 'indeterminate_halt') ORDER BY updated_at_ms DESC",
        [],
        map_agent_run_row,
    )
}

fn interrupt_running_tool_steps(
    tx: &rusqlite::Transaction<'_>,
    replay_safe: &HashSet<String>,
) -> BistreResult<(u32, u32)> {
    let running_steps: Vec<(String, String)> = crate::query_all(
        tx,
        "SELECT s.id, s.tool_name FROM run_steps s JOIN agent_runs r ON s.run_id = r.id WHERE r.status IN ('running', 'waiting_approval', 'backoff_wait', 'sleep_paused', 'indeterminate_halt') AND s.kind = 'tool_call' AND s.status = 'running'",
        [],
        |row| Ok((row.get(0)?, row.get(1)?)),
    )?;
    if running_steps.is_empty() {
        return Ok((0, 0));
    }

    let mut update = tx
        .prepare_cached("UPDATE run_steps SET status = 'interrupted', output_json = ?2, result_overflow = NULL, duration_ms = 0 WHERE id = ?1")
        .map_err(map_sqlite_err)?;
    let mut non_idempotent: u32 = 0;
    let mut replay_safe_count: u32 = 0;
    for (step_id, tool_name) in running_steps {
        if tool_name.is_empty() {
            continue;
        }
        let policy = if replay_safe.contains(&tool_name) {
            replay_safe_count = replay_safe_count.saturating_add(1);
            "replay_safe_interrupted"
        } else {
            non_idempotent = non_idempotent.saturating_add(1);
            "non_idempotent_not_replayed"
        };
        let detail = serde_json::json!({
            "interrupted_by_restart": true,
            "replay_policy": policy,
            "tool": tool_name,
        })
        .to_string();
        update
            .execute(params![step_id, detail])
            .map_err(map_sqlite_err)?;
    }
    Ok((non_idempotent, replay_safe_count))
}

fn fail_active_runs(tx: &rusqlite::Transaction<'_>, now: i64) -> BistreResult<()> {
    // Unfinished active subagent writers transition to `interrupted` while `stopped` children
    // stay parked with their durable mailbox intact.
    tx.execute(
        "UPDATE agent_runs SET status = 'interrupted', stop_reason = 'daemon_restart', error_key = ?1, last_heartbeat_ms = ?2, updated_at_ms = ?2 WHERE worktree_owner = 'subagent' AND status IN ('running', 'waiting_approval', 'backoff_wait', 'sleep_paused', 'indeterminate_halt')",
        params![DiagnosticKey::RunInterrupted.as_key(), now],
    )
    .map_err(map_sqlite_err)?;
    tx.execute(
        "UPDATE agent_runs SET status = 'failed', error_key = ?1, last_heartbeat_ms = ?2, updated_at_ms = ?2 WHERE COALESCE(worktree_owner, '') != 'subagent' AND status IN ('running', 'waiting_approval', 'backoff_wait', 'sleep_paused', 'indeterminate_halt')",
        params![DiagnosticKey::RunInterrupted.as_key(), now],
    )
    .map_err(map_sqlite_err)?;
    Ok(())
}

fn append_recovery_event_logs(
    tx: &rusqlite::Transaction<'_>,
    runs: &[AgentRunRecord],
    now: i64,
) -> BistreResult<Vec<CursorEventRecord>> {
    let mut insert = tx
        .prepare_cached(
            "INSERT INTO engine_events_log (thread_id, event_json, created_at_ms)
             VALUES (?1, ?2, ?3)",
        )
        .map_err(map_sqlite_err)?;
    let mut last_cursor: Option<i64> = None;
    let mut records = Vec::with_capacity(runs.len());
    for run in runs {
        let full_event = EngineEvent::RunStateChanged { run: run.clone() };
        let event_json = crate::tool_commit::serialize_stripped_event(&full_event)?;
        insert
            .execute(params![run.thread_id, event_json, now])
            .map_err(map_sqlite_err)?;
        let rowid = tx.last_insert_rowid();
        last_cursor = Some(rowid);
        records.push(CursorEventRecord {
            cursor: u64::try_from(rowid).unwrap_or(0),
            thread_id: Some(run.thread_id.clone()),
            event: full_event,
            created_at_ms: now,
        });
    }
    if let Some(cursor) = last_cursor
        && cursor > MAX_RETAINED_EVENT_LOG_ROWS
    {
        let prune_before = cursor.saturating_sub(MAX_RETAINED_EVENT_LOG_ROWS);
        tx.execute(
            "DELETE FROM engine_events_log WHERE cursor <= ?1",
            [prune_before],
        )
        .map_err(map_sqlite_err)?;
    }
    Ok(records)
}

/// Hydrates `agent_run_chunks` for every run in `runs` in batched queries (`A-123`).
pub(crate) fn hydrate_runs_chunks_batch(
    conn: &rusqlite::Connection,
    runs: &mut [AgentRunRecord],
) -> BistreResult<()> {
    if runs.is_empty() {
        return Ok(());
    }
    let mut by_id: HashMap<String, usize> = HashMap::with_capacity(runs.len());
    for (idx, run) in runs.iter().enumerate() {
        by_id.insert(run.id.clone(), idx);
    }
    // Chunk IN-clauses to 64 IDs per query to stay strictly below SQLite parameter limits.
    let ids: Vec<String> = runs.iter().map(|r| r.id.clone()).collect();
    for chunk_ids in ids.chunks(64) {
        let placeholders = vec!["?"; chunk_ids.len()].join(", ");
        let sql = format!(
            "SELECT run_id, kind, chunk FROM agent_run_chunks
             WHERE run_id IN ({placeholders})
             ORDER BY run_id ASC, kind ASC, seq ASC"
        );
        let mut stmt = conn.prepare(&sql).map_err(map_sqlite_err)?;
        let rows = stmt
            .query_map(rusqlite::params_from_iter(chunk_ids.iter()), |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, String>(2)?,
                ))
            })
            .map_err(map_sqlite_err)?;
        for row in rows {
            let (run_id, kind, payload) = row.map_err(map_sqlite_err)?;
            if let Some(&idx) = by_id.get(&run_id)
                && let Some(run) = runs.get_mut(idx)
            {
                let dst = if kind == "thinking" {
                    &mut run.partial_thinking_buffer
                } else {
                    &mut run.partial_text_buffer
                };
                dst.push_str(&payload);
            }
        }
    }
    Ok(())
}
