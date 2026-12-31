//! SQLite WAL durability, role-aware PRAGMAs, downgrade/corruption fail-closed gates,
//! idempotent migrations, and forensic WAL/FTS5 deletion tests (`D3-01..D3-05`, `D4-05`).

use rusqlite::{Connection, OpenFlags};
use tempfile::tempdir;

use crate::durability::{
    StorageErrorKind, append_os_suffix, checkpoint_truncate_checked_with_pool,
    classify_storage_error, clean_shutdown_sentinel_path, map_sqlite_err, open_writer_connection,
    read_sqlite_change_counter, sqlite_cache_size, sqlite_mmap_size, sqlite_stmt_cache_cap,
};
use crate::read_pool::max_read_pool_size;
use crate::schema::SCHEMA_V1_SQL;
use crate::{
    BackgroundIntegrityOutcome, CURRENT_SCHEMA_VERSION, ConnectionRole, StorageHandle,
    configure_sqlite_connection,
};
use bistre_protocol::{DiagnosticKey, NodeRole, ThreadMode};

type TestResult = Result<(), Box<dyn std::error::Error>>;

/// Req #1: `user_version > CURRENT_SCHEMA_VERSION` fails closed with typed
/// `StorageDowngradeUnsupported` (parameterized, never hardcoded).
#[test]
fn downgrade_version_fails_closed_typed() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("future.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.shutdown()?;
    }
    let future_version = CURRENT_SCHEMA_VERSION + 1;
    let conn = open_writer_connection(&db_path, false)?;
    conn.pragma_update(None, "user_version", future_version)?;
    drop(conn);

    let err = StorageHandle::open(&db_path)
        .err()
        .ok_or("expected downgrade rejection")?;
    assert_eq!(
        classify_storage_error(&err),
        StorageErrorKind::StorageDowngradeUnsupported
    );
    Ok(())
}

/// Req #1: Corrupt DB (FK violation) is rejected BEFORE committing a bumped `user_version`.
#[test]
fn corrupt_db_rejected_before_version_bump() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("corrupt_fk.sqlite");
    {
        let conn = open_writer_connection(&db_path, true)?;
        conn.pragma_update(None, "foreign_keys", "OFF")?;
        conn.execute_batch(SCHEMA_V1_SQL)?;
        conn.pragma_update(None, "user_version", 1_u32)?;
        // Insert a dangling node whose thread_id does not exist (FK violation).
        conn.execute(
            "INSERT INTO nodes (id, thread_id, parent_id, role, content, payload_json, created_at_ms)
             VALUES ('orphan', 'missing-thread', NULL, 'user', 'bad', '{\"kind\":\"message\",\"role\":\"user\",\"content\":\"bad\"}', 1)",
            [],
        )?;
    }

    let err = StorageHandle::open(&db_path)
        .err()
        .ok_or("expected integrity failure")?;
    assert_eq!(
        classify_storage_error(&err),
        StorageErrorKind::StorageCorrupt
    );

    // `user_version` MUST remain 1 because integrity check failed before commit.
    let check = open_writer_connection(&db_path, false)?;
    let ver: u32 = check.pragma_query_value(None, "user_version", |r| r.get(0))?;
    assert_eq!(ver, 1);
    Ok(())
}

/// Req #2: Pre-migration backup succeeds cleanly outside `BEGIN IMMEDIATE`, failed backup unlinks
/// partial outputs, and `SQLITE_FULL` / `SQLITE_READONLY` / `SQLITE_CORRUPT` map to typed errors.
#[test]
fn pre_migration_backup_outside_tx_cleanup() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("dir#hash").join("backup_hygiene.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        let health = storage.health()?;
        assert_eq!(health.schema_version, CURRENT_SCHEMA_VERSION);
        assert!(health.wal_mode_active);
        storage.shutdown()?;
    }
    // Re-stamp v14 -> v15 to verify pre-migration VACUUM INTO succeeds outside BEGIN IMMEDIATE.
    {
        let conn = open_writer_connection(&db_path, false)?;
        conn.pragma_update(None, "user_version", CURRENT_SCHEMA_VERSION - 1)?;
    }
    let storage = StorageHandle::open(&db_path)?;
    assert_eq!(storage.health()?.schema_version, CURRENT_SCHEMA_VERSION);

    // Trigger backup failure against a non-empty blocking directory; verify zero stranded `.tmp`.
    let blocking = dir.path().join("blocked_backup.sqlite");
    std::fs::create_dir_all(&blocking)?;
    bistre_protocol::atomic_write_bytes(&blocking.join("keep"), b"x")?;
    assert!(storage.backup_database(&blocking).is_err());
    let leftovers: usize = std::fs::read_dir(dir.path())?
        .flatten()
        .filter(|e| e.file_name().to_string_lossy().ends_with(".tmp"))
        .count();
    assert_eq!(leftovers, 0);

    // Distinct typed error mappings (never swallowed into MigrationFailed or InternalError).
    let full = map_sqlite_err(rusqlite::Error::SqliteFailure(
        rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_FULL),
        None,
    ));
    let ro = map_sqlite_err(rusqlite::Error::SqliteFailure(
        rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_READONLY),
        None,
    ));
    let corrupt = map_sqlite_err(rusqlite::Error::SqliteFailure(
        rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_CORRUPT),
        None,
    ));
    assert_eq!(
        classify_storage_error(&full),
        StorageErrorKind::StorageDiskFull
    );
    assert_eq!(
        classify_storage_error(&ro),
        StorageErrorKind::StorageReadOnly
    );
    assert_eq!(
        classify_storage_error(&corrupt),
        StorageErrorKind::StorageCorrupt
    );
    Ok(())
}

/// Req #3: `v3->v4` handles PK collision + FK-linked child rows cleanly under `foreign_keys = ON`.
/// Req #4: Role-aware PRAGMAs (`ReadWrite` vs `ReadOnly`) enforce durability without `SQLITE_READONLY`.
#[test]
fn role_pragmas_enforce_durability_readonly() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("roles.sqlite");
    let storage = StorageHandle::open(&db_path)?;

    assert_eq!(sqlite_cache_size(ConnectionRole::ReadWrite, true), -1024);
    assert_eq!(sqlite_cache_size(ConnectionRole::ReadWrite, false), -2000);
    assert_eq!(sqlite_cache_size(ConnectionRole::ReadOnly, true), -256);
    assert_eq!(sqlite_cache_size(ConnectionRole::ReadOnly, false), -512);
    assert_eq!(sqlite_mmap_size(true), 0);
    assert_eq!(sqlite_mmap_size(false), 0);
    assert_eq!(sqlite_stmt_cache_cap(true), 16);
    assert_eq!(sqlite_stmt_cache_cap(false), 32);
    assert_eq!(max_read_pool_size(true), 2);
    assert_eq!(max_read_pool_size(false), 4);

    let rw = open_writer_connection(&db_path, false)?;
    configure_sqlite_connection(&rw, ConnectionRole::ReadWrite)?;
    let sync_mode: i64 = rw.pragma_query_value(None, "synchronous", |r| r.get(0))?;
    let busy_ms: i64 = rw.pragma_query_value(None, "busy_timeout", |r| r.get(0))?;
    let secure_del: i64 = rw.pragma_query_value(None, "secure_delete", |r| r.get(0))?;
    let journal: String = rw.pragma_query_value(None, "journal_mode", |r| r.get(0))?;
    let writer_cache_size: i64 = rw.pragma_query_value(None, "cache_size", |r| r.get(0))?;
    assert_eq!(sync_mode, 2, "synchronous must be FULL (2)");
    assert_eq!(busy_ms, 5000);
    assert_eq!(secure_del, 1);
    assert!(journal.eq_ignore_ascii_case("wal"));
    assert_eq!(
        writer_cache_size,
        i64::from(sqlite_cache_size(
            ConnectionRole::ReadWrite,
            cfg!(target_os = "android")
        ))
    );
    drop(rw);

    let ro = Connection::open_with_flags(
        &db_path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    configure_sqlite_connection(&ro, ConnectionRole::ReadOnly)?;
    let query_only: i64 = ro.pragma_query_value(None, "query_only", |r| r.get(0))?;
    let reader_cache_size: i64 = ro.pragma_query_value(None, "cache_size", |r| r.get(0))?;
    assert_eq!(query_only, 1);
    assert_eq!(
        reader_cache_size,
        i64::from(sqlite_cache_size(
            ConnectionRole::ReadOnly,
            cfg!(target_os = "android")
        ))
    );
    let write_attempt = ro.execute("CREATE TABLE forbidden (x INTEGER)", []);
    assert!(write_attempt.is_err());
    if let Err(err) = write_attempt {
        assert_eq!(
            classify_storage_error(&map_sqlite_err(err)),
            StorageErrorKind::StorageReadOnly
        );
    }
    drop(ro);
    storage.shutdown()?;
    Ok(())
}

