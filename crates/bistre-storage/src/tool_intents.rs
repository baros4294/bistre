//! Durable tool-execution intent journal (`tool_execution_intents`).
//!
//! Records every tool call's durable execution intent (`pending -> executing -> completed/failed`)
//! so crash recovery transitions in-flight non-replay-safe calls fail-closed to `indeterminate`
//! while resetting replay-safe calls to `pending` for explicit caller replay.

use bistre_protocol::BistreResult;
use rusqlite::{Connection, Transaction, params};

use crate::StorageHandle;
use crate::thread_repo::exec_cached;

pub use bistre_protocol::storage_dto::{ToolExecutionIntent, ToolIntentState};

pub(crate) fn map_tool_intent_row(
    row: &rusqlite::Row<'_>,
) -> rusqlite::Result<ToolExecutionIntent> {
    Ok(ToolExecutionIntent {
        run_id: row.get(0)?,
        tool_call_id: row.get(1)?,
        idempotency_key: row.get(2)?,
        replay_safe: row.get::<_, i64>(3)? != 0,
        state: ToolIntentState::parse(&row.get::<_, String>(4)?)
            .unwrap_or(ToolIntentState::Indeterminate),
        updated_at_ms: row.get(5)?,
    })
}

pub(crate) fn load_active_tool_intents_batch(
    conn: &Connection,
    run_ids: &[&str],
) -> BistreResult<std::collections::HashMap<String, Vec<ToolExecutionIntent>>> {
    let mut by_run: std::collections::HashMap<String, Vec<ToolExecutionIntent>> =
        std::collections::HashMap::new();
    for chunk in run_ids.chunks(64) {
        let placeholders = vec!["?"; chunk.len()].join(", ");
        let sql = format!(
            "SELECT run_id, tool_call_id, idempotency_key, replay_safe, state, updated_at_ms FROM tool_execution_intents WHERE state IN ('pending', 'executing', 'indeterminate') AND run_id IN ({placeholders}) ORDER BY updated_at_ms ASC, tool_call_id ASC"
        );
        let rows = crate::query_all(
            conn,
            &sql,
            rusqlite::params_from_iter(chunk.iter()),
            map_tool_intent_row,
        )?;
        for intent in rows {
            by_run
                .entry(intent.run_id.clone())
                .or_default()
                .push(intent);
        }
    }
    Ok(by_run)
}

/// Fails `pending` intents whose owning run is no longer resumable or halted (for example
/// Wallet Shield blocked, orphaned `WaitingApproval`, interrupted subagent, or terminal runs).
pub(crate) fn fail_non_resumable_pending_intents_in_tx(
    tx: &Transaction<'_>,
    now_ms: i64,
) -> BistreResult<usize> {
    exec_cached(
        tx,
        "UPDATE tool_execution_intents SET state = 'failed', updated_at_ms = ?1 WHERE state = 'pending' AND NOT EXISTS (SELECT 1 FROM agent_runs WHERE agent_runs.id = tool_execution_intents.run_id AND agent_runs.status IN ('running', 'waiting_for_tasks', 'backoff_wait', 'sleep_paused', 'indeterminate_halt'))",
        [now_ms],
    )
}

