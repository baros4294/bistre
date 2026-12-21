//! Atomic pre-dispatch and post-dispatch SQLite transactions for agent tool calls.

use std::sync::atomic::Ordering;

use bistre_protocol::{
    BistreError, BistreResult, CursorEventRecord, DiagnosticKey, EngineEvent, NodeRecord, NodeRole,
    RunStepKind, RunStepRecord, ToolRiskTier,
};
use rusqlite::{Connection, Transaction, params};
use uuid::Uuid;

use crate::durability::map_sqlite_err;
use crate::harness::{MAX_RETAINED_EVENT_LOG_ROWS, spill_step_output};
use crate::schema_v18::{transition_tool_intent_on, upsert_tool_intent_on};
use crate::thread_commit::insert_node_and_advance_head;
use crate::{StorageHandle, ToolExecutionIntent, ToolIntentState};

/// Owned payload for [`StorageHandle::commit_tool_pre_dispatch`].
#[derive(Debug, Clone)]
pub struct AtomicToolPreDispatch {
    pub run_id: String,
    pub step_index: u32,
    pub tool_call_id: String,
    pub tool_name: String,
    pub risk_tier: ToolRiskTier,
    pub idempotency_key: String,
    pub arguments_json: String,
    pub replay_safe: bool,
    pub now_ms: i64,
}

/// How [`StorageHandle::commit_tool_post_dispatch`] settles the `run_steps` row.
#[derive(Debug, Clone)]
pub enum ToolStepSettlement {
    /// Updates an existing `running` row created by [`StorageHandle::commit_tool_pre_dispatch`].
    UpdateExisting {
        step_id: String,
        status: String,
        output_json: String,
        duration_ms: i64,
    },
    /// Inserts a single failed `run_steps` row when execution stopped before pre-dispatch.
    InsertFailed {
        step_index: u32,
        tool_name: String,
        risk_tier: ToolRiskTier,
        idempotency_key: String,
        input_json: String,
        output_json: String,
        duration_ms: i64,
    },
    /// Leaves `run_steps` untouched (e.g. replay-safe tool that proceeded fail-open).
    Skip,
}

/// Owned payload for [`StorageHandle::commit_tool_post_dispatch`].
#[derive(Debug, Clone)]
pub struct AtomicToolPostDispatch {
    pub run_id: String,
    pub thread_id: String,
    pub parent_id: Option<String>,
    pub tool_call_id: String,
    pub intent_state: Option<ToolIntentState>,
    pub step: ToolStepSettlement,
    pub node_content: String,
    pub provider_meta_json: Option<String>,
    pub now_ms: i64,
}

pub(crate) fn insert_run_step_on(
    conn: &Connection,
    rec: &RunStepRecord,
    overflow: Option<&[u8]>,
) -> BistreResult<()> {
    conn.execute(
        "INSERT INTO run_steps (
            id, run_id, step_index, kind, tool_name, risk_tier,
            idempotency_key, status, input_json, output_json,
            duration_ms, created_at_ms, completed_at_ms, result_overflow
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14)",
        params![
            rec.id,
            rec.run_id,
            i64::from(rec.step_index),
            rec.kind.as_str(),
            rec.tool_name,
            i64::from(rec.risk_tier.as_u8()),
            rec.idempotency_key,
            rec.status,
            rec.input_json,
            rec.output_json,
            rec.duration_ms,
            rec.created_at_ms,
            rec.completed_at_ms,
            overflow
        ],
    )
    .map_err(map_sqlite_err)?;
    Ok(())
}

pub(crate) fn complete_run_step_on(
    conn: &Connection,
    step_id: &str,
    status: &str,
    output_json: String,
    duration_ms: i64,
    now_ms: i64,
) -> BistreResult<()> {
    let (inline, overflow) = spill_step_output(output_json);
    conn.execute(
        "UPDATE run_steps
         SET status = ?1, output_json = ?2, duration_ms = ?3, completed_at_ms = ?4,
             result_overflow = ?5
         WHERE id = ?6",
        params![status, inline, duration_ms, now_ms, overflow, step_id],
    )
    .map_err(map_sqlite_err)?;
    Ok(())
}

pub(crate) fn append_event_log_on(
    conn: &Connection,
    thread_id: Option<&str>,
    event_json: &str,
    now_ms: i64,
) -> BistreResult<u64> {
    conn.execute(
        "INSERT INTO engine_events_log (thread_id, event_json, created_at_ms)
         VALUES (?1, ?2, ?3)",
        params![thread_id, event_json, now_ms],
    )
    .map_err(map_sqlite_err)?;
    let cursor = conn.last_insert_rowid();
    if cursor > MAX_RETAINED_EVENT_LOG_ROWS && cursor % 128 == 0 {
        let prune_before = cursor.saturating_sub(MAX_RETAINED_EVENT_LOG_ROWS);
        conn.execute(
            "DELETE FROM engine_events_log WHERE cursor <= ?1",
            [prune_before],
        )
        .map_err(map_sqlite_err)?;
    }
    Ok(u64::try_from(cursor).unwrap_or(0))
}

pub(crate) fn serialize_stripped_event(event: &EngineEvent) -> BistreResult<String> {
    serde_json::to_string(&event.without_content())
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "event_serialize"))
}