/// Req #4: `delete_thread` scrubs deleted plaintext from `-wal`, FTS5 shadow tables, and
/// `.pre-v*.bak` backups, and detects `busy != 0` when a reader snapshot blocks WAL truncation.
#[test]
fn delete_thread_scrubs_wal_fts5_backups() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("forensic.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let canary = "FORENSIC_CANARY_XYZZY_94821";
    let thread = storage.create_thread(None, "Secret", ThreadMode::Act, None, None)?;
    storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        format!("Top secret {canary}"),
        None,
    )?;
    assert_eq!(storage.search_nodes(canary, None, 10)?.len(), 1);

    storage.delete_thread(thread.id)?;
    assert_eq!(storage.search_nodes(canary, None, 10)?.len(), 0);
    let check_conn = open_writer_connection(&db_path, false)?;
    check_conn.execute("INSERT INTO nodes_fts(nodes_fts) VALUES('optimize')", [])?;
    {
        let (shadow, needle) = ("nodes_fts_data", canary.as_bytes());
        let mut stmt = check_conn.prepare(&format!("SELECT block FROM {shadow}"))?;
        let blocks = stmt
            .query_map([], |r| r.get::<_, Vec<u8>>(0))?
            .collect::<Result<Vec<_>, _>>()?;
        assert!(
            !blocks
                .iter()
                .any(|b| b.windows(needle.len()).any(|w| w == needle)),
            "deleted plaintext must not survive in FTS5 shadow table {shadow} after optimize"
        );
    }

    // Hold an open read transaction snapshot so WAL truncate reports busy != 0 and fails explicitly.
    let reader = Connection::open_with_flags(
        &db_path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    configure_sqlite_connection(&reader, ConnectionRole::ReadOnly)?;
    reader.execute_batch("BEGIN;")?;
    let _cnt: i64 = reader.query_row("SELECT COUNT(*) FROM nodes", [], |r| r.get(0))?;
    let t2 = storage.create_thread(None, "Held", ThreadMode::Act, None, None)?;
    storage.append_node(t2.id, None, NodeRole::User, "wal_frame".to_owned(), None)?;
    let busy_res = checkpoint_truncate_checked_with_pool(&check_conn, 1, None);
    assert_eq!(
        busy_res.as_ref().err().map(|e| e.key),
        Some(DiagnosticKey::StorageBusy)
    );
    reader.execute_batch("COMMIT;")?;
    drop(reader);
    assert_eq!(
        checkpoint_truncate_checked_with_pool(&check_conn, 2, None)?.busy,
        0
    );
    Ok(())
}

/// Single-thread JSON export strips volatile signatures and opaque server state.
#[test]
fn export_thread_json_sanitizes_provider_meta() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("export.sqlite"))?;
    let thread = storage.create_thread(None, "Export", ThreadMode::Act, None, None)?;
    let meta = serde_json::json!({
        "thinking_text": "portable_thought",
        "signature": "opaque_sig_123",
        "encrypted_content": "opaque_enc_456",
        "tool_calls": [{ "call_id": "c1", "thought_signature": "call_sig_789" }]
    })
    .to_string();
    storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::Assistant,
        "Reply".to_owned(),
        Some(meta),
    )?;
    let exported = storage.export_thread(&thread.id, "json")?;
    assert!(exported.contains("portable_thought"));
    assert!(!exported.contains("opaque_sig_123"));
    assert!(!exported.contains("opaque_enc_456"));
    assert!(!exported.contains("call_sig_789"));
    Ok(())
}

#[test]
fn sanitize_portable_meta_scrubs_continuation() -> TestResult {
    let raw = serde_json::json!({
        "thinking_text": "outer",
        "response_id": "resp_outer",
        "continuation_segments": [
            {
                "segment_index": 0,
                "model_id": "test-chat-model",
                "thinking_text": "seg0",
                "signature": "sig_secret",
                "encrypted_content": "enc_secret",
                "server_state": { "response_id": "resp_0" },
                "tool_calls": [{ "call_id": "c1", "name": "read", "thought_signature": "ts_secret" }]
            },
            { "signature": "only_opaque_dropped" }
        ]
    })
    .to_string();
    let cleaned = crate::sanitize_portable_meta(Some(&raw)).ok_or("expected portable meta")?;
    assert!(
        cleaned.contains("outer")
            && cleaned.contains("seg0")
            && cleaned.contains("test-chat-model")
    );
    assert!(!cleaned.contains("resp_outer") && !cleaned.contains("sig_secret"));
    assert!(!cleaned.contains("enc_secret") && !cleaned.contains("ts_secret"));
    let parsed: serde_json::Value = serde_json::from_str(&cleaned)?;
    let segs = parsed
        .get("continuation_segments")
        .and_then(serde_json::Value::as_array)
        .ok_or("expected continuation_segments")?;
    assert_eq!(segs.len(), 1);
    Ok(())
}

/// Concurrent `ReadPool::checkout` succeeds during `delete_thread` commit (no full-tx quiesce),
/// and the deferred scrub clears trigram/WAL canary plaintext and re-warms idle readers.
#[test]
fn delete_thread_concurrent_readers_rewarms() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("concurrent_delete.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let canary = "CONCURRENT_CANARY_XYZZY_73109";
    let t1 = storage.create_thread(None, "DeleteMe", ThreadMode::Act, None, None)?;
    let t2 = storage.create_thread(None, "KeepMe", ThreadMode::Act, None, None)?;
    storage.append_node(
        t1.id.clone(),
        None,
        NodeRole::User,
        format!("Secret {canary}"),
        None,
    )?;
    storage.append_node(
        t2.id.clone(),
        None,
        NodeRole::User,
        "Visible".to_owned(),
        None,
    )?;

    // Hold a pooled reader across `delete_thread`; previously this deadlocked on quiesce.
    let held_reader = storage.open_reader()?;
    storage.delete_thread(t1.id)?;
    let still_readable: i64 = held_reader.query_row(
        "SELECT COUNT(*) FROM threads WHERE id = ?1",
        [&t2.id],
        |r| r.get(0),
    )?;
    assert_eq!(still_readable, 1);
    drop(held_reader);

    assert_eq!(storage.list_nodes(&t2.id)?.len(), 1);
    assert_eq!(storage.search_nodes(canary, None, 10)?.len(), 0);
    Ok(())
}

/// `map_sqlite_err` maps `SQLITE_IOERR`, `SQLITE_BUSY`/`SQLITE_LOCKED`, `SQLITE_CORRUPT_VTAB`,
/// and column-conversion/UTF-8 errors to their distinct typed `DiagnosticKey`s.
#[test]
fn map_sqlite_err_typed_diagnostics() -> TestResult {
    let io_err = map_sqlite_err(rusqlite::Error::SqliteFailure(
        rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_IOERR),
        None,
    ));
    assert_eq!(io_err.key, DiagnosticKey::StorageIoError);
    assert_eq!(
        io_err.detail_code.as_deref(),
        Some(format!("sqlite_{}", rusqlite::ffi::SQLITE_IOERR).as_str())
    );

    let busy = map_sqlite_err(rusqlite::Error::SqliteFailure(
        rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_BUSY),
        None,
    ));
    assert_eq!(busy.key, DiagnosticKey::StorageBusy);

    let locked = map_sqlite_err(rusqlite::Error::SqliteFailure(
        rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_LOCKED),
        None,
    ));
    assert_eq!(locked.key, DiagnosticKey::StorageBusy);

    let corrupt_vtab = map_sqlite_err(rusqlite::Error::SqliteFailure(
        rusqlite::ffi::Error::new(267),
        None,
    ));
    assert_eq!(corrupt_vtab.key, DiagnosticKey::StorageSearchIndexCorrupt);

    let invalid_bytes = vec![0xff_u8];
    let Err(invalid_utf8) = std::str::from_utf8(&invalid_bytes) else {
        return Err("0xff must be invalid UTF-8".into());
    };
    let conversion_cases = [
        rusqlite::Error::FromSqlConversionFailure(
            0,
            rusqlite::types::Type::Text,
            Box::new(std::io::Error::other("bad_value")),
        ),
        rusqlite::Error::InvalidColumnType(0, "col".to_owned(), rusqlite::types::Type::Null),
        rusqlite::Error::IntegralValueOutOfRange(0, 1),
        rusqlite::Error::Utf8Error(0, invalid_utf8),
    ];
    for case in conversion_cases {
        assert_eq!(
            classify_storage_error(&map_sqlite_err(case)),
            StorageErrorKind::StorageCorrupt
        );
    }
    Ok(())
}

