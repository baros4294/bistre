//! Unit and integration tests for validated SQLite database restore.

use super::super::*;

#[test]
fn restore_database_replaces_live_data_and_writes_safety_snapshot()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    let storage = StorageHandle::open(&db_path)?;

    let t1 = storage.create_thread(None, "Before Backup", ThreadMode::Act, None, None)?;
    storage.append_node(
        t1.id.clone(),
        None,
        NodeRole::User,
        "saved message".to_owned(),
        None,
    )?;

    let backup_path = dir.path().join("backup.sqlite3");
    storage.backup_database(&backup_path)?;

    let t2 = storage.create_thread(None, "After Backup", ThreadMode::Act, None, None)?;
    storage.append_node(
        t2.id.clone(),
        None,
        NodeRole::User,
        "newer message".to_owned(),
        None,
    )?;
    assert_eq!(storage.list_threads(None)?.len(), 2);

    let report = storage.restore_database(&backup_path)?;
    assert_eq!(report.schema_version, CURRENT_SCHEMA_VERSION);
    assert_eq!(report.thread_count, 1);
    assert!(
        std::fs::symlink_metadata(&report.safety_backup_path).is_ok(),
        "pre-restore safety snapshot must exist"
    );

    let threads = storage.list_threads(None)?;
    assert_eq!(threads.len(), 1);
    assert_eq!(
        threads.first().map(|t| t.title.as_str()),
        Some("Before Backup")
    );
    let nodes = storage.list_nodes(&t1.id)?;
    assert_eq!(nodes.len(), 1);
    assert_eq!(
        nodes.first().map(|n| n.content.as_str()),
        Some("saved message")
    );
    Ok(())
}

#[test]
fn restore_rejects_corrupt_non_sqlite_and_future_schema_without_altering_live_db()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let live_thread = storage.create_thread(None, "Live Thread", ThreadMode::Act, None, None)?;

    // 1. Non-SQLite file
    let bad_file = dir.path().join("not-a-db.sqlite3");
    bistre_protocol::atomic_write_bytes(&bad_file, &[b'X'; 512])?;
    assert!(storage.restore_database(&bad_file).is_err());

    // 2. Empty non-Bistre SQLite DB (user_version == 0)
    let empty_sqlite = dir.path().join("empty.sqlite3");
    let empty_conn = Connection::open(&empty_sqlite)?;
    empty_conn.execute_batch("CREATE TABLE random_stuff (id INTEGER PRIMARY KEY);")?;
    drop(empty_conn);
    assert!(storage.restore_database(&empty_sqlite).is_err());

    // 3. Future-schema backup (user_version > CURRENT_SCHEMA_VERSION)
    let future_backup = dir.path().join("future.sqlite3");
    storage.backup_database(&future_backup)?;
    let future_conn = Connection::open(&future_backup)?;
    future_conn.pragma_update(None, "user_version", CURRENT_SCHEMA_VERSION + 5)?;
    drop(future_conn);
    let future_err = storage.restore_database(&future_backup);
    assert!(future_err.is_err());
    if let Err(err) = future_err {
        assert!(
            err.detail_code
                .as_deref()
                .is_some_and(|code| code.starts_with(STORAGE_DETAIL_DOWNGRADE_UNSUPPORTED))
        );
    }

    // Active database remains completely intact.
    let threads = storage.list_threads(None)?;
    assert_eq!(threads.len(), 1);
    assert_eq!(
        threads.first().map(|t| t.id.as_str()),
        Some(live_thread.id.as_str())
    );
    Ok(())
}

#[test]
fn restore_migrates_older_schema_backup_additively() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let thread = storage.create_thread(None, "Migrated Thread", ThreadMode::Act, None, None)?;

    let older_backup = dir.path().join("older.sqlite3");
    storage.backup_database(&older_backup)?;
    // Simulate an older schema version (CURRENT_SCHEMA_VERSION - 1) so restore runs additive migrations.
    let conn = Connection::open(&older_backup)?;
    conn.pragma_update(None, "user_version", CURRENT_SCHEMA_VERSION - 1)?;
    drop(conn);

    storage.delete_thread(thread.id.clone())?;
    assert_eq!(storage.list_threads(None)?.len(), 0);

    let report = storage.restore_database(&older_backup)?;
    assert_eq!(report.schema_version, CURRENT_SCHEMA_VERSION);
    assert_eq!(storage.list_threads(None)?.len(), 1);
    Ok(())
}
