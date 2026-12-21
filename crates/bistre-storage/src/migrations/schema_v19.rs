//! Idempotent `v18 -> v19` SQLite schema Contract migration.
//!
//! Completes the Expand-Contract retirement of Story Studio (removed in v2.0.0, ADR-0022)
//! by dropping the 5 dormant indexes and 10 dormant tables in foreign-key-safe child-first
//! order while preserving all active tables and rows.

use std::path::Path;

use bistre_protocol::BistreResult;
use rusqlite::{Connection, Transaction};

use crate::durability::map_sqlite_err;

/// Schema version immediately preceding the v19 Contract migration.
#[cfg(test)]
pub(crate) const SCHEMA_VERSION_BEFORE_V19: u32 = 18;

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

/// Runs the idempotent `v18 -> v19` migration step when `PRAGMA user_version < 19`.
pub(crate) fn apply_if_needed(conn: &mut Connection, db_path: &Path) -> BistreResult<()> {
    crate::schema::run_tx_migration(conn, db_path, 19, "v18_to_v19", apply_v18_to_v19_tx)
}

/// Applies the idempotent `v18 -> v19` Contract drop inside the caller's `BEGIN IMMEDIATE` tx.
pub(crate) fn apply_v18_to_v19_tx(tx: &Transaction<'_>) -> BistreResult<()> {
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