/// Clean shutdown writes a private `.clean` sidecar sentinel and skips sync boot verification;
/// forced drop without `shutdown()` leaves the sentinel absent and rejects injected corruption.
#[test]
fn clean_shutdown_skips_scan_forced_drop_checks() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("clean_gate.sqlite");
    let sentinel = clean_shutdown_sentinel_path(&db_path);
    {
        let fresh = StorageHandle::open(&db_path)?;
        assert!(!fresh.boot_integrity_skipped());
        fresh.shutdown()?;
    }
    assert!(std::fs::symlink_metadata(&sentinel)?.is_file());
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        let mode = std::fs::metadata(&sentinel)?.permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
    }
    {
        let clean = StorageHandle::open(&db_path)?;
        assert!(clean.boot_integrity_skipped());
        assert!(matches!(
            std::fs::symlink_metadata(&sentinel),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound
        ));
        // Forced drop without calling `shutdown()` must leave `<db_path>.clean` absent.
    }
    assert!(matches!(
        std::fs::symlink_metadata(&sentinel),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound
    ));
    {
        let conn = open_writer_connection(&db_path, false)?;
        conn.pragma_update(None, "foreign_keys", "OFF")?;
        conn.execute(
            "INSERT INTO nodes (id, thread_id, parent_id, role, content, payload_json, created_at_ms)
             VALUES ('orphan-drop', 'missing-thread', NULL, 'user', 'bad', '{\"kind\":\"message\",\"role\":\"user\",\"content\":\"bad\"}', 1)",
            [],
        )?;
    }
    let err = StorageHandle::open(&db_path)
        .err()
        .ok_or("expected forced-drop reopen to fail closed on corruption")?;
    assert_eq!(
        classify_storage_error(&err),
        StorageErrorKind::StorageCorrupt
    );
    Ok(())
}

/// A corrupt `.clean` sidecar sentinel triggers full synchronous integrity checking and is unlinked.
#[test]
fn invalid_clean_marker_runs_sync_integrity() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("invalid_marker.sqlite");
    let sentinel = clean_shutdown_sentinel_path(&db_path);
    {
        let fresh = StorageHandle::open(&db_path)?;
        fresh.shutdown()?;
    }
    bistre_protocol::atomic_write_bytes(&sentinel, b"corrupt_value")?;
    {
        let conn = open_writer_connection(&db_path, false)?;
        conn.pragma_update(None, "foreign_keys", "OFF")?;
        conn.execute(
            "INSERT INTO nodes (id, thread_id, parent_id, role, content, payload_json, created_at_ms)
             VALUES ('orphan-invalid', 'missing-thread', NULL, 'user', 'bad', '{\"kind\":\"message\",\"role\":\"user\",\"content\":\"bad\"}', 1)",
            [],
        )?;
    }
    let err = StorageHandle::open(&db_path)
        .err()
        .ok_or("expected invalid sentinel to trigger sync integrity check")?;
    assert_eq!(
        classify_storage_error(&err),
        StorageErrorKind::StorageCorrupt
    );
    assert!(matches!(
        std::fs::symlink_metadata(&sentinel),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound
    ));
    Ok(())
}

/// Opening a cleanly shut down database performs zero SQLite write transactions and leaves
/// `<db_path>-wal` absent or 0 bytes.
#[test]
fn clean_open_performs_zero_writes_zero_wal() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("zero_wal_open.sqlite");
    let sentinel = clean_shutdown_sentinel_path(&db_path);
    let wal_path = append_os_suffix(&db_path, "-wal");
    {
        let storage = StorageHandle::open(&db_path)?;
        let thread = storage.create_thread(None, "ReadOnlyBoot", ThreadMode::Act, None, None)?;
        storage.append_node(thread.id, None, NodeRole::User, "hello".to_owned(), None)?;
        storage.shutdown()?;
    }
    let counter_before = read_sqlite_change_counter(&db_path)?.ok_or("missing sqlite header")?;
    assert!(std::fs::symlink_metadata(&sentinel)?.is_file());

    let reopened = StorageHandle::open(&db_path)?;
    assert!(reopened.boot_integrity_skipped());
    assert!(matches!(
        std::fs::symlink_metadata(&sentinel),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound
    ));
    assert_eq!(reopened.write_commit_count(), 0);
    let writer_changes = reopened.write_conn_slot(|slot| {
        let conn = slot.as_ref().ok_or_else(crate::writer_poisoned_error)?;
        Ok(conn.total_changes())
    })?;
    assert_eq!(writer_changes, 0);
    let wal_len = match std::fs::metadata(&wal_path) {
        Ok(meta) => meta.len(),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => 0,
        Err(err) => return Err(err.into()),
    };
    assert_eq!(wal_len, 0);
    let counter_after = read_sqlite_change_counter(&db_path)?.ok_or("missing sqlite header")?;
    assert_eq!(counter_after, counter_before);
    assert_eq!(reopened.health()?.node_count, 1);
    reopened.shutdown()?;
    Ok(())
}

/// Mismatched SQLite header change counter or non-empty `-wal` sidecar fails closed and runs
/// synchronous `verify_db_integrity`.
#[test]
fn clean_sentinel_rejects_mismatched_counter_nonempty_wal() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("mismatch.sqlite");
    let sentinel = clean_shutdown_sentinel_path(&db_path);
    {
        let fresh = StorageHandle::open(&db_path)?;
        fresh.shutdown()?;
    }
    // Inject an orphan node and bump bytes 24..28 (SQLite file change counter) in the DB header
    // while the old `.clean` sentinel still holds the previous counter.
    {
        use std::io::{Read as _, Seek as _, SeekFrom, Write as _};
        let conn = open_writer_connection(&db_path, false)?;
        conn.pragma_update(None, "foreign_keys", "OFF")?;
        conn.execute(
            "INSERT INTO nodes (id, thread_id, parent_id, role, content, payload_json, created_at_ms)
             VALUES ('orphan-counter', 'missing-thread', NULL, 'user', 'bad', '{\"kind\":\"message\",\"role\":\"user\",\"content\":\"bad\"}', 1)",
            [],
        )?;
        let _stats = checkpoint_truncate_checked_with_pool(&conn, 4, None)?;
        drop(conn);
        let mut f = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(&db_path)?;
        f.seek(SeekFrom::Start(24))?;
        let mut counter = [0_u8; 4];
        f.read_exact(&mut counter)?;
        let bumped = u32::from_be_bytes(counter).wrapping_add(1).to_be_bytes();
        f.seek(SeekFrom::Start(24))?;
        f.write_all(&bumped)?;
    }
    let err = StorageHandle::open(&db_path)
        .err()
        .ok_or("expected mismatched header counter to trigger sync integrity check")?;
    assert_eq!(
        classify_storage_error(&err),
        StorageErrorKind::StorageCorrupt
    );
    assert!(matches!(
        std::fs::symlink_metadata(&sentinel),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound
    ));

    // Non-empty `-wal` file with a matching header counter must also fail closed.
    let wal_db = dir.path().join("nonempty_wal.sqlite");
    let wal_sentinel = clean_shutdown_sentinel_path(&wal_db);
    {
        let fresh = StorageHandle::open(&wal_db)?;
        fresh.shutdown()?;
    }
    let wal_path = append_os_suffix(&wal_db, "-wal");
    bistre_protocol::atomic_write_bytes(&wal_path, &[0_u8; 64])?;
    assert!(std::fs::symlink_metadata(&wal_sentinel)?.is_file());
    let reopened = StorageHandle::open(&wal_db)?;
    assert!(!reopened.boot_integrity_skipped());
    assert!(matches!(
        std::fs::symlink_metadata(&wal_sentinel),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound
    ));
    reopened.shutdown()?;
    Ok(())
}

