//! Run-step journal and monotonic `engine_events_log` persistence for the harness.

use std::sync::Arc;
use std::sync::atomic::Ordering;

use bistre_protocol::{
    BistreResult, CursorEventRecord, EngineEvent, EventStreamCursor, RunStepKind, RunStepRecord,
    ToolRiskTier,
};
use rusqlite::params;
use uuid::Uuid;

use crate::{StorageHandle, now_unix_ms};

use super::spill_step_output;

impl StorageHandle {
    /// Records a journaled execution step with deterministic idempotency key.
    pub fn record_run_step(
        &self,
        run_id: String,
        step_index: u32,
        kind: RunStepKind,
        tool_name: String,
        risk_tier: ToolRiskTier,
        idempotency_key: String,
        status: bistre_protocol::RunStepStatus,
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
        status: bistre_protocol::RunStepStatus,
        out: String,
        dur: i64,
    ) -> BistreResult<()> {
        let now = now_unix_ms();
        self.write(move |c| crate::tool_commit::complete_run_step_on(c, &id, status, out, dur, now))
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
                if let Some(rec) =
                    decode_cursor_event_row(raw_cur, thread_id, event_json, created_at_ms)
                {
                    out.push(rec);
                    if out.len() >= capped {
                        break;
                    }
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

fn decode_cursor_event_row(
    raw_cur: i64,
    thread_id: Option<String>,
    event_json: String,
    created_at_ms: i64,
) -> Option<CursorEventRecord> {
    match CursorEventRecord::parse_event_kind(&event_json) {
        Ok(Some(kind)) if EngineEvent::is_known_kind(&kind) => {
            match serde_json::value::RawValue::from_string(event_json) {
                Ok(event) => Some(CursorEventRecord {
                    cursor: u64::try_from(raw_cur).unwrap_or(0),
                    thread_id,
                    event,
                    created_at_ms,
                }),
                Err(err) => {
                    tracing::warn!(cursor = raw_cur, error = %err, "skip corrupt row");
                    None
                }
            }
        }
        Ok(Some(_)) => {
            tracing::debug!(cursor = raw_cur, "skip unknown engine_events_log row");
            None
        }
        Ok(None) => {
            tracing::warn!(cursor = raw_cur, "skip event row missing kind tag");
            None
        }
        Err(err) => {
            tracing::warn!(cursor = raw_cur, error = %err, "skip corrupt row");
            None
        }
    }
}

pub(crate) fn load_incomplete_tool_steps_batch(
    conn: &rusqlite::Connection,
    run_ids: &[&str],
) -> BistreResult<std::collections::HashMap<String, Vec<RunStepRecord>>> {
    let mut by_run: std::collections::HashMap<String, Vec<RunStepRecord>> =
        std::collections::HashMap::new();
    for chunk in run_ids.chunks(64) {
        let placeholders = vec!["?"; chunk.len()].join(", ");
        let sql = format!(
            "SELECT id, run_id, step_index, kind, tool_name, risk_tier, idempotency_key, status, input_json, output_json, duration_ms, created_at_ms, completed_at_ms FROM run_steps WHERE kind = 'tool_call' AND completed_at_ms IS NULL AND run_id IN ({placeholders}) ORDER BY step_index ASC, created_at_ms ASC"
        );
        let rows = crate::query_all(
            conn,
            &sql,
            rusqlite::params_from_iter(chunk.iter()),
            map_run_step_row,
        )?;
        for step in rows {
            by_run.entry(step.run_id.clone()).or_default().push(step);
        }
    }
    Ok(by_run)
}

pub(crate) fn map_run_step_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<RunStepRecord> {
    Ok(RunStepRecord {
        id: row.get(0)?,
        run_id: row.get(1)?,
        step_index: u32::try_from(row.get::<_, i64>(2)?).unwrap_or(0),
        kind: crate::query_util::parse_sql_enum(
            3,
            &row.get::<_, String>(3)?,
            RunStepKind::try_parse,
            "run_step_kind",
        )?,
        tool_name: row.get(4)?,
        risk_tier: ToolRiskTier::from_u8(u8::try_from(row.get::<_, i64>(5)?).unwrap_or(3)),
        idempotency_key: row.get(6)?,
        status: crate::query_util::parse_sql_enum(
            7,
            &row.get::<_, String>(7)?,
            bistre_protocol::RunStepStatus::try_parse,
            "run_step_status",
        )?,
        input_json: row.get(8)?,
        output_json: row.get(9)?,
        duration_ms: row.get(10)?,
        created_at_ms: row.get(11)?,
        completed_at_ms: row.get(12)?,
    })
}
