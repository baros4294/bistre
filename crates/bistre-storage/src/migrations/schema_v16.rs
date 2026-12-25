//! Idempotent `v15 -> v16` SQLite schema migration:
//! - Adds 5 covering indexes (`wallet_ledger(thread_id, cost_micros)`,
//!   `wallet_ledger(created_at_ms DESC, cost_micros)`, `agent_runs(updated_at_ms DESC)`,
//!   `background_tasks(started_at_ms DESC)`, `memory_entries(pinned DESC, updated_at_ms DESC)`).
//! - Recreates `agent_run_chunks` as a standard rowid-backed table preserving all existing rows.
//! - Rebuilds FTS5 `UPDATE` triggers (`nodes_au`, `nodes_tri_au`) guarded with
//!   `WHEN OLD.content IS NOT NEW.content`.

use bistre_protocol::BistreResult;

use crate::durability::exec_batch;

const SCHEMA_V16_COVERING_INDEXES_SQL: &str = "CREATE INDEX IF NOT EXISTS idx_wallet_ledger_thread_cost ON wallet_ledger (thread_id, cost_micros); CREATE INDEX IF NOT EXISTS idx_wallet_ledger_created_cost ON wallet_ledger (created_at_ms DESC, cost_micros); CREATE INDEX IF NOT EXISTS idx_agent_runs_updated ON agent_runs (updated_at_ms DESC); CREATE INDEX IF NOT EXISTS idx_bg_tasks_started ON background_tasks (started_at_ms DESC); CREATE INDEX IF NOT EXISTS idx_memory_entries_pinned_updated ON memory_entries (pinned DESC, updated_at_ms DESC);";

const REBUILD_AGENT_RUN_CHUNKS_SQL: &str = "DROP TABLE IF EXISTS agent_run_chunks_v16; CREATE TABLE agent_run_chunks_v16 (run_id TEXT NOT NULL REFERENCES agent_runs(id) ON DELETE CASCADE, kind TEXT NOT NULL DEFAULT 'text', seq INTEGER NOT NULL, chunk TEXT NOT NULL, created_at_ms INTEGER NOT NULL, PRIMARY KEY (run_id, kind, seq)); INSERT INTO agent_run_chunks_v16 (run_id, kind, seq, chunk, created_at_ms) SELECT run_id, kind, seq, chunk, created_at_ms FROM agent_run_chunks; DROP TABLE agent_run_chunks; ALTER TABLE agent_run_chunks_v16 RENAME TO agent_run_chunks;";

const REBUILD_NODES_AU_TRIGGER_SQL: &str = "DROP TRIGGER IF EXISTS nodes_au; CREATE TRIGGER nodes_au AFTER UPDATE OF content ON nodes WHEN OLD.content IS NOT NEW.content BEGIN INSERT INTO nodes_fts(nodes_fts, rowid, content) VALUES('delete', old.rowid, old.content); INSERT INTO nodes_fts(rowid, content) VALUES (new.rowid, new.content); END;";

const REBUILD_NODES_TRI_AU_TRIGGER_SQL: &str = "DROP TRIGGER IF EXISTS nodes_tri_au; CREATE TRIGGER nodes_tri_au AFTER UPDATE OF content ON nodes WHEN OLD.content IS NOT NEW.content BEGIN INSERT INTO nodes_fts_tri(nodes_fts_tri, rowid, content) VALUES('delete', old.rowid, old.content); INSERT INTO nodes_fts_tri(rowid, content) VALUES (new.rowid, new.content); END;";

/// Applies the idempotent `v15 -> v16` migration inside the caller's `BEGIN IMMEDIATE` transaction.
pub(crate) fn apply_v15_to_v16_tx(tx: &rusqlite::Transaction<'_>) -> BistreResult<()> {
    exec_batch(tx, SCHEMA_V16_COVERING_INDEXES_SQL)?;
    let ddl: Option<String> = crate::query_opt(
        tx,
        "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'agent_run_chunks'",
        [],
        |row| row.get(0),
    )?;
    match ddl {
        None => exec_batch(
            tx,
            "CREATE TABLE IF NOT EXISTS agent_run_chunks (run_id TEXT NOT NULL REFERENCES agent_runs(id) ON DELETE CASCADE, kind TEXT NOT NULL, seq INTEGER NOT NULL, chunk TEXT NOT NULL, created_at_ms INTEGER NOT NULL, PRIMARY KEY (run_id, kind, seq));",
        )?,
        Some(sql) if is_without_rowid_ddl(&sql) => exec_batch(tx, REBUILD_AGENT_RUN_CHUNKS_SQL)?,
        Some(_) => {}
    }
    if crate::boot_snapshot::get_kv_meta_on(tx, "search.fts_stale")?.as_deref() == Some("1") {
        return Ok(());
    }
    for (table, sql) in [
        ("nodes_fts", REBUILD_NODES_AU_TRIGGER_SQL),
        ("nodes_fts_tri", REBUILD_NODES_TRI_AU_TRIGGER_SQL),
    ] {
        if crate::durability::fts_table_exists(tx, table)? {
            exec_batch(tx, sql)?;
        }
    }
    Ok(())
}

fn is_without_rowid_ddl(ddl: &str) -> bool {
    let toks: Vec<&str> = ddl
        .split(|c: char| !c.is_ascii_alphanumeric() && c != '_')
        .filter(|t| !t.is_empty())
        .collect();
    toks.windows(2).any(|p| {
        matches!(p, [a, b] if a.eq_ignore_ascii_case("WITHOUT") && b.eq_ignore_ascii_case("ROWID"))
    })
}