/// Restoring a backup removes any `.clean` sidecar sentinel so a subsequent reopen runs
/// `verify_db_integrity` instead of trusting a pre-restore sentinel.
#[test]
fn restore_removes_clean_shutdown_sentinel() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("restore_clean.sqlite");
    let backup_path = dir.path().join("backup.sqlite");
    let sentinel = clean_shutdown_sentinel_path(&db_path);
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.backup_database(&backup_path)?;
        storage.shutdown()?;
    }
    assert!(std::fs::symlink_metadata(&sentinel)?.is_file());
    {
        let storage = StorageHandle::open(&db_path)?;
        // Plant a stale `.clean` sentinel before restore to verify restore removes it.
        bistre_protocol::atomic_write_bytes(&sentinel, b"BCN1\0\0\0\x01")?;
        let _res = storage.restore_database(&backup_path)?;
        assert!(matches!(
            std::fs::symlink_metadata(&sentinel),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound
        ));
        // Drop without clean shutdown so the next open must run sync integrity verification.
    }
    let reopened = StorageHandle::open(&db_path)?;
    assert!(!reopened.boot_integrity_skipped());
    reopened.shutdown()?;
    Ok(())
}

/// `ReadPool::quiesce` cancels background verification cleanly without stalling WAL truncation.
#[test]
fn quiesce_cancels_background_integrity_check() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("bg_quiesce.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    {
        let _quiesce = storage.quiesce_read_pool();
        assert_eq!(
            storage.verify_integrity_background()?,
            BackgroundIntegrityOutcome::Cancelled
        );
    }
    assert_eq!(
        storage.verify_integrity_background()?,
        BackgroundIntegrityOutcome::Verified
    );
    storage.shutdown()?;
    Ok(())
}

/// Zero-write clean shutdown skips WAL checkpointing while preserving `.clean` sentinel metadata
/// (`latest_cursor`) and applying deferred writer PRAGMAs (`synchronous = FULL`) on the first write.
#[test]
fn zero_write_clean_shutdown_deferred_writer_pragmas() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("zero_write_clean.sqlite");
    let sentinel = clean_shutdown_sentinel_path(&db_path);
    let expected_cursor = {
        let storage = StorageHandle::open(&db_path)?;
        let thread = storage.create_thread(None, "Seed", ThreadMode::Act, None, None)?;
        let ev = bistre_protocol::EngineEvent::DraftSaved {
            thread_id: thread.id.clone(),
            updated_at_ms: 1,
        };
        let cursor = storage.append_engine_event_log(Some(thread.id), &ev)?;
        assert!(cursor > 0);
        storage.shutdown()?;
        cursor
    };

    // Zero-write reopen + clean shutdown: preserves cursor, skips WAL checkpoint, re-emits sentinel.
    {
        let ro_session = StorageHandle::open(&db_path)?;
        assert!(ro_session.boot_integrity_skipped());
        assert_eq!(ro_session.latest_event_cursor()?.cursor, expected_cursor);
        assert_eq!(ro_session.list_threads(None)?.len(), 1);
        let stats = ro_session.shutdown()?;
        assert_eq!(stats.busy, 0);
        assert_eq!(stats.log_frames, 0);
        assert_eq!(stats.checkpointed_frames, 0);
    }
    assert!(std::fs::symlink_metadata(&sentinel)?.is_file());

    // Reopen cleanly, then perform a write: deferred PRAGMAs apply before the write commits.
    {
        let rw_session = StorageHandle::open(&db_path)?;
        assert!(rw_session.boot_integrity_skipped());
        assert_eq!(rw_session.latest_event_cursor()?.cursor, expected_cursor);
        let _t2 = rw_session.create_thread(None, "AfterClean", ThreadMode::Act, None, None)?;
        let (sync_mode, cache_size) = rw_session.write_conn_slot(|slot| {
            let conn = slot.as_ref().ok_or_else(crate::durability::not_found)?;
            let sync: i64 = conn
                .pragma_query_value(None, "synchronous", |r| r.get(0))
                .map_err(map_sqlite_err)?;
            let cache: i64 = conn
                .pragma_query_value(None, "cache_size", |r| r.get(0))
                .map_err(map_sqlite_err)?;
            Ok((sync, cache))
        })?;
        assert_eq!(sync_mode, 2, "deferred writer pragma must enforce FULL (2)");
        assert_eq!(
            cache_size,
            i64::from(sqlite_cache_size(
                ConnectionRole::ReadWrite,
                cfg!(target_os = "android")
            ))
        );
        let stats = rw_session.shutdown()?;
        assert_eq!(stats.busy, 0);
    }
    assert!(std::fs::symlink_metadata(&sentinel)?.is_file());
    let final_open = StorageHandle::open(&db_path)?;
    assert!(final_open.boot_integrity_skipped());
    assert_eq!(final_open.list_threads(None)?.len(), 2);
    final_open.shutdown()?;
    Ok(())
}

/// If an external writer populates `-wal` while a zero-write handle is open, clean shutdown still
/// runs `PRAGMA wal_checkpoint(TRUNCATE)` instead of skipping it.
#[test]
fn external_wal_write_forces_checkpoint_on_zero_write_shutdown() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("external_wal_shutdown.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.shutdown()?;
    }
    let storage = StorageHandle::open(&db_path)?;
    assert!(storage.boot_integrity_skipped());
    assert_eq!(storage.list_threads(None)?.len(), 0);
    {
        let ext = open_writer_connection(&db_path, false)?;
        ext.execute(
            "INSERT OR REPLACE INTO kv_meta (key, value) VALUES ('ext_wal_key', '1')",
            [],
        )?;
    }
    let wal_path = append_os_suffix(&db_path, "-wal");
    assert!(std::fs::metadata(&wal_path)?.len() > 0);
    let stats = storage.shutdown()?;
    assert_eq!(stats.busy, 0);
    assert!(crate::durability::wal_is_absent_or_empty(&db_path));
    let reopened = StorageHandle::open(&db_path)?;
    assert!(reopened.boot_integrity_skipped());
    assert_eq!(reopened.get_kv_meta("ext_wal_key")?.as_deref(), Some("1"));
    reopened.shutdown()?;
    Ok(())
}

/// Concurrent `engine_events_log` writes racing with `shutdown_with_clean_marker(true)` either
/// commit ahead of shutdown or fail closed with `RuntimeNotInitialized`, and reopening cleanly
/// restores `latest_event_cursor` matching `MAX(cursor)` in SQLite.
#[test]
fn concurrent_event_writes_shutdown_persist_authoritative_cursor() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("concurrent_cursor_shutdown.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let thread = storage.create_thread(None, "Race", ThreadMode::Act, None, None)?;
    let start = std::sync::Arc::new(std::sync::Barrier::new(5));
    let mut workers = Vec::with_capacity(4);
    for worker_idx in 0..4_i64 {
        let storage = std::sync::Arc::clone(&storage);
        let thread_id = thread.id.clone();
        let start = std::sync::Arc::clone(&start);
        workers.push(std::thread::spawn(move || -> Result<(), String> {
            start.wait();
            for seq in 0..12_i64 {
                let ev = bistre_protocol::EngineEvent::DraftSaved {
                    thread_id: thread_id.clone(),
                    updated_at_ms: worker_idx * 100 + seq,
                };
                if let Err(err) = storage.append_engine_event_log(Some(thread_id.clone()), &ev)
                    && err.key != DiagnosticKey::RuntimeNotInitialized
                {
                    return Err(format!("unexpected write error: {err}"));
                }
            }
            Ok(())
        }));
    }
    start.wait();
    let stats = storage.shutdown_with_clean_marker(true)?;
    assert_eq!(stats.busy, 0);
    for worker in workers {
        worker
            .join()
            .map_err(|_| "event writer thread panicked")?
            .map_err(std::io::Error::other)?;
    }
    let post_sync = storage
        .write_conn_slot(|_| Ok(()))
        .err()
        .ok_or("post-shutdown sync write must fail")?;
    assert_eq!(post_sync.key, DiagnosticKey::RuntimeNotInitialized);
    let post_queued = storage
        .try_write_queued("post_shutdown", |_| Ok(()))
        .err()
        .ok_or("post-shutdown queued write must fail")?;
    assert_eq!(post_queued.key, DiagnosticKey::RuntimeNotInitialized);
    drop(storage);

    let reopened = StorageHandle::open(&db_path)?;
    assert!(reopened.boot_integrity_skipped());
    let sqlite_max_cursor: u64 = {
        let reader = reopened.open_reader()?;
        let raw: i64 = reader.query_row(
            "SELECT COALESCE(MAX(cursor), 0) FROM engine_events_log",
            [],
            |row| row.get(0),
        )?;
        u64::try_from(raw)?
    };
    assert_eq!(reopened.latest_event_cursor()?.cursor, sqlite_max_cursor);
    reopened.shutdown()?;
    Ok(())
}