/// Recovers in-flight `tool_execution_intents` atomically inside boot recovery's `BEGIN IMMEDIATE` tx:
/// - `executing` + `!replay_safe` -> `indeterminate` (fail-closed; never auto-replayed)
/// - `pending` + `!replay_safe` -> `failed`
/// - `pending` / `executing` + `replay_safe` -> `pending` and returned for caller replay.
pub(crate) fn recover_tool_intents_in_tx(
    tx: &Transaction<'_>,
    now_ms: i64,
) -> BistreResult<(u32, Vec<ToolExecutionIntent>)> {
    let indeterminate = exec_cached(
        tx,
        "UPDATE tool_execution_intents SET state = 'indeterminate', updated_at_ms = ?1 WHERE state = 'executing' AND replay_safe = 0",
        [now_ms],
    )?;
    exec_cached(
        tx,
        "UPDATE tool_execution_intents SET state = 'failed', updated_at_ms = ?1 WHERE state = 'pending' AND replay_safe = 0",
        [now_ms],
    )?;
    let mut replayable: Vec<ToolExecutionIntent> = crate::query_all(
        tx,
        "SELECT run_id, tool_call_id, idempotency_key, replay_safe, state, updated_at_ms FROM tool_execution_intents WHERE state IN ('pending', 'executing') AND replay_safe = 1 ORDER BY updated_at_ms ASC, run_id ASC, tool_call_id ASC",
        [],
        map_tool_intent_row,
    )?;
    if replayable
        .iter()
        .any(|i| i.state == ToolIntentState::Executing)
    {
        exec_cached(
            tx,
            "UPDATE tool_execution_intents SET state = 'pending', updated_at_ms = ?1 WHERE state = 'executing' AND replay_safe = 1",
            [now_ms],
        )?;
        for i in &mut replayable {
            if i.state == ToolIntentState::Executing {
                (i.state, i.updated_at_ms) = (ToolIntentState::Pending, now_ms);
            }
        }
    }
    Ok((u32::try_from(indeterminate).unwrap_or(u32::MAX), replayable))
}

pub(crate) fn upsert_tool_intent_on(
    conn: &Connection,
    intent: &ToolExecutionIntent,
) -> BistreResult<()> {
    exec_cached(
        conn,
        "INSERT INTO tool_execution_intents (run_id, tool_call_id, idempotency_key, replay_safe, state, updated_at_ms) VALUES (?1, ?2, ?3, ?4, ?5, ?6) ON CONFLICT(run_id, tool_call_id) DO UPDATE SET idempotency_key = excluded.idempotency_key, replay_safe = excluded.replay_safe, state = excluded.state, updated_at_ms = excluded.updated_at_ms",
        params![
            intent.run_id,
            intent.tool_call_id,
            intent.idempotency_key,
            i64::from(intent.replay_safe),
            intent.state.as_str(),
            intent.updated_at_ms
        ],
    )
    .map(|_| ())
}

pub(crate) fn transition_tool_intent_on(
    conn: &Connection,
    run_id: &str,
    tool_call_id: &str,
    state: ToolIntentState,
    now_ms: i64,
) -> BistreResult<bool> {
    exec_cached(
        conn,
        "UPDATE tool_execution_intents SET state = ?3, updated_at_ms = ?4 WHERE run_id = ?1 AND tool_call_id = ?2",
        params![run_id, tool_call_id, state.as_str(), now_ms],
    )
    .map(|updated| updated > 0)
}

impl StorageHandle {
    /// Inserts or replaces a durable tool-execution intent keyed by `(run_id, tool_call_id)`.
    pub fn upsert_tool_execution_intent(&self, intent: ToolExecutionIntent) -> BistreResult<()> {
        self.write(move |conn| upsert_tool_intent_on(conn, &intent))
    }

    /// Transitions an existing `(run_id, tool_call_id)` intent row to `state`, returning `true`
    /// if a row matched.
    pub fn transition_tool_execution_intent(
        &self,
        run_id: String,
        tool_call_id: String,
        state: ToolIntentState,
        now_ms: i64,
    ) -> BistreResult<bool> {
        self.write(move |conn| {
            transition_tool_intent_on(conn, &run_id, &tool_call_id, state, now_ms)
        })
    }

    /// Lists all tool-execution intents belonging to `run_id`, ordered deterministically.
    pub fn list_tool_execution_intents(
        &self,
        run_id: &str,
    ) -> BistreResult<Vec<ToolExecutionIntent>> {
        crate::query_all(
            &*self.open_reader()?,
            "SELECT run_id, tool_call_id, idempotency_key, replay_safe, state, updated_at_ms FROM tool_execution_intents WHERE run_id = ?1 ORDER BY updated_at_ms ASC, tool_call_id ASC",
            [run_id],
            map_tool_intent_row,
        )
    }
}
