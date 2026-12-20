//! Idempotent `v18 -> v19` SQLite schema Contract migration.
//!
//! Completes the Expand-Contract retirement of Story Studio (removed in v2.0.0, ADR-0022)
//! by dropping the 5 dormant indexes and 10 dormant tables in foreign-key-safe child-first
//! order while preserving all active tables and rows.

use std::path::Path;

use bistre_protocol::BistreResult;
use rusqlite::{Connection, Transaction};

use crate::durability::map_sqlite_err;

const SCHEMA_V19_CONTRACT_SQL: &str = r"
DROP INDEX IF EXISTS idx_story_entries_book;
DROP INDEX IF EXISTS idx_story_progressions_entry;
DROP INDEX IF EXISTS idx_story_chapters_thread;
DROP INDEX IF EXISTS idx_story_scenes_chapter;
DROP INDEX IF EXISTS idx_story_snapshots_entity;

DROP TABLE IF EXISTS story_scenes;
DROP TABLE IF EXISTS story_chapters;
DROP TABLE IF EXISTS story_progressions;
DROP TABLE IF EXISTS story_entries;
DROP TABLE IF EXISTS story_books;
DROP TABLE IF EXISTS story_thread_state;
DROP TABLE IF EXISTS story_snapshots;
DROP TABLE IF EXISTS character_cards;
DROP TABLE IF EXISTS user_personas;
DROP TABLE IF EXISTS regex_rules;
";

/// Runs the idempotent `v18 -> v19` migration step when `current_v < 19`.
pub(crate) fn apply_if_needed(
    conn: &mut Connection,
    db_path: &Path,
    current_v: u32,
) -> BistreResult<()> {
    if current_v < 19 {
        crate::schema::run_tx_migration(conn, db_path, 19, "v18_to_v19", apply_v18_to_v19_tx)?;
    }
    Ok(())
}

/// Applies the idempotent `v18 -> v19` Contract drop inside the caller's `BEGIN IMMEDIATE` tx.
pub(crate) fn apply_v18_to_v19_tx(tx: &Transaction<'_>) -> BistreResult<()> {
    tx.execute_batch(SCHEMA_V19_CONTRACT_SQL)
        .map_err(map_sqlite_err)
}