pub(crate) fn publish_cursor_event(
    latest_cursor: &std::sync::atomic::AtomicU64,
    event_ring: &crate::harness_recovery::EventReplayRing,
    cursor: u64,
    thread_id: Option<String>,
    event: EngineEvent,
    created_at_ms: i64,
) {
    latest_cursor.fetch_max(cursor, Ordering::Release);
    event_ring.push(CursorEventRecord {
        cursor,
        thread_id,
        event,
        created_at_ms,
    });
}

fn apply_step_settlement(
    tx: &Transaction<'_>,
    run_id: &str,
    step: &ToolStepSettlement,
    failed_step_id: &str,
    now_ms: i64,
) -> BistreResult<()> {
    match step {
        ToolStepSettlement::UpdateExisting {
            step_id,
            status,
            output_json,
            duration_ms,
        } => complete_run_step_on(
            tx,
            step_id,
            status,
            output_json.clone(),
            *duration_ms,
            now_ms,
        ),
        ToolStepSettlement::InsertFailed {
            step_index,
            tool_name,
            risk_tier,
            idempotency_key,
            input_json,
            output_json,
            duration_ms,
        } => {
            let (inline, overflow) = spill_step_output(output_json.clone());
            let rec = RunStepRecord {
                id: failed_step_id.to_owned(),
                run_id: run_id.to_owned(),
                step_index: *step_index,
                kind: RunStepKind::ToolCall,
                tool_name: tool_name.clone(),
                risk_tier: *risk_tier,
                idempotency_key: idempotency_key.clone(),
                status: "failed".to_owned(),
                input_json: input_json.clone(),
                output_json: inline,
                duration_ms: *duration_ms,
                created_at_ms: now_ms,
                completed_at_ms: Some(now_ms),
            };
            insert_run_step_on(tx, &rec, overflow.as_deref())
        }
        ToolStepSettlement::Skip => Ok(()),
    }
}

impl StorageHandle {
    /// Atomically inserts a `running` `run_steps` row and upserts an `Executing`
    /// `tool_execution_intents` row inside ONE `BEGIN IMMEDIATE` transaction.
    pub fn commit_tool_pre_dispatch(
        &self,
        params_in: AtomicToolPreDispatch,
    ) -> BistreResult<RunStepRecord> {
        let rec = RunStepRecord {
            id: Uuid::now_v7().to_string(),
            run_id: params_in.run_id.clone(),
            step_index: params_in.step_index,
            kind: RunStepKind::ToolCall,
            tool_name: params_in.tool_name,
            risk_tier: params_in.risk_tier,
            idempotency_key: params_in.idempotency_key.clone(),
            status: "running".to_owned(),
            input_json: params_in.arguments_json,
            output_json: "{}".to_owned(),
            duration_ms: 0,
            created_at_ms: params_in.now_ms,
            completed_at_ms: None,
        };
        let intent = ToolExecutionIntent {
            run_id: params_in.run_id,
            tool_call_id: params_in.tool_call_id,
            idempotency_key: params_in.idempotency_key,
            replay_safe: params_in.replay_safe,
            state: ToolIntentState::Executing,
            updated_at_ms: params_in.now_ms,
        };
        self.write_tx(move |tx| {
            insert_run_step_on(tx, &rec, None)?;
            upsert_tool_intent_on(tx, &intent)?;
            Ok(rec)
        })
    }

    /// Atomically transitions `tool_execution_intents`, settles `run_steps`, appends the
    /// `NodeRole::Tool` row (advancing `threads.active_head_node_id` and FTS5 indexes), and
    /// logs `EngineEvent::NodeCommitted` into `engine_events_log` inside ONE `BEGIN IMMEDIATE`
    /// transaction, then updates `latest_cursor` and `event_ring` in memory immediately after commit.
    pub fn commit_tool_post_dispatch(
        &self,
        commit: AtomicToolPostDispatch,
    ) -> BistreResult<NodeRecord> {
        let node = NodeRecord {
            id: Uuid::now_v7().to_string(),
            thread_id: commit.thread_id,
            parent_id: commit.parent_id,
            role: NodeRole::Tool,
            content: commit.node_content,
            provider_meta_json: commit.provider_meta_json,
            created_at_ms: commit.now_ms,
        };
        let full_event = EngineEvent::NodeCommitted { node: node.clone() };
        let event_json = serialize_stripped_event(&full_event)?;
        let failed_step_id = Uuid::now_v7().to_string();
        let latest_cursor = std::sync::Arc::clone(&self.latest_cursor);
        let event_ring = std::sync::Arc::clone(&self.event_ring);

        self.write_node_change(move |conn| {
            let cursor = crate::run_tx(conn, |tx| {
                if let Some(state) = commit.intent_state {
                    transition_tool_intent_on(
                        tx,
                        &commit.run_id,
                        &commit.tool_call_id,
                        state,
                        commit.now_ms,
                    )?;
                }
                apply_step_settlement(
                    tx,
                    &commit.run_id,
                    &commit.step,
                    &failed_step_id,
                    commit.now_ms,
                )?;
                insert_node_and_advance_head(tx, &node)?;
                append_event_log_on(tx, Some(&node.thread_id), &event_json, commit.now_ms)
            })?;
            publish_cursor_event(
                &latest_cursor,
                &event_ring,
                cursor,
                Some(node.thread_id.clone()),
                full_event.clone(),
                commit.now_ms,
            );
            Ok(node.clone())
        })
    }
}