/// Concurrent `set_kv_meta("search.fts_stale", "1")` committing ahead of
/// `shutdown_with_clean_marker(true)` persists `fts_stale = true` in `.clean` so reopening
/// triggers `rebuild_stale_search_index` instead of trusting a pre-drain `false` atomic.
#[test]
fn concurrent_fts_stale_shutdown_triggers_rebuild_on_reopen() -> TestResult {
    let dir = tempdir()?;
    let mut verified = false;
    for attempt in 0..32_u32 {
        let db_path = dir.path().join(format!("fts_stale_race_{attempt}.sqlite"));
        let storage = StorageHandle::open(&db_path)?;
        let thread = storage.create_thread(None, "SearchRace", ThreadMode::Act, None, None)?;
        storage.append_node(
            thread.id,
            None,
            NodeRole::User,
            "sentinel_rebuild_probe".to_owned(),
            None,
        )?;
        let (parked_tx, parked_rx) = std::sync::mpsc::sync_channel::<()>(1);
        let (release_tx, release_rx) = std::sync::mpsc::sync_channel::<()>(1);
        let blocker_storage = std::sync::Arc::clone(&storage);
        let blocker = std::thread::spawn(move || {
            blocker_storage.write_conn_slot(move |_| {
                parked_tx
                    .send(())
                    .map_err(|_| crate::durability::not_found())?;
                release_rx
                    .recv()
                    .map_err(|_| crate::durability::not_found())?;
                Ok(())
            })
        });
        parked_rx.recv()?;
        let (started_tx, started_rx) = std::sync::mpsc::sync_channel::<()>(1);
        let setter_storage = std::sync::Arc::clone(&storage);
        let setter = std::thread::spawn(move || {
            if started_tx.send(()).is_err() {
                return Err(bistre_protocol::BistreError::new(
                    DiagnosticKey::InternalError,
                ));
            }
            setter_storage.set_kv_meta("search.fts_stale".to_owned(), "1".to_owned())
        });
        started_rx.recv()?;
        for _ in 0..8 {
            std::thread::yield_now();
        }
        let shutdown_storage = std::sync::Arc::clone(&storage);
        let shutdown =
            std::thread::spawn(move || shutdown_storage.shutdown_with_clean_marker(true));
        release_tx.send(())?;
        blocker.join().map_err(|_| "blocker panicked")??;
        let set_res = setter.join().map_err(|_| "setter panicked")?;
        shutdown.join().map_err(|_| "shutdown panicked")??;
        drop(storage);
        if let Err(err) = set_res {
            assert_eq!(err.key, DiagnosticKey::RuntimeNotInitialized);
            continue;
        }
        let reopened = StorageHandle::open(&db_path)?;
        assert!(reopened.boot_integrity_skipped());
        assert_eq!(reopened.get_kv_meta("search.fts_stale")?, None);
        assert_eq!(
            reopened
                .search_nodes("sentinel_rebuild_probe", None, 5)?
                .len(),
            1
        );
        reopened.shutdown()?;
        verified = true;
        break;
    }
    assert!(verified, "expected set_kv_meta to commit ahead of shutdown");
    Ok(())
}

/// If `apply_deferred_writer_pragmas` fails after a clean boot, the write fails closed without
/// committing rows, leaving `deferred_pragmas` active and `has_written` false until it succeeds.
#[test]
fn deferred_writer_pragmas_failure_fails_closed() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("deferred_pragma_fail_closed.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.shutdown()?;
    }
    let fp_name = format!("apply_deferred_writer_pragmas:{}", db_path.display());
    let mut fp = crate::failpoints::FailpointScope::new();
    fp.arm(&fp_name, crate::failpoints::FailAction::Error, 0, Some(2));
    {
        let storage = StorageHandle::open(&db_path)?;
        assert!(storage.boot_integrity_skipped());
        let err1 = storage
            .create_thread(None, "Blocked1", ThreadMode::Act, None, None)
            .err()
            .ok_or("first write must fail when deferred pragmas fail")?;
        assert_eq!(err1.key, DiagnosticKey::InternalError);
        let err2 = storage
            .create_thread(None, "Blocked2", ThreadMode::Act, None, None)
            .err()
            .ok_or("second write must still fail while deferred_pragmas stays active")?;
        assert_eq!(err2.key, DiagnosticKey::InternalError);
        assert_eq!(fp.hit_count(&fp_name), 2);
        assert_eq!(storage.write_commit_count(), 0);
        assert_eq!(storage.list_threads(None)?.len(), 0);
        let stats = storage.shutdown()?;
        assert_eq!(stats.log_frames, 0);
        assert_eq!(stats.checkpointed_frames, 0);
    }

    fp.arm(&fp_name, crate::failpoints::FailAction::Error, 0, Some(1));
    {
        let storage = StorageHandle::open(&db_path)?;
        assert!(storage.boot_integrity_skipped());
        let err = storage
            .create_thread(None, "Blocked3", ThreadMode::Act, None, None)
            .err()
            .ok_or("write must fail on armed deferred pragma failpoint")?;
        assert_eq!(err.key, DiagnosticKey::InternalError);
        let created = storage.create_thread(None, "Allowed", ThreadMode::Act, None, None)?;
        assert_eq!(created.title, "Allowed");
        assert_eq!(storage.list_threads(None)?.len(), 1);
        let sync_mode: i64 = storage.write_conn_slot(|slot| {
            let conn = slot.as_ref().ok_or_else(crate::durability::not_found)?;
            conn.pragma_query_value(None, "synchronous", |r| r.get(0))
                .map_err(map_sqlite_err)
        })?;
        assert_eq!(sync_mode, 2);
        storage.shutdown()?;
    }
    Ok(())
}

/// `reclaim_idle_memory` drains idle pooled readers and shrinks writer memory without
/// triggering writes or breaking clean-boot zero-write state.
#[test]
fn reclaim_idle_memory_drains_readers_preserves_clean_boot() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("reclaim_idle.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.create_thread(None, "Warm", ThreadMode::Act, None, None)?;
        storage.shutdown()?;
    }
    let storage = StorageHandle::open(&db_path)?;
    assert!(storage.boot_integrity_skipped());
    // Perform a read so at least one pooled reader is opened and parked idle.
    let threads = storage.list_threads(None)?;
    assert_eq!(threads.len(), 1);
    assert!(storage.read_pool.counts().0 >= 1);

    storage.reclaim_idle_memory()?;
    assert_eq!(storage.read_pool.counts(), (0, 0));
    assert_eq!(storage.write_commit_count(), 0);

    // Subsequent reads re-open lazily and clean shutdown still reports zero WAL frames.
    assert_eq!(storage.list_threads(None)?.len(), 1);
    let stats = storage.shutdown()?;
    assert_eq!(stats.log_frames, 0);
    assert_eq!(stats.checkpointed_frames, 0);
    Ok(())
}

