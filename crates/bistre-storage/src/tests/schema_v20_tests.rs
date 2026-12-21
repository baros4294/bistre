//! Tests for the `v19 -> v20` Expand migration adding partial index
//! `idx_nodes_attachments_thread_rowid` on `nodes`.

use std::path::Path;

use bistre_protocol::{NodeRole, ThreadMode};
use rusqlite::Connection;
use tempfile::tempdir;

use crate::durability::open_writer_connection;
use crate::schema_v20::NODES_ATTACHMENTS_INDEX_NAME;
use crate::{CURRENT_SCHEMA_VERSION, StorageHandle};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn index_exists(conn: &Connection, name: &str) -> rusqlite::Result<bool> {
    conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = ?1)",
        [name],
        |r| r.get(0),
    )
}

fn assert_integrity_ok(conn: &Connection) -> TestResult {
    let fk_violations: usize = conn
        .prepare("PRAGMA foreign_key_check")?
        .query_map([], |r| r.get::<_, String>(0))?
        .count();
    let quick_check: String = conn.pragma_query_value(None, "quick_check", |r| r.get(0))?;
    assert_eq!(fk_violations, 0);
    assert_eq!(quick_check, "ok");
    Ok(())
}

#[test]
fn fresh_db_reaches_v20_with_nodes_attachments_partial_index() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("fresh_v20.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    assert_eq!(storage.health()?.schema_version, CURRENT_SCHEMA_VERSION);

    let reader = storage.open_reader()?;
    assert!(index_exists(&reader, NODES_ATTACHMENTS_INDEX_NAME)?);
    assert_integrity_ok(&reader)?;
    drop(reader);

    storage.shutdown()?;
    Ok(())
}

fn seed_v19_attachment_fixture(
    db_path: &Path,
) -> Result<(String, String, String), Box<dyn std::error::Error>> {
    let storage = StorageHandle::open(db_path)?;
    let thread = storage.create_thread(None, "Files Chat", ThreadMode::Act, None, None)?;
    storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "plain text".to_owned(),
        None,
    )?;
    storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "wrong case key".to_owned(),
        Some(r#"{"Attachments":[{"id":"ignored"}]}"#.to_owned()),
    )?;
    let n1 = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "first attachment".to_owned(),
        Some(r#"{"attachments":[{"id":"a1","blob_rel_path":"attachments/a1.png"}]}"#.to_owned()),
    )?;
    let n2 = storage.append_node(
        thread.id.clone(),
        Some(n1.id.clone()),
        NodeRole::User,
        "second attachment".to_owned(),
        Some(r#"{"attachments":[{"id":"a2","blob_rel_path":"attachments/a2.png"}]}"#.to_owned()),
    )?;
    storage.shutdown()?;

    // Simulate a v19 database: drop the v20 index and stamp user_version = 19.
    let conn = open_writer_connection(db_path, false)?;
    conn.execute_batch(&format!(
        "DROP INDEX IF EXISTS {NODES_ATTACHMENTS_INDEX_NAME};"
    ))?;
    conn.pragma_update(None, "user_version", CURRENT_SCHEMA_VERSION - 1)?;
    Ok((thread.id, n1.id, n2.id))
}

#[test]
fn v19_db_upgrades_to_v20_creating_partial_index_and_preserving_attachment_queries() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("upgrade_v19.sqlite");
    let (thread_id, first_att_id, second_att_id) = seed_v19_attachment_fixture(&db_path)?;

    let upgraded = StorageHandle::open(&db_path)?;
    assert_eq!(upgraded.health()?.schema_version, CURRENT_SCHEMA_VERSION);
    assert!(
        std::fs::metadata(dir.path().join(format!(
            "upgrade_v19.sqlite.pre-v{CURRENT_SCHEMA_VERSION}.bak"
        )))
        .is_ok()
    );

    let reader = upgraded.open_reader()?;
    assert!(index_exists(&reader, NODES_ATTACHMENTS_INDEX_NAME)?);
    assert_integrity_ok(&reader)?;
    drop(reader);

    let with_files = upgraded.list_nodes_with_files(&thread_id, 10)?;
    let file_ids: Vec<&str> = with_files.iter().map(|n| n.id.as_str()).collect();
    assert_eq!(
        file_ids,
        vec![second_att_id.as_str(), first_att_id.as_str()]
    );
    assert_eq!(
        upgraded
            .list_thread_attachment_meta_jsons(&thread_id)?
            .len(),
        2
    );
    assert_eq!(
        upgraded
            .collect_live_attachment_refs()?
            .node_meta_jsons
            .len(),
        2
    );
    assert_eq!(
        upgraded.collect_live_storage_refs()?.node_meta_jsons.len(),
        2
    );

    upgraded.shutdown()?;
    Ok(())
}

#[test]
fn v19_to_v20_migration_is_idempotent_when_index_already_exists() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("idempotent_v20.sqlite");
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
    assert!(index_exists(&reader, NODES_ATTACHMENTS_INDEX_NAME)?);
    assert_integrity_ok(&reader)?;
    drop(reader);
    reopened.shutdown()?;
    Ok(())
}

#[test]
fn check_schema_version_handles_below_exact_and_above_current_boundaries() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("boundary.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.shutdown()?;
    }

    let conn = open_writer_connection(&db_path, false)?;
    assert_eq!(crate::schema::check_schema_version(&conn)?, None);

    let prev = CURRENT_SCHEMA_VERSION - 1;
    conn.pragma_update(None, "user_version", prev)?;
    assert_eq!(crate::schema::check_schema_version(&conn)?, Some(prev));

    conn.pragma_update(None, "user_version", CURRENT_SCHEMA_VERSION + 1)?;
    let err = crate::schema::check_schema_version(&conn)
        .err()
        .ok_or("expected downgrade error above current version")?;
    assert_eq!(
        crate::durability::classify_storage_error(&err),
        crate::durability::StorageErrorKind::StorageDowngradeUnsupported
    );

    conn.pragma_update(None, "user_version", CURRENT_SCHEMA_VERSION)?;
    drop(conn);

    // Reopening at exact CURRENT_SCHEMA_VERSION must not trigger a pre-migration backup.
    let reopened = StorageHandle::open(&db_path)?;
    assert_eq!(reopened.health()?.schema_version, CURRENT_SCHEMA_VERSION);
    let has_bak = std::fs::read_dir(dir.path())?
        .flatten()
        .any(|e| e.file_name().to_string_lossy().ends_with(".bak"));
    assert!(!has_bak);
    reopened.shutdown()?;
    Ok(())
}

#[test]
fn apply_migration_step_11_adds_workspace_instructions_column() -> TestResult {
    use crate::schema::{apply_migration_step, table_has_column};
    let mut conn = Connection::open_in_memory()?;
    conn.execute_batch(
        "CREATE TABLE workspaces (id TEXT PRIMARY KEY, name TEXT NOT NULL, created_at_ms INTEGER NOT NULL);",
    )?;
    let tx = conn.transaction()?;
    assert!(!table_has_column(&tx, "workspaces", "instructions")?);
    apply_migration_step(&tx, 11)?;
    assert!(table_has_column(&tx, "workspaces", "instructions")?);
    tx.commit()?;
    Ok(())
}
