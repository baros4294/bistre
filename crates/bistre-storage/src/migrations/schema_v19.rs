//! Unified atomic idempotent `v18 -> v19` SQLite schema migration.
//!
//! Executes all Phase 4 storage upgrades in one `BEGIN IMMEDIATE` transaction protected by
//! `StorageHandle::open`'s `.pre-v19.bak` backup:
//! - (a) Worktree subagent columns on `agent_runs` (reusing v6 `worktree_path`), isolated child
//!   transcript table (`subagent_transcript_nodes`), durable FIFO `subagent_mailbox`, and
//!   `tool_execution_intents` `ON DELETE CASCADE` (`A-020`, `A-072`, `R2-S6`).
//! - (b) Contract drop of the 5 dormant Story Studio indexes and 10 dormant tables (`A-019`).
//! - (c) `memory_entries_fts` FTS5 BM25 virtual table + triggers (`A-007`).

use bistre_protocol::BistreResult;
use rusqlite::{OptionalExtension, Transaction};

use crate::durability::map_sqlite_err;
use crate::schema::add_column_if_missing;

/// Dormant Story Studio indexes retired by Schema v19.
pub(crate) const RETIRED_STORY_INDEXES: [&str; 5] = [
    "idx_story_entries_book",
    "idx_story_progressions_entry",
    "idx_story_chapters_thread",
    "idx_story_scenes_chapter",
    "idx_story_snapshots_entity",
];

/// Dormant Story Studio tables retired by Schema v19 in foreign-key-safe child-first order.
pub(crate) const RETIRED_STORY_TABLES: [&str; 10] = [
    "story_scenes",
    "story_chapters",
    "story_progressions",
    "story_entries",
    "story_books",
    "story_thread_state",
    "story_snapshots",
    "character_cards",
    "user_personas",
    "regex_rules",
];

