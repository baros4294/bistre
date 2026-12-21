//! Tests for the `v18 -> v19` Contract migration dropping dormant v7 Story Studio tables
//! and indexes, fresh DB initialization, idempotency, and `reset_user_settings_tables`.

use bistre_protocol::ThreadMode;
use rusqlite::Connection;
use tempfile::tempdir;

use crate::durability::open_writer_connection;
use crate::schema_v19::{RETIRED_STORY_INDEXES, RETIRED_STORY_TABLES};
use crate::{CURRENT_SCHEMA_VERSION, StorageHandle};

type TestResult = Result<(), Box<dyn std::error::Error>>;

const SEED_LEGACY_STORY_DDL: &str = r"
CREATE TABLE IF NOT EXISTS character_cards (
    id TEXT PRIMARY KEY NOT NULL,
    name TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS user_personas (
    id TEXT PRIMARY KEY NOT NULL,
    name TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS story_books (
    id TEXT PRIMARY KEY NOT NULL,
    name TEXT NOT NULL,
    created_at_ms INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS story_entries (
    id TEXT PRIMARY KEY NOT NULL,
    book_id TEXT NOT NULL DEFAULT 'default_book',
    name TEXT NOT NULL,
    insertion_order INTEGER NOT NULL DEFAULT 100,
    updated_at_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_story_entries_book
    ON story_entries (book_id, insertion_order ASC);
CREATE TABLE IF NOT EXISTS story_progressions (
    id TEXT PRIMARY KEY NOT NULL,
    entry_id TEXT NOT NULL REFERENCES story_entries(id) ON DELETE CASCADE,
    chapter_order INTEGER NOT NULL DEFAULT 1,
    scene_order INTEGER NOT NULL DEFAULT 0,
    delta_text TEXT NOT NULL,
    created_at_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_story_progressions_entry
    ON story_progressions (entry_id, chapter_order ASC, scene_order ASC);
CREATE TABLE IF NOT EXISTS story_chapters (
    id TEXT PRIMARY KEY NOT NULL,
    thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
    order_index INTEGER NOT NULL DEFAULT 1,
    title TEXT NOT NULL,
    created_at_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_story_chapters_thread
    ON story_chapters (thread_id, order_index ASC);
CREATE TABLE IF NOT EXISTS story_scenes (
    id TEXT PRIMARY KEY NOT NULL,
    chapter_id TEXT NOT NULL REFERENCES story_chapters(id) ON DELETE CASCADE,
    order_index INTEGER NOT NULL DEFAULT 1,
    title TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_story_scenes_chapter
    ON story_scenes (chapter_id, order_index ASC);
CREATE TABLE IF NOT EXISTS story_thread_state (
    thread_id TEXT PRIMARY KEY NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
    updated_at_ms INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS regex_rules (
    id TEXT PRIMARY KEY NOT NULL,
    name TEXT NOT NULL,
    pattern TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS story_snapshots (
    id TEXT PRIMARY KEY NOT NULL,
    entity_type TEXT NOT NULL,
    entity_id TEXT NOT NULL,
    snapshot_json TEXT NOT NULL,
    created_at_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_story_snapshots_entity
    ON story_snapshots (entity_type, entity_id, created_at_ms DESC);
";

fn count_present_objects(conn: &Connection, kind: &str, names: &[&str]) -> rusqlite::Result<usize> {
    let mut present = 0;
    for name in names {
        let exists: bool = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = ?1 AND name = ?2)",
            [kind, *name],
            |r| r.get(0),
        )?;
        if exists {
            present += 1;
        }
    }
    Ok(present)
}

#[test]
fn fresh_db_reaches_v19_without_story_studio_tables_and_resets_settings() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("fresh_v19.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    assert_eq!(storage.health()?.schema_version, CURRENT_SCHEMA_VERSION);

    let reader = storage.open_reader()?;
    assert_eq!(
        count_present_objects(&reader, "table", &RETIRED_STORY_TABLES)?,
        0
    );
    assert_eq!(
        count_present_objects(&reader, "index", &RETIRED_STORY_INDEXES)?,
        0
    );
    drop(reader);

    let _reset = storage.reset_user_settings_tables()?;
    storage.shutdown()?;
    Ok(())
}

#[test]
fn v18_db_with_story_studio_tables_upgrades_to_v19_preserving_threads() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("upgrade_v18.sqlite");
    let thread_id = {
        let storage = StorageHandle::open(&db_path)?;
        let thread = storage.create_thread(None, "Preserved Chat", ThreadMode::Act, None, None)?;
        storage.shutdown()?;
        thread.id
    };

    {
        let conn = open_writer_connection(&db_path, false)?;
        conn.pragma_update(None, "foreign_keys", "ON")?;
        conn.execute_batch(SEED_LEGACY_STORY_DDL)?;
        conn.execute(
            "INSERT INTO story_books (id, name, created_at_ms) VALUES ('default_book', 'Book', 0)",
            [],
        )?;
        conn.execute(
            "INSERT INTO story_entries (id, book_id, name, updated_at_ms) VALUES ('e1', 'default_book', 'Entry', 1)",
            [],
        )?;
        conn.execute(
            "INSERT INTO story_progressions (id, entry_id, delta_text, created_at_ms) VALUES ('p1', 'e1', 'delta', 1)",
            [],
        )?;
        conn.execute(
            "INSERT INTO story_chapters (id, thread_id, title, created_at_ms) VALUES ('ch1', ?1, 'Ch 1', 1)",
            [&thread_id],
        )?;
        conn.execute(
            "INSERT INTO story_scenes (id, chapter_id, title, updated_at_ms) VALUES ('sc1', 'ch1', 'Scene 1', 1)",
            [],
        )?;
        conn.execute(
            "INSERT INTO story_thread_state (thread_id, updated_at_ms) VALUES (?1, 1)",
            [&thread_id],
        )?;
        conn.pragma_update(None, "user_version", CURRENT_SCHEMA_VERSION - 1)?;
    }

    let upgraded = StorageHandle::open(&db_path)?;
    assert_eq!(upgraded.health()?.schema_version, CURRENT_SCHEMA_VERSION);
    assert!(
        std::fs::metadata(dir.path().join(format!(
            "upgrade_v18.sqlite.pre-v{CURRENT_SCHEMA_VERSION}.bak"
        )))
        .is_ok()
    );

    let reader = upgraded.open_reader()?;
    assert_eq!(
        count_present_objects(&reader, "table", &RETIRED_STORY_TABLES)?,
        0
    );
    assert_eq!(
        count_present_objects(&reader, "index", &RETIRED_STORY_INDEXES)?,
        0
    );
    let fk_violations: usize = reader
        .prepare("PRAGMA foreign_key_check")?
        .query_map([], |r| r.get::<_, String>(0))?
        .count();
    let quick_check: String = reader.pragma_query_value(None, "quick_check", |r| r.get(0))?;
    assert_eq!(fk_violations, 0);
    assert_eq!(quick_check, "ok");
    drop(reader);

    let kept = upgraded.get_thread(&thread_id)?.ok_or("missing thread")?;
    assert_eq!(kept.title, "Preserved Chat");
    let _reset = upgraded.reset_user_settings_tables()?;
    assert!(upgraded.get_thread(&thread_id)?.is_some());
    upgraded.shutdown()?;
    Ok(())
}

#[test]
fn v18_to_v19_upgrades_tool_execution_intents_to_on_delete_cascade() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("upgrade_intents_v18.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.shutdown()?;
    }
    {
        let conn = open_writer_connection(&db_path, false)?;
        conn.execute_batch(
            "DROP TABLE tool_execution_intents;
             CREATE TABLE tool_execution_intents (
                 run_id TEXT NOT NULL REFERENCES agent_runs(id),
                 tool_call_id TEXT NOT NULL,
                 idempotency_key TEXT NOT NULL,
                 replay_safe INTEGER NOT NULL DEFAULT 0,
                 state TEXT NOT NULL,
                 updated_at_ms INTEGER NOT NULL,
                 PRIMARY KEY (run_id, tool_call_id)
             );",
        )?;
        conn.pragma_update(None, "user_version", CURRENT_SCHEMA_VERSION - 1)?;
    }

    let upgraded = StorageHandle::open(&db_path)?;
    let reader = upgraded.open_reader()?;
    let intents_ddl: String = reader.query_row(
        "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'tool_execution_intents'",
        [],
        |r| r.get(0),
    )?;
    assert!(
        intents_ddl
            .to_ascii_uppercase()
            .contains("ON DELETE CASCADE")
    );
    drop(reader);
    upgraded.shutdown()?;
    Ok(())
}

#[test]
fn v18_to_v19_migration_is_idempotent_when_tables_already_absent() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("idempotent_v19.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.shutdown()?;
    }
    {
        let conn = open_writer_connection(&db_path, false)?;
        conn.pragma_update(None, "user_version", CURRENT_SCHEMA_VERSION - 1)?;
    }

    let reopened = StorageHandle::open(&db_path)?;
    assert_eq!(reopened.health()?.schema_version, CURRENT_SCHEMA_VERSION);
    let reader = reopened.open_reader()?;
    assert_eq!(
        count_present_objects(&reader, "table", &RETIRED_STORY_TABLES)?,
        0
    );
    assert_eq!(
        count_present_objects(&reader, "index", &RETIRED_STORY_INDEXES)?,
        0
    );
    drop(reader);
    reopened.shutdown()?;
    Ok(())
}