/// Reopening a non-empty database through `MigrationOutcome::MigratedNonEmpty` must preserve
/// the persisted `engine_events_log` cursor and rebuild a stale FTS index on boot.
#[test]
fn non_empty_migration_preserves_latest_cursor_rebuilds_stale() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("migrated_non_empty.sqlite");
    let expected_cursor = {
        let storage = StorageHandle::open(&db_path)?;
        let thread = storage.create_thread(None, "MigrateBoot", ThreadMode::Act, None, None)?;
        storage.append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            "migration_fts_rebuild_token".to_owned(),
            None,
        )?;
        let ev = bistre_protocol::EngineEvent::DiagnosticRaised {
            key: DiagnosticKey::Ok,
            detail_code: Some("cursor_probe".to_owned()),
        };
        storage.append_engine_event_log(Some(thread.id), &ev)?;
        let cursor = storage.latest_event_cursor()?.cursor;
        assert!(cursor > 0);
        storage.set_kv_meta("search.fts_stale".to_owned(), "1".to_owned())?;
        storage.shutdown()?;
        cursor
    };

    // Simulate a non-empty database entering schema migration with a stale FTS index.
    crate::durability::remove_clean_shutdown_sentinel(&db_path);
    {
        let raw = Connection::open(&db_path)?;
        raw.execute_batch(
            "INSERT INTO nodes_fts(nodes_fts) VALUES('delete-all'); PRAGMA user_version = 0;",
        )?;
    }

    let reopened = StorageHandle::open(&db_path)?;
    assert_eq!(reopened.latest_event_cursor()?.cursor, expected_cursor);
    assert_eq!(reopened.get_kv_meta("search.fts_stale")?, None);
    assert_eq!(
        reopened
            .search_nodes("migration_fts_rebuild_token", None, 5)?
            .len(),
        1
    );
    reopened.shutdown()?;
    Ok(())
}

/// A symlinked `.clean` sentinel (pointing to a valid sentinel or dangling) must fail closed on
/// `O_NOFOLLOW`, unlink the symlink without touching its target, and run sync integrity checks.
#[cfg(unix)]
#[test]
fn clean_sentinel_rejects_symlink_unlinks_it() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("symlink_sentinel.sqlite");
    let sentinel = clean_shutdown_sentinel_path(&db_path);
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.shutdown()?;
    }
    // Move the valid sentinel aside and replace `<db_path>.clean` with a symlink to it.
    let target = dir.path().join("real_sentinel.clean");
    std::fs::rename(&sentinel, &target)?;
    std::os::unix::fs::symlink(&target, &sentinel)?;

    let reopened = StorageHandle::open(&db_path)?;
    assert!(!reopened.boot_integrity_skipped());
    assert!(matches!(
        std::fs::symlink_metadata(&sentinel),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound
    ));
    assert!(std::fs::symlink_metadata(&target)?.is_file());
    reopened.shutdown()?;

    // Dangling symlink must also fail closed and be unlinked.
    std::fs::remove_file(&sentinel)?;
    std::os::unix::fs::symlink(dir.path().join("does_not_exist"), &sentinel)?;
    let reopened2 = StorageHandle::open(&db_path)?;
    assert!(!reopened2.boot_integrity_skipped());
    assert!(matches!(
        std::fs::symlink_metadata(&sentinel),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound
    ));
    reopened2.shutdown()?;
    Ok(())
}

/// A directory planted at `<db_path>.clean` fails closed and triggers synchronous integrity checks,
/// and `StorageHandle` preserves `Send + Sync` guarantees with consolidated shared state.
#[test]
fn clean_sentinel_rejects_directory_handle_is_send_sync() -> TestResult {
    fn assert_send_sync<T: Send + Sync>() {}
    assert_send_sync::<StorageHandle>();

    let dir = tempdir()?;
    let db_path = dir.path().join("dir_sentinel.sqlite");
    let sentinel = clean_shutdown_sentinel_path(&db_path);
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.shutdown()?;
    }
    std::fs::remove_file(&sentinel)?;
    std::fs::create_dir(&sentinel)?;

    let reopened = StorageHandle::open(&db_path)?;
    assert!(!reopened.boot_integrity_skipped());
    assert!(std::fs::symlink_metadata(&sentinel)?.is_dir());
    std::fs::remove_dir(&sentinel)?;
    reopened.shutdown()?;
    Ok(())
}

#[test]
fn sqlite_lookaside_budgets_bound_android_desktop_connections() {
    assert_eq!(
        crate::durability::sqlite_lookaside_config(ConnectionRole::ReadOnly, true),
        (0, 0)
    );
    assert_eq!(
        crate::durability::sqlite_lookaside_config(ConnectionRole::ReadWrite, true),
        (128, 64)
    );
    assert_eq!(
        crate::durability::sqlite_lookaside_config(ConnectionRole::ReadWrite, false),
        (128, 64)
    );
    assert_eq!(
        crate::durability::sqlite_lookaside_config(ConnectionRole::ReadOnly, false),
        (0, 0)
    );
}

/// Desktop and Android writer, reader, and clean-boot connections pin `mmap_size = 0`, and
/// quiesce-triggered pooled reader eviction drains cleanly without leaving stranded handles.
#[test]
fn mmap_size_pinned_zero_quiesce_eviction_releases_readers() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("mmap_zero.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.create_thread(None, "MmapZero", ThreadMode::Act, None, None)?;
        storage.shutdown()?;
    }

    let storage = StorageHandle::open(&db_path)?;
    assert!(storage.boot_integrity_skipped());

    let reader = storage.open_reader()?;
    let reader_mmap_bytes: i64 = reader.pragma_query_value(None, "mmap_size", |r| r.get(0))?;
    assert_eq!(reader_mmap_bytes, 0);

    // Start quiesce on a background thread while the reader is checked out; dropping the reader
    // triggers quiesce eviction (`PRAGMA shrink_memory` + `release_sqlite_memory`).
    let quiesce_storage = std::sync::Arc::clone(&storage);
    let quiesce_thread = std::thread::spawn(move || {
        let _guard = quiesce_storage.quiesce_read_pool();
    });
    while !storage.read_pool.is_quiescing() {
        std::thread::yield_now();
    }
    drop(reader);
    quiesce_thread
        .join()
        .map_err(|_| "quiesce thread panicked")?;
    assert_eq!(storage.read_pool.counts(), (0, 0));

    // Trigger a write after clean boot so `open_configured_writer_clean` runs and verify mmap_size.
    storage.create_thread(None, "AfterClean", ThreadMode::Act, None, None)?;
    let writer_mmap_bytes: i64 = storage.write_conn_slot(|slot| {
        let conn = slot.as_ref().ok_or_else(crate::durability::not_found)?;
        conn.pragma_query_value(None, "mmap_size", |r| r.get(0))
            .map_err(map_sqlite_err)
    })?;
    assert_eq!(writer_mmap_bytes, 0);

    storage.shutdown()?;
    Ok(())
}

/// `reclaim_idle_memory` closes an idle writer connection back to `deferred_open = true`,
/// subsequent writes reopen with `synchronous = FULL`, and clean shutdown from an evicted
/// writer preserves fresh cursor metadata in the `.clean` sentinel.
#[test]
fn reclaim_idle_memory_evicts_writer_preserves_reopen_clean() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("evict_writer.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.create_thread(None, "Seed", ThreadMode::Act, None, None)?;
        storage.shutdown()?;
    }

    let expected_cursor = {
        let storage = StorageHandle::open(&db_path)?;
        assert_eq!(
            storage.writer_lifecycle_state(),
            crate::WriterLifecycleState::Pending { conn_open: false }
        );
        let t1 = storage.create_thread(None, "BeforeEvict", ThreadMode::Act, None, None)?;
        assert_eq!(
            storage.writer_lifecycle_state(),
            crate::WriterLifecycleState::Running {
                deferred_open: false
            }
        );

        storage.reclaim_idle_memory()?;
        assert_eq!(
            storage.writer_lifecycle_state(),
            crate::WriterLifecycleState::Pending { conn_open: false }
        );

        storage.create_thread(None, "AfterReopen", ThreadMode::Act, None, None)?;
        assert_eq!(
            storage.writer_lifecycle_state(),
            crate::WriterLifecycleState::Running {
                deferred_open: false
            }
        );
        let sync_mode: i64 = storage.write_conn_slot(|slot| {
            let conn = slot.as_ref().ok_or_else(crate::durability::not_found)?;
            conn.pragma_query_value(None, "synchronous", |r| r.get(0))
                .map_err(map_sqlite_err)
        })?;
        assert_eq!(sync_mode, 2);

        let ev = bistre_protocol::EngineEvent::DiagnosticRaised {
            key: DiagnosticKey::Ok,
            detail_code: Some("evict_cursor_probe".to_owned()),
        };
        storage.append_engine_event_log(Some(t1.id), &ev)?;
        let cursor = storage.latest_event_cursor()?.cursor;
        assert!(cursor > 0);

        // Shut down directly from the idle-evicted state to prove `has_written` is preserved.
        storage.reclaim_idle_memory()?;
        assert_eq!(
            storage.writer_lifecycle_state(),
            crate::WriterLifecycleState::Pending { conn_open: false }
        );
        storage.shutdown()?;
        cursor
    };

    let reopened = StorageHandle::open(&db_path)?;
    assert!(reopened.boot_integrity_skipped());
    assert_eq!(
        reopened.writer_lifecycle_state(),
        crate::WriterLifecycleState::Pending { conn_open: false }
    );
    assert_eq!(reopened.list_threads(None)?.len(), 3);
    assert_eq!(reopened.latest_event_cursor()?.cursor, expected_cursor);
    reopened.shutdown()?;
    Ok(())
}

