//! Idempotent `v17 -> v18` SQLite schema migration and durable tool-execution intent journal.
//!
//! Records every tool call's durable execution intent (`pending -> executing -> completed/failed`)
//! so crash recovery transitions in-flight non-replay-safe calls fail-closed to `indeterminate`
//! while resetting replay-safe calls to `pending` for explicit caller replay.

use std::path::Path;

use bistre_protocol::BistreResult;
use rusqlite::{Connection, Transaction, params};

use crate::StorageHandle;
use crate::durability::map_sqlite_err;

const SCHEMA_V18_TOOL_EXECUTION_INTENTS_SQL: &str = r"
CREATE TABLE IF NOT EXISTS tool_execution_intents (
    run_id TEXT NOT NULL,
    tool_call_id TEXT NOT NULL,
    idempotency_key TEXT NOT NULL,
    replay_safe INTEGER NOT NULL DEFAULT 0,
    state TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL,
    PRIMARY KEY (run_id, tool_call_id)
);

CREATE INDEX IF NOT EXISTS idx_tool_execution_intents_state
    ON tool_execution_intents (state, updated_at_ms);
";

/// Lifecycle state of one persisted tool-execution intent row (`v18`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ToolIntentState {
    Pending,
    Executing,
    Completed,
    Failed,
    Indeterminate,
}

impl ToolIntentState {
    /// Canonical lowercase SQLite representation of this intent state.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Pending => "pending",
            Self::Executing => "executing",
            Self::Completed => "completed",
            Self::Failed => "failed",
            Self::Indeterminate => "indeterminate",
        }
    }

    /// Parses a persisted SQLite state string into a typed [`ToolIntentState`].
    #[must_use]
    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "pending" => Some(Self::Pending),
            "executing" => Some(Self::Executing),
            "completed" => Some(Self::Completed),
            "failed" => Some(Self::Failed),
            "indeterminate" => Some(Self::Indeterminate),
            _ => None,
        }
    }
}

/// Persisted durable tool-execution intent record (`tool_execution_intents`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ToolExecutionIntent {
    pub run_id: String,
    pub tool_call_id: String,
    pub idempotency_key: String,
    pub replay_safe: bool,
    pub state: ToolIntentState,
    pub updated_at_ms: i64,
}

/// Runs the idempotent `v17 -> v18` migration step when `current_v < 18`.
pub(crate) fn apply_if_needed(
    conn: &mut Connection,
    db_path: &Path,
    current_v: u32,
) -> BistreResult<()> {
    if current_v < 18 {
        crate::schema::run_tx_migration(conn, db_path, 18, "v17_to_v18", apply_v17_to_v18_tx)?;
    }
    Ok(())
}

/// Applies the idempotent `v17 -> v18` migration inside the caller's `BEGIN IMMEDIATE` transaction.
pub(crate) fn apply_v17_to_v18_tx(tx: &Transaction<'_>) -> BistreResult<()> {
    tx.execute_batch(SCHEMA_V18_TOOL_EXECUTION_INTENTS_SQL)
        .map_err(map_sqlite_err)
}

fn map_tool_intent_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<ToolExecutionIntent> {
    let replay_int: i64 = row.get(3)?;
    let raw_state: String = row.get(4)?;
    Ok(ToolExecutionIntent {
        run_id: row.get(0)?,
        tool_call_id: row.get(1)?,
        idempotency_key: row.get(2)?,
        replay_safe: replay_int != 0,
        state: ToolIntentState::parse(&raw_state).unwrap_or(ToolIntentState::Indeterminate),
        updated_at_ms: row.get(5)?,
    })
}