const SCHEMA_V19_SUBAGENT_TABLES_SQL: &str = r"
CREATE INDEX IF NOT EXISTS idx_agent_runs_sub_run_id
    ON agent_runs (sub_run_id) WHERE sub_run_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS subagent_transcript_nodes (
    rowid INTEGER PRIMARY KEY,
    id TEXT UNIQUE NOT NULL,
    sub_run_id TEXT NOT NULL REFERENCES agent_runs(id) ON DELETE CASCADE,
    thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
    role TEXT NOT NULL,
    content TEXT NOT NULL,
    provider_meta_json TEXT,
    created_at_ms INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_subagent_transcript_run
    ON subagent_transcript_nodes (sub_run_id, rowid ASC);
CREATE INDEX IF NOT EXISTS idx_subagent_transcript_thread
    ON subagent_transcript_nodes (thread_id, rowid ASC);

CREATE TABLE IF NOT EXISTS subagent_mailbox (
    id TEXT PRIMARY KEY,
    sub_run_id TEXT NOT NULL REFERENCES agent_runs(id) ON DELETE CASCADE,
    seq INTEGER NOT NULL,
    sender TEXT NOT NULL CHECK (sender IN ('user', 'parent')),
    delivery_mode TEXT NOT NULL CHECK (delivery_mode IN ('next_step', 'interrupt', 'continue')),
    content TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    consumed_at INTEGER,
    consumed_by_step INTEGER,
    UNIQUE (sub_run_id, seq)
);

CREATE INDEX IF NOT EXISTS idx_subagent_mailbox_pending
    ON subagent_mailbox (sub_run_id, consumed_at, seq ASC);
";

const REBUILD_TOOL_EXECUTION_INTENTS_CASCADE_SQL: &str = r"
DELETE FROM tool_execution_intents
    WHERE run_id NOT IN (SELECT id FROM agent_runs);
DROP TABLE IF EXISTS tool_execution_intents_v19;
CREATE TABLE tool_execution_intents_v19 (
    run_id TEXT NOT NULL REFERENCES agent_runs(id) ON DELETE CASCADE,
    tool_call_id TEXT NOT NULL,
    idempotency_key TEXT NOT NULL,
    replay_safe INTEGER NOT NULL DEFAULT 0,
    state TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL,
    PRIMARY KEY (run_id, tool_call_id)
);
INSERT INTO tool_execution_intents_v19
    (run_id, tool_call_id, idempotency_key, replay_safe, state, updated_at_ms)
SELECT run_id, tool_call_id, idempotency_key, replay_safe, state, updated_at_ms
    FROM tool_execution_intents;
DROP TABLE tool_execution_intents;
ALTER TABLE tool_execution_intents_v19 RENAME TO tool_execution_intents;
CREATE INDEX IF NOT EXISTS idx_tool_execution_intents_state
    ON tool_execution_intents (state, updated_at_ms);
";

pub(crate) const MEMORY_FTS_TRIGGERS_SQL: &str = r"
CREATE TRIGGER IF NOT EXISTS memory_entries_ai AFTER INSERT ON memory_entries BEGIN
    INSERT INTO memory_entries_fts(rowid, key, content) VALUES (new.rowid, new.key, new.content);
END;
CREATE TRIGGER IF NOT EXISTS memory_entries_ad AFTER DELETE ON memory_entries BEGIN
    INSERT INTO memory_entries_fts(memory_entries_fts, rowid, key, content)
        VALUES('delete', old.rowid, old.key, old.content);
END;
CREATE TRIGGER IF NOT EXISTS memory_entries_au AFTER UPDATE OF key, content ON memory_entries
WHEN OLD.key IS NOT NEW.key OR OLD.content IS NOT NEW.content
BEGIN
    INSERT INTO memory_entries_fts(memory_entries_fts, rowid, key, content)
        VALUES('delete', old.rowid, old.key, old.content);
    INSERT INTO memory_entries_fts(rowid, key, content) VALUES (new.rowid, new.key, new.content);
END;
";

const SCHEMA_V19_MEMORY_FTS_SQL: &str = r"
CREATE VIRTUAL TABLE IF NOT EXISTS memory_entries_fts USING fts5(
    key,
    content,
    content='memory_entries',
    content_rowid='rowid',
    tokenize='unicode61'
);
";

/// Applies the unified idempotent `v18 -> v19` migration inside the caller's `BEGIN IMMEDIATE` tx.
pub(crate) fn apply_v18_to_v19_tx(tx: &Transaction<'_>) -> BistreResult<()> {
    apply_subagent_schema_v19(tx)?;
    ensure_tool_execution_intents_cascade(tx)?;
    drop_retired_story_tables(tx)?;
    apply_memory_fts_v19(tx)?;
    Ok(())
}

fn apply_subagent_schema_v19(tx: &Transaction<'_>) -> BistreResult<()> {
    // Reuse existing `agent_runs.worktree_path` (added in v6); only add new subagent columns.
    add_column_if_missing(
        tx,
        "agent_runs",
        "spawn_depth",
        "ALTER TABLE agent_runs ADD COLUMN spawn_depth INTEGER NOT NULL DEFAULT 0",
    )?;
    add_column_if_missing(
        tx,
        "agent_runs",
        "sub_run_id",
        "ALTER TABLE agent_runs ADD COLUMN sub_run_id TEXT",
    )?;
    add_column_if_missing(
        tx,
        "agent_runs",
        "worktree_owner",
        "ALTER TABLE agent_runs ADD COLUMN worktree_owner TEXT CHECK (worktree_owner IS NULL OR worktree_owner IN ('cron', 'subagent'))",
    )?;
    add_column_if_missing(
        tx,
        "agent_runs",
        "held_by",
        "ALTER TABLE agent_runs ADD COLUMN held_by TEXT CHECK (held_by IS NULL OR held_by IN ('user', 'parent', 'system'))",
    )?;
    add_column_if_missing(
        tx,
        "agent_runs",
        "stop_reason",
        "ALTER TABLE agent_runs ADD COLUMN stop_reason TEXT",
    )?;
    tx.execute_batch(SCHEMA_V19_SUBAGENT_TABLES_SQL)
        .map_err(map_sqlite_err)
}

fn ensure_tool_execution_intents_cascade(tx: &Transaction<'_>) -> BistreResult<()> {
    let ddl: Option<String> = tx
        .query_row(
            "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'tool_execution_intents'",
            [],
            |row| row.get(0),
        )
        .optional()
        .map_err(map_sqlite_err)?;
    let needs_rebuild = ddl
        .as_deref()
        .is_some_and(|sql| !sql.to_ascii_uppercase().contains("ON DELETE CASCADE"));
    if needs_rebuild {
        tx.execute_batch(REBUILD_TOOL_EXECUTION_INTENTS_CASCADE_SQL)
            .map_err(map_sqlite_err)?;
    }
    Ok(())
}

fn drop_retired_story_tables(tx: &Transaction<'_>) -> BistreResult<()> {
    for index in RETIRED_STORY_INDEXES {
        tx.execute_batch(&format!("DROP INDEX IF EXISTS {index};"))
            .map_err(map_sqlite_err)?;
    }
    for table in RETIRED_STORY_TABLES {
        tx.execute_batch(&format!("DROP TABLE IF EXISTS {table};"))
            .map_err(map_sqlite_err)?;
    }
    Ok(())
}

fn apply_memory_fts_v19(tx: &Transaction<'_>) -> BistreResult<()> {
    tx.execute_batch(SCHEMA_V19_MEMORY_FTS_SQL)
        .map_err(map_sqlite_err)?;
    tx.execute_batch(MEMORY_FTS_TRIGGERS_SQL)
        .map_err(map_sqlite_err)?;
    tx.execute_batch("INSERT INTO memory_entries_fts(memory_entries_fts) VALUES('rebuild');")
        .map_err(map_sqlite_err)?;
    Ok(())
}
