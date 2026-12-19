//! Idempotent `v15 -> v16` SQLite schema migration:
//! - Adds 5 covering indexes (`wallet_ledger(thread_id, cost_micros)` [`A-018`],
//!   `wallet_ledger(created_at_ms DESC, cost_micros)`, `agent_runs(updated_at_ms DESC)`,
//!   `background_tasks(started_at_ms DESC)`, `memory_entries(pinned DESC, updated_at_ms DESC)`).
//! - Recreates `agent_run_chunks` as a standard rowid-backed table preserving all existing rows.
//! - Rebuilds FTS5 `UPDATE` triggers (`nodes_au`, `nodes_tri_au`) guarded with
//!   `WHEN OLD.content IS NOT NEW.content`.

use std::path::Path;

use bistre_protocol::BistreResult;
use rusqlite::{Connection, OptionalExtension};

use crate::durability::map_sqlite_err;

/// Runs the `v15 -> v16` migration step inside `run_tx_migration` when `current_v < 16`.
pub(crate) fn apply_if_needed(
    conn: &mut Connection,
    db_path: &Path,
    current_v: u32,
) -> BistreResult<()> {
    if current_v < 16 {
        crate::schema::run_tx_migration(conn, db_path, 16, "v15_to_v16", apply_v15_to_v16_tx)?;
    }
    Ok(())
}

const SCHEMA_V16_COVERING_INDEXES_SQL: &str = r"
CREATE INDEX IF NOT EXISTS idx_wallet_ledger_thread_cost
    ON wallet_ledger (thread_id, cost_micros);

CREATE INDEX IF NOT EXISTS idx_wallet_ledger_created_cost
    ON wallet_ledger (created_at_ms DESC, cost_micros);

CREATE INDEX IF NOT EXISTS idx_agent_runs_updated
    ON agent_runs (updated_at_ms DESC);

CREATE INDEX IF NOT EXISTS idx_bg_tasks_started
    ON background_tasks (started_at_ms DESC);

CREATE INDEX IF NOT EXISTS idx_memory_entries_pinned_updated
    ON memory_entries (pinned DESC, updated_at_ms DESC);
";

const REBUILD_AGENT_RUN_CHUNKS_SQL: &str = r"
DROP TABLE IF EXISTS agent_run_chunks_v16;
CREATE TABLE agent_run_chunks_v16 (
    run_id TEXT NOT NULL REFERENCES agent_runs(id) ON DELETE CASCADE,
    kind TEXT NOT NULL,
    seq INTEGER NOT NULL,
    chunk TEXT NOT NULL,
    created_at_ms INTEGER NOT NULL,
    PRIMARY KEY (run_id, kind, seq)
);
INSERT INTO agent_run_chunks_v16 (run_id, kind, seq, chunk, created_at_ms)
    SELECT run_id, kind, seq, chunk, created_at_ms FROM agent_run_chunks;
DROP TABLE agent_run_chunks;
ALTER TABLE agent_run_chunks_v16 RENAME TO agent_run_chunks;
";

const REBUILD_NODES_AU_TRIGGER_SQL: &str = r"
DROP TRIGGER IF EXISTS nodes_au;
CREATE TRIGGER nodes_au AFTER UPDATE OF content ON nodes
WHEN OLD.content IS NOT NEW.content
BEGIN
    INSERT INTO nodes_fts(nodes_fts, rowid, content) VALUES('delete', old.rowid, old.content);
    INSERT INTO nodes_fts(rowid, content) VALUES (new.rowid, new.content);
END;
";

const REBUILD_NODES_TRI_AU_TRIGGER_SQL: &str = r"
DROP TRIGGER IF EXISTS nodes_tri_au;
CREATE TRIGGER nodes_tri_au AFTER UPDATE OF content ON nodes
WHEN OLD.content IS NOT NEW.content
BEGIN
    INSERT INTO nodes_fts_tri(nodes_fts_tri, rowid, content) VALUES('delete', old.rowid, old.content);
    INSERT INTO nodes_fts_tri(rowid, content) VALUES (new.rowid, new.content);
END;
";

/// Applies the idempotent `v15 -> v16` migration inside the caller's `BEGIN IMMEDIATE` transaction.
pub(crate) fn apply_v15_to_v16_tx(tx: &rusqlite::Transaction<'_>) -> BistreResult<()> {
    tx.execute_batch(SCHEMA_V16_COVERING_INDEXES_SQL)
        .map_err(map_sqlite_err)?;
    migrate_agent_run_chunks_to_rowid(tx)?;
    rebuild_guarded_fts_update_triggers(tx)?;
    Ok(())
}

fn migrate_agent_run_chunks_to_rowid(tx: &rusqlite::Transaction<'_>) -> BistreResult<()> {
    let ddl: Option<String> = tx
        .query_row(
            "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'agent_run_chunks'",
            [],
            |row| row.get(0),
        )
        .optional()
        .map_err(map_sqlite_err)?;
    let Some(table_sql) = ddl else {
        tx.execute_batch(
            "CREATE TABLE IF NOT EXISTS agent_run_chunks (
                run_id TEXT NOT NULL REFERENCES agent_runs(id) ON DELETE CASCADE,
                kind TEXT NOT NULL,
                seq INTEGER NOT NULL,
                chunk TEXT NOT NULL,
                created_at_ms INTEGER NOT NULL,
                PRIMARY KEY (run_id, kind, seq)
            );",
        )
        .map_err(map_sqlite_err)?;
        return Ok(());
    };
    if is_without_rowid_ddl(&table_sql) {
        tx.execute_batch(REBUILD_AGENT_RUN_CHUNKS_SQL)
            .map_err(map_sqlite_err)?;
    }
    Ok(())
}

fn is_without_rowid_ddl(ddl: &str) -> bool {
    let tokens: Vec<&str> = ddl
        .split(|c: char| !c.is_ascii_alphanumeric() && c != '_')
        .filter(|tok| !tok.is_empty())
        .collect();
    tokens.windows(2).any(|pair| {
        matches!(pair, [first, second]
            if first.eq_ignore_ascii_case("WITHOUT") && second.eq_ignore_ascii_case("ROWID"))
    })
}

fn rebuild_guarded_fts_update_triggers(tx: &rusqlite::Transaction<'_>) -> BistreResult<()> {
    let fts_stale = tx
        .query_row(
            "SELECT value FROM kv_meta WHERE key = 'search.fts_stale'",
            [],
            |row| row.get::<_, String>(0),
        )
        .optional()
        .map_err(map_sqlite_err)?
        .as_deref()
        == Some("1");
    if fts_stale {
        return Ok(());
    }
    if table_exists(tx, "nodes_fts")? {
        tx.execute_batch(REBUILD_NODES_AU_TRIGGER_SQL)
            .map_err(map_sqlite_err)?;
    }
    if table_exists(tx, "nodes_fts_tri")? {
        tx.execute_batch(REBUILD_NODES_TRI_AU_TRIGGER_SQL)
            .map_err(map_sqlite_err)?;
    }
    Ok(())
}

fn table_exists(tx: &rusqlite::Transaction<'_>, name: &str) -> BistreResult<bool> {
    tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1)",
        [name],
        |row| row.get(0),
    )
    .map_err(map_sqlite_err)
}