/// Recovers in-flight `tool_execution_intents` atomically inside boot recovery's `BEGIN IMMEDIATE` tx:
/// - `executing` + `!replay_safe` -> `indeterminate` (fail-closed; never auto-replayed)
/// - `pending` + `!replay_safe` -> `failed`
/// - `pending` / `executing` + `replay_safe` -> `pending` and returned for caller replay.
pub(crate) fn recover_tool_intents_in_tx(
    tx: &Transaction<'_>,
    now_ms: i64,
) -> BistreResult<(u32, Vec<ToolExecutionIntent>)> {
    let indeterminate = tx
        .execute(
            "UPDATE tool_execution_intents
             SET state = 'indeterminate', updated_at_ms = ?1
             WHERE state = 'executing' AND replay_safe = 0",
            [now_ms],
        )
        .map_err(map_sqlite_err)?;

    tx.execute(
        "UPDATE tool_execution_intents
         SET state = 'failed', updated_at_ms = ?1
         WHERE state = 'pending' AND replay_safe = 0",
        [now_ms],
    )
    .map_err(map_sqlite_err)?;

    let mut replayable: Vec<ToolExecutionIntent> = {
        let mut stmt = tx
            .prepare_cached(
                "SELECT run_id, tool_call_id, idempotency_key, replay_safe, state, updated_at_ms
                 FROM tool_execution_intents
                 WHERE state IN ('pending', 'executing') AND replay_safe = 1
                 ORDER BY updated_at_ms ASC, run_id ASC, tool_call_id ASC",
            )
            .map_err(map_sqlite_err)?;
        let rows = stmt
            .query_map([], map_tool_intent_row)
            .map_err(map_sqlite_err)?;
        rows.collect::<Result<Vec<_>, _>>()
            .map_err(map_sqlite_err)?
    };

    if !replayable.is_empty() {
        tx.execute(
            "UPDATE tool_execution_intents
             SET state = 'pending', updated_at_ms = ?1
             WHERE state IN ('pending', 'executing') AND replay_safe = 1",
            [now_ms],
        )
        .map_err(map_sqlite_err)?;
        for intent in &mut replayable {
            intent.state = ToolIntentState::Pending;
            intent.updated_at_ms = now_ms;
        }
    }

    Ok((u32::try_from(indeterminate).unwrap_or(u32::MAX), replayable))
}

pub(crate) fn upsert_tool_intent_on(
    conn: &Connection,
    intent: &ToolExecutionIntent,
) -> BistreResult<()> {
    conn.execute(
        "INSERT INTO tool_execution_intents
             (run_id, tool_call_id, idempotency_key, replay_safe, state, updated_at_ms)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6)
         ON CONFLICT(run_id, tool_call_id) DO UPDATE SET
             idempotency_key = excluded.idempotency_key,
             replay_safe = excluded.replay_safe,
             state = excluded.state,
             updated_at_ms = excluded.updated_at_ms",
        params![
            intent.run_id,
            intent.tool_call_id,
            intent.idempotency_key,
            i64::from(intent.replay_safe),
            intent.state.as_str(),
            intent.updated_at_ms,
        ],
    )
    .map_err(map_sqlite_err)?;
    Ok(())
}

pub(crate) fn transition_tool_intent_on(
    conn: &Connection,
    run_id: &str,
    tool_call_id: &str,
    state: ToolIntentState,
    now_ms: i64,
) -> BistreResult<bool> {
    let updated = conn
        .execute(
            "UPDATE tool_execution_intents
             SET state = ?3, updated_at_ms = ?4
             WHERE run_id = ?1 AND tool_call_id = ?2",
            params![run_id, tool_call_id, state.as_str(), now_ms],
        )
        .map_err(map_sqlite_err)?;
    Ok(updated > 0)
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
        let conn = self.open_reader()?;
        let mut stmt = conn
            .prepare_cached(
                "SELECT run_id, tool_call_id, idempotency_key, replay_safe, state, updated_at_ms
                 FROM tool_execution_intents
                 WHERE run_id = ?1
                 ORDER BY updated_at_ms ASC, tool_call_id ASC",
            )
            .map_err(map_sqlite_err)?;
        let rows = stmt
            .query_map([run_id], map_tool_intent_row)
            .map_err(map_sqlite_err)?;
        rows.collect::<Result<Vec<_>, _>>().map_err(map_sqlite_err)
    }
}