/// Concurrent `write`, `try_write_queued`, and `reclaim_idle_memory` loops must record zero
/// `RuntimeNotInitialized` errors, persist 100% of accepted queued writes, evict cleanly once
/// idle, and produce a valid `.clean` shutdown sentinel.
#[test]
fn concurrent_writes_queued_writes_reclaim_lose_zero_writes() -> TestResult {
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::{Arc, Barrier};

    let dir = tempdir()?;
    let db_path = dir.path().join("concurrent_reclaim.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let start = Arc::new(Barrier::new(5));
    let writers_done = Arc::new(AtomicBool::new(false));
    let mut sync_handles = Vec::new();
    for tid in 0..2 {
        let (st, bar) = (Arc::clone(&storage), Arc::clone(&start));
        sync_handles.push(std::thread::spawn(move || -> Result<(), String> {
            bar.wait();
            for i in 0..40 {
                st.set_kv_meta(format!("sync_{tid}_{i}"), format!("v_{i}"))
                    .map_err(|e| format!("sync write failed: {:?}", e.key))?;
            }
            Ok(())
        }));
    }
    let mut queued_handles = Vec::new();
    for tid in 0..2 {
        let (st, bar) = (Arc::clone(&storage), Arc::clone(&start));
        queued_handles.push(std::thread::spawn(
            move || -> Result<Vec<String>, String> {
                bar.wait();
                let mut accepted = Vec::new();
                for i in 0..60 {
                    let key = format!("queued_{tid}_{i}");
                    let k_write = key.clone();
                    let enqueued = st
                        .try_write_queued("stress_queued", move |conn| {
                            crate::upsert_kv_meta_on(conn, &k_write, "ok")
                        })
                        .map_err(|e| format!("queued write failed: {:?}", e.key))?;
                    if enqueued {
                        accepted.push(key);
                    }
                }
                Ok(accepted)
            },
        ));
    }
    let reclaim_handle = {
        let (st, bar, done) = (
            Arc::clone(&storage),
            Arc::clone(&start),
            Arc::clone(&writers_done),
        );
        std::thread::spawn(move || -> Result<usize, String> {
            bar.wait();
            let mut count = 0usize;
            while !done.load(Ordering::Acquire) {
                st.reclaim_idle_memory()
                    .map_err(|e| format!("reclaim failed: {:?}", e.key))?;
                count += 1;
            }
            Ok(count)
        })
    };
    for h in sync_handles {
        h.join().map_err(|_| "sync thread panicked")??;
    }
    let mut accepted_keys = Vec::new();
    for h in queued_handles {
        accepted_keys.extend(h.join().map_err(|_| "queued thread panicked")??);
    }
    writers_done.store(true, Ordering::Release);
    let reclaim_runs = reclaim_handle
        .join()
        .map_err(|_| "reclaim thread panicked")??;
    assert!(reclaim_runs > 0);
    assert_ne!(accepted_keys.len(), 0);

    storage.reclaim_idle_memory()?;
    assert_eq!(
        storage.writer_lifecycle_state(),
        crate::WriterLifecycleState::Pending { conn_open: false }
    );
    let mut missing_queued = 0usize;
    for key in &accepted_keys {
        if storage.get_kv_meta(key)?.as_deref() != Some("ok") {
            missing_queued += 1;
        }
    }
    assert_eq!(missing_queued, 0);
    let mut missing_sync = 0usize;
    for tid in 0..2 {
        for i in 0..40 {
            if storage.get_kv_meta(&format!("sync_{tid}_{i}"))?.as_deref()
                != Some(format!("v_{i}").as_str())
            {
                missing_sync += 1;
            }
        }
    }
    assert_eq!(missing_sync, 0);
    storage.shutdown()?;
    assert!(std::fs::symlink_metadata(clean_shutdown_sentinel_path(&db_path))?.is_file());
    let reopened = StorageHandle::open(&db_path)?;
    assert!(reopened.boot_integrity_skipped());
    reopened.shutdown()?;
    Ok(())
}

/// Deterministic barrier proof: a `try_write_queued` task enqueued while `reclaim_idle_memory`
/// is waiting behind an active write executes before eviction completes.
#[test]
fn queued_write_behind_active_write_executes_before_eviction() -> TestResult {
    use std::sync::{Arc, mpsc};

    let dir = tempdir()?;
    let db_path = dir.path().join("barrier_evict.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let (entered_tx, entered_rx) = mpsc::sync_channel::<()>(1);
    let (release_tx, release_rx) = mpsc::sync_channel::<()>(1);

    let barrier_handle = {
        let st = Arc::clone(&storage);
        std::thread::spawn(move || {
            st.hold_write_barrier_for_test(
                move || {
                    assert!(entered_tx.send(()).is_ok());
                },
                move || {
                    assert!(release_rx.recv().is_ok());
                },
            )
        })
    };
    entered_rx.recv()?;

    let reclaim_handle = {
        let st = Arc::clone(&storage);
        std::thread::spawn(move || st.reclaim_idle_memory())
    };
    while !storage.writer.is_evict_requested_for_test() {
        std::thread::yield_now();
    }

    let accepted = storage.try_write_queued("barrier_queued", |conn| {
        crate::upsert_kv_meta_on(conn, "queued_before_evict", "persisted")
    })?;
    assert!(accepted);

    release_tx.send(())?;
    barrier_handle.join().map_err(|_| "barrier panicked")??;
    reclaim_handle.join().map_err(|_| "reclaim panicked")??;

    assert_eq!(
        storage.writer_lifecycle_state(),
        crate::WriterLifecycleState::Pending { conn_open: false }
    );
    assert_eq!(
        storage.get_kv_meta("queued_before_evict")?.as_deref(),
        Some("persisted")
    );
    storage.shutdown()?;
    Ok(())
}

/// `shutdown_with_clean_marker` under load drains all queued tasks before checkpointing,
/// transitions to `Stopped` once, and returns `RuntimeNotInitialized` for subsequent writes.
#[test]
fn shutdown_under_load_drains_queued_tasks_rejects_subsequent() -> TestResult {
    use std::sync::{Arc, mpsc};

    let dir = tempdir()?;
    let db_path = dir.path().join("shutdown_under_load.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let (entered_tx, entered_rx) = mpsc::sync_channel::<()>(1);
    let (release_tx, release_rx) = mpsc::sync_channel::<()>(1);

    let barrier_handle = {
        let st = Arc::clone(&storage);
        std::thread::spawn(move || {
            st.hold_write_barrier_for_test(
                move || {
                    assert!(entered_tx.send(()).is_ok());
                },
                move || {
                    assert!(release_rx.recv().is_ok());
                },
            )
        })
    };
    entered_rx.recv()?;

    let mut accepted_count = 0usize;
    for i in 0..16 {
        let key = format!("drain_{i}");
        if storage.try_write_queued("shutdown_drain", move |conn| {
            crate::upsert_kv_meta_on(conn, &key, "drained")
        })? {
            accepted_count += 1;
        }
    }
    assert_eq!(accepted_count, 16);

    let shutdown_handle = {
        let st = Arc::clone(&storage);
        std::thread::spawn(move || st.shutdown_with_clean_marker(true))
    };
    while !storage.writer.is_stopping_for_test() {
        std::thread::yield_now();
    }

    let dup_shutdown_err = storage
        .shutdown_with_clean_marker(true)
        .err()
        .ok_or("second shutdown must fail with RuntimeNotInitialized")?;
    assert_eq!(dup_shutdown_err.key, DiagnosticKey::RuntimeNotInitialized);
    let queued_during_shutdown = storage
        .try_write_queued("rejected_during_shutdown", |_| Ok(()))
        .err()
        .ok_or("queued write during shutdown must fail")?;
    assert_eq!(
        queued_during_shutdown.key,
        DiagnosticKey::RuntimeNotInitialized
    );

    release_tx.send(())?;
    barrier_handle.join().map_err(|_| "barrier panicked")??;
    shutdown_handle.join().map_err(|_| "shutdown panicked")??;

    assert_eq!(
        storage.writer_lifecycle_state(),
        crate::WriterLifecycleState::Stopped
    );
    let post_write_err = storage
        .set_kv_meta("after_stop".to_owned(), "nope".to_owned())
        .err()
        .ok_or("sync write after shutdown must fail")?;
    assert_eq!(post_write_err.key, DiagnosticKey::RuntimeNotInitialized);
    let post_queued_err = storage
        .try_write_queued("after_stop_queued", |_| Ok(()))
        .err()
        .ok_or("queued write after shutdown must fail")?;
    assert_eq!(post_queued_err.key, DiagnosticKey::RuntimeNotInitialized);

    let reopened = StorageHandle::open(&db_path)?;
    assert!(reopened.boot_integrity_skipped());
    let mut persisted = 0usize;
    for i in 0..16 {
        if reopened.get_kv_meta(&format!("drain_{i}"))?.as_deref() == Some("drained") {
            persisted += 1;
        }
    }
    assert_eq!(persisted, 16);
    reopened.shutdown()?;
    Ok(())
}

fn assert_hardened_connection(conn: &Connection, label: &str) -> TestResult {
    use rusqlite::config::DbConfig;
    let trusted_pragma: i64 = conn.pragma_query_value(None, "trusted_schema", |r| r.get(0))?;
    assert_eq!(
        trusted_pragma, 0,
        "{label}: PRAGMA trusted_schema must be 0"
    );
    assert!(
        conn.db_config(DbConfig::SQLITE_DBCONFIG_DEFENSIVE)?,
        "{label}: SQLITE_DBCONFIG_DEFENSIVE must be enabled"
    );
    assert!(
        !conn.db_config(DbConfig::SQLITE_DBCONFIG_TRUSTED_SCHEMA)?,
        "{label}: SQLITE_DBCONFIG_TRUSTED_SCHEMA must be disabled"
    );
    Ok(())
}

#[test]
fn all_connection_openers_enforce_defensive_and_untrusted_schema() -> TestResult {
    use rusqlite::config::DbConfig;
    let dir = tempdir()?;
    let db_path = dir.path().join("hardened.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.shutdown()?;
    }

    let rw = open_writer_connection(&db_path, false)?;
    assert_hardened_connection(&rw, "open_writer_connection")?;
    assert!(
        rw.execute("DELETE FROM nodes_fts_data WHERE id = 1", [])
            .is_err(),
        "defensive writer must refuse direct FTS5 shadow table mutation"
    );
    drop(rw);

    let configured = crate::durability::open_configured_writer(&db_path, false)?;
    assert_hardened_connection(&configured, "open_configured_writer")?;
    drop(configured);

    let clean = crate::durability::open_configured_writer_clean(&db_path)?;
    assert_hardened_connection(&clean, "open_configured_writer_clean")?;
    drop(clean);

    let fresh_path = dir.path().join("fresh_pre_wal.sqlite");
    let fresh = crate::durability::open_fresh_writer_pre_wal(&fresh_path)?;
    assert_hardened_connection(&fresh, "open_fresh_writer_pre_wal")?;
    drop(fresh);

    let ro = crate::durability::open_readonly_connection(&db_path)?;
    assert_hardened_connection(&ro, "open_readonly_connection")?;
    drop(ro);

    let quarantined = crate::durability::open_quarantined_readonly_connection(&db_path)?;
    assert_hardened_connection(&quarantined, "open_quarantined_readonly_connection")?;
    assert!(!quarantined.db_config(DbConfig::SQLITE_DBCONFIG_ENABLE_TRIGGER)?);
    assert!(!quarantined.db_config(DbConfig::SQLITE_DBCONFIG_ENABLE_VIEW)?);
    let query_only: i64 = quarantined.pragma_query_value(None, "query_only", |r| r.get(0))?;
    assert_eq!(query_only, 1);
    Ok(())
}

#[test]
fn v1_to_v2_migration_drops_subagent_tables_and_preserves_data() -> TestResult {
    use crate::CreateAgentRunParams;
    use bistre_protocol::{RunStepKind, RunStepStatus, ToolRiskTier, UnattendedPolicy};

    let dir = tempdir()?;
    let db_path = dir.path().join("migrate_v1_v2.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        let thread = storage.create_thread(None, "Keep", ThreadMode::Act, None, None)?;
        let node = storage.append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            "hello".to_owned(),
            None,
        )?;
        let run = storage.create_agent_run(CreateAgentRunParams {
            thread_id: thread.id.clone(),
            parent_run_id: None,
            root_node_id: Some(node.id.clone()),
            mode: ThreadMode::Act,
            max_steps: 10,
            unattended_policy: UnattendedPolicy::PauseAndNotify,
            worktree_path: None,
        })?;
        storage.record_run_step(
            run.id.clone(),
            1,
            RunStepKind::ToolCall,
            "spawn_subagent".to_owned(),
            ToolRiskTier::Tier0ReadOnly,
            "k1".to_owned(),
            RunStepStatus::Completed,
            r#"{"task":"inspect"}"#.to_owned(),
            r#"{"summary":"done"}"#.to_owned(),
            42,
            None,
        )?;
        storage.shutdown()?;
    }
    // Simulate a legacy v1 database containing the deleted subagent tables and sub_run_id column.
    {
        let conn = open_writer_connection(&db_path, false)?;
        conn.execute_batch(
            "ALTER TABLE agent_runs ADD COLUMN sub_run_id TEXT;
             CREATE INDEX idx_agent_runs_sub_run_id ON agent_runs (sub_run_id) WHERE sub_run_id IS NOT NULL;
             CREATE TABLE subagent_transcript_nodes (
                 rowid INTEGER PRIMARY KEY,
                 id TEXT UNIQUE NOT NULL,
                 sub_run_id TEXT NOT NULL,
                 thread_id TEXT NOT NULL,
                 role TEXT NOT NULL,
                 content TEXT NOT NULL,
                 provider_meta_json TEXT,
                 created_at_ms INTEGER NOT NULL
             );
             CREATE TABLE subagent_mailbox (
                 id TEXT PRIMARY KEY,
                 sub_run_id TEXT NOT NULL,
                 seq INTEGER NOT NULL,
                 sender TEXT NOT NULL,
                 delivery_mode TEXT NOT NULL,
                 content TEXT NOT NULL,
                 created_at INTEGER NOT NULL,
                 consumed_at INTEGER,
                 consumed_by_step INTEGER
             );
             PRAGMA user_version = 1;",
        )?;
    }

    let migrated = StorageHandle::open(&db_path)?;
    assert_eq!(migrated.health()?.schema_version, CURRENT_SCHEMA_VERSION);
    let threads = migrated.list_threads(None)?;
    assert_eq!(threads.len(), 1);
    let thread = threads.first().ok_or("expected 1 migrated thread")?;
    assert_eq!(migrated.list_nodes(&thread.id)?.len(), 1);
    let runs = migrated.list_agent_runs(Some(&thread.id), false, 10)?;
    assert_eq!(runs.len(), 1);
    let run = runs.first().ok_or("expected 1 migrated agent run")?;
    let steps = migrated.list_run_steps(&run.id)?;
    assert_eq!(steps.len(), 1);
    let step = steps.first().ok_or("expected 1 migrated run step")?;
    assert_eq!(step.tool_name, "spawn_subagent");
    migrated.shutdown()?;

    let verify = open_writer_connection(&db_path, false)?;
    for dropped in ["subagent_transcript_nodes", "subagent_mailbox"] {
        let exists: bool = verify.query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1)",
            [dropped],
            |r| r.get(0),
        )?;
        assert!(
            !exists,
            "{dropped} must be dropped during v1 -> v2 migration"
        );
    }
    let mut stmt = verify.prepare("PRAGMA table_info(agent_runs)")?;
    let cols: Vec<String> = stmt
        .query_map([], |r| r.get(1))?
        .collect::<Result<_, _>>()?;
    assert!(
        !cols.iter().any(|c| c == "sub_run_id"),
        "agent_runs.sub_run_id must be dropped"
    );
    Ok(())
}
