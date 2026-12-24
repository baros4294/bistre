//! SQLite WAL durability, role-aware PRAGMAs, downgrade/corruption fail-closed gates,
//! idempotent migrations, and forensic WAL/FTS5 deletion tests (`D3-01..D3-05`, `D4-05`).

use rusqlite::{Connection, OpenFlags};
use tempfile::tempdir;

use crate::durability::{
    StorageErrorKind, checkpoint_truncate_checked_with_pool, classify_storage_error,
    map_sqlite_err, open_writer_connection, sqlite_cache_size,
};
use crate::schema::{SCHEMA_V1_SQL, SCHEMA_V2_EXPAND_SQL, SCHEMA_V3_EXPAND_SQL};
use crate::{
    CURRENT_SCHEMA_VERSION, ConnectionRole, DEFAULT_ASSISTANT_ID, DEFAULT_WORKSPACE_ID,
    StorageHandle, configure_sqlite_connection,
};
use bistre_protocol::{DiagnosticKey, NodeRole, ThreadMode};

type TestResult = Result<(), Box<dyn std::error::Error>>;

/// Req #1: `user_version > CURRENT_SCHEMA_VERSION` fails closed with typed
/// `StorageDowngradeUnsupported` (parameterized, never hardcoded).
#[test]
fn downgrade_user_version_fails_closed_with_typed_error() -> TestResult {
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
fn corrupt_db_rejected_before_committing_bumped_user_version() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("corrupt_fk.sqlite");
    {
        let conn = open_writer_connection(&db_path, true)?;
        conn.pragma_update(None, "foreign_keys", "OFF")?;
        conn.execute_batch(SCHEMA_V1_SQL)?;
        conn.pragma_update(None, "user_version", 1_u32)?;
        // Insert a dangling node whose thread_id does not exist (FK violation).
        conn.execute(
            "INSERT INTO nodes (id, thread_id, parent_id, role, content, created_at_ms)
             VALUES ('orphan', 'missing-thread', NULL, 'user', 'bad', 1)",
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
fn pre_migration_backup_runs_outside_tx_and_typed_errors_and_cleanup() -> TestResult {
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
#[test]
fn v3_to_v4_migration_handles_pk_collision_and_fk_children() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("v3_fk.sqlite");
    {
        let conn = open_writer_connection(&db_path, true)?;
        configure_sqlite_connection(&conn, ConnectionRole::ReadWrite)?;
        conn.execute_batch(SCHEMA_V1_SQL)?;
        conn.execute_batch(
            "ALTER TABLE threads ADD COLUMN is_pinned INTEGER NOT NULL DEFAULT 0;
             ALTER TABLE threads ADD COLUMN topic TEXT NOT NULL DEFAULT 'general';
             ALTER TABLE threads ADD COLUMN assistant_id TEXT NOT NULL DEFAULT 'bistre_archivist';",
        )?;
        conn.execute_batch(SCHEMA_V2_EXPAND_SQL)?;
        conn.execute_batch(SCHEMA_V3_EXPAND_SQL)?;
        // Seed BOTH `default_assistant` AND legacy builtins (PK collision trap) plus a thread referencing them.
        conn.execute(
            "INSERT INTO workspaces (id, name, root_path, created_at_ms) VALUES (?1, 'W', NULL, 1)",
            [DEFAULT_WORKSPACE_ID],
        )?;
        conn.execute_batch(
            "INSERT INTO assistants (id, name, role_subtitle, system_prompt, default_mode, badge_code, is_builtin, created_at_ms)
             VALUES ('default_assistant', 'Default', '', '', 'chat', 'DF', 1, 1),
                    ('bistre_archivist', 'Archivist', '', '', 'chat', 'AR', 1, 2),
                    ('bistre_craftsman', 'Craftsman', '', '', 'chat', 'CR', 1, 3);
             INSERT INTO threads (id, workspace_id, title, mode, topic, assistant_id, is_pinned, created_at_ms, updated_at_ms)
             VALUES ('t1', '00000000-0000-7000-8000-000000000001', 'First Folio', 'chat', 'general', 'bistre_archivist', 0, 1, 1),
                    ('t2', '00000000-0000-7000-8000-000000000001', 'Kept', 'chat', 'general', 'bistre_craftsman', 0, 1, 1);",
        )?;
        conn.pragma_update(None, "user_version", 3_u32)?;
    }

    let storage = StorageHandle::open(&db_path)?;
    assert_eq!(storage.health()?.schema_version, CURRENT_SCHEMA_VERSION);
    let assistants = storage.list_assistants()?;
    assert_eq!(assistants.len(), 1);
    assert_eq!(
        assistants.first().map(|a| (a.id.as_str(), a.is_builtin)),
        Some((DEFAULT_ASSISTANT_ID, true))
    );
    let t1 = storage.get_thread("t1")?.ok_or("missing t1")?;
    let t2 = storage.get_thread("t2")?.ok_or("missing t2")?;
    assert_eq!(t1.assistant_id, DEFAULT_ASSISTANT_ID);
    assert_eq!(t1.title, "New chat");
    assert_eq!(t2.assistant_id, DEFAULT_ASSISTANT_ID);
    Ok(())
}

/// Req #3: `v7->v8` is idempotent when `run_steps.result_overflow` already exists.
#[test]
fn v7_to_v8_migration_is_idempotent_with_existing_column() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("v7_idempotent.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.shutdown()?;
    }
    // Stamp back to v7 while keeping `run_steps.result_overflow` already present.
    {
        let conn = open_writer_connection(&db_path, false)?;
        conn.pragma_update(None, "user_version", 7_u32)?;
    }
    let storage = StorageHandle::open(&db_path)?;
    assert_eq!(storage.health()?.schema_version, CURRENT_SCHEMA_VERSION);
    Ok(())
}

/// Req #4: Role-aware PRAGMAs (`ReadWrite` vs `ReadOnly`) enforce durability without `SQLITE_READONLY`.
#[test]
fn role_aware_pragmas_enforce_durability_and_readonly_isolation() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("roles.sqlite");
    let storage = StorageHandle::open(&db_path)?;

    assert_eq!(sqlite_cache_size(ConnectionRole::ReadWrite, true), -2000);
    assert_eq!(sqlite_cache_size(ConnectionRole::ReadWrite, false), -8000);
    assert_eq!(sqlite_cache_size(ConnectionRole::ReadOnly, true), -512);
    assert_eq!(sqlite_cache_size(ConnectionRole::ReadOnly, false), -2000);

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
fn delete_thread_scrubs_wal_fts5_backups_and_detects_busy_checkpoint() -> TestResult {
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

    let bak = dir.path().join("forensic.sqlite.pre-v15.bak");
    bistre_protocol::atomic_write_bytes(&bak, canary.as_bytes())?;

    storage.delete_thread(thread.id)?;
    storage.flush_forensic_scrub()?;
    assert!(
        std::fs::symlink_metadata(&bak).is_err(),
        "A-121: pre-migration bak must be pruned"
    );

    let wal_path = dir.path().join("forensic.sqlite-wal");
    if let Ok(wal_bytes) = std::fs::read(&wal_path) {
        assert!(
            !wal_bytes
                .windows(canary.len())
                .any(|w| w == canary.as_bytes()),
            "deleted plaintext must not survive in -wal"
        );
    }
    let check_conn = open_writer_connection(&db_path, false)?;
    for (shadow, needle) in [
        ("nodes_fts_data", canary.as_bytes()),
        ("nodes_fts_tri_data", b"xyz" as &[u8]),
    ] {
        let mut stmt = check_conn.prepare(&format!("SELECT block FROM {shadow}"))?;
        let blocks = stmt
            .query_map([], |r| r.get::<_, Vec<u8>>(0))?
            .collect::<Result<Vec<_>, _>>()?;
        assert!(
            !blocks
                .iter()
                .any(|b| b.windows(needle.len()).any(|w| w == needle)),
            "deleted plaintext must not survive in FTS5 shadow table {shadow}"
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
fn export_thread_json_sanitizes_volatile_provider_metadata() -> TestResult {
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
fn sanitize_portable_meta_scrubs_continuation_segments_and_keeps_portable_fields() -> TestResult {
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
fn delete_thread_allows_concurrent_readers_and_rewarms_after_scrub() -> TestResult {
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

    storage.flush_forensic_scrub()?;
    assert_eq!(storage.read_pool.counts(), (2, 0));
    assert_eq!(storage.list_nodes(&t2.id)?.len(), 1);

    let check_conn = open_writer_connection(&db_path, false)?;
    for (shadow, needle) in [
        ("nodes_fts_data", canary.as_bytes()),
        ("nodes_fts_tri_data", b"xyz" as &[u8]),
    ] {
        let mut stmt = check_conn.prepare(&format!("SELECT block FROM {shadow}"))?;
        let blocks = stmt
            .query_map([], |r| r.get::<_, Vec<u8>>(0))?
            .collect::<Result<Vec<_>, _>>()?;
        assert!(
            !blocks
                .iter()
                .any(|b| b.windows(needle.len()).any(|w| w == needle)),
            "deleted plaintext must not survive in {shadow}"
        );
    }
    Ok(())
}

/// Crash-recovery replay: if the process exits after setting `storage.forensic_scrub_pending`
/// and before background scrub completes, `StorageHandle::open` finishes trigram scrub, WAL
/// truncation, and `.pre-v*.bak` pruning before serving queries.
#[test]
fn startup_replays_pending_forensic_scrub_after_crash() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("crash_scrub.sqlite");
    let canary = "CRASH_REPLAY_CANARY_88421";
    let thread_id = {
        let storage = StorageHandle::open(&db_path)?;
        let thread = storage.create_thread(None, "CrashSecret", ThreadMode::Act, None, None)?;
        storage.append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            format!("Confidential {canary}"),
            None,
        )?;
        storage.shutdown()?;
        thread.id
    };

    // Simulate a delete commit followed immediately by a crash before background scrub runs.
    {
        let conn = open_writer_connection(&db_path, false)?;
        configure_sqlite_connection(&conn, ConnectionRole::ReadWrite)?;
        conn.execute("DELETE FROM threads WHERE id = ?1", [&thread_id])?;
        crate::forensic_scrub::mark_forensic_scrub_pending(&conn)?;
    }
    let bak = dir.path().join("crash_scrub.sqlite.pre-v18.bak");
    bistre_protocol::atomic_write_bytes(&bak, canary.as_bytes())?;

    let reopened = StorageHandle::open(&db_path)?;
    assert_eq!(
        reopened.get_kv_meta(crate::forensic_scrub::KV_FORENSIC_SCRUB_PENDING_KEY)?,
        None
    );
    assert!(
        std::fs::symlink_metadata(&bak).is_err(),
        "startup replay must prune pre-migration backups"
    );

    let wal_path = dir.path().join("crash_scrub.sqlite-wal");
    if let Ok(wal_bytes) = std::fs::read(&wal_path) {
        assert!(
            !wal_bytes
                .windows(canary.len())
                .any(|w| w == canary.as_bytes()),
            "startup replay must truncate deleted plaintext from -wal"
        );
    }
    let check_conn = open_writer_connection(&db_path, false)?;
    for (shadow, needle) in [
        ("nodes_fts_data", canary.as_bytes()),
        ("nodes_fts_tri_data", b"884" as &[u8]),
    ] {
        let mut stmt = check_conn.prepare(&format!("SELECT block FROM {shadow}"))?;
        let blocks = stmt
            .query_map([], |r| r.get::<_, Vec<u8>>(0))?
            .collect::<Result<Vec<_>, _>>()?;
        assert!(
            !blocks
                .iter()
                .any(|b| b.windows(needle.len()).any(|w| w == needle)),
            "startup replay must scrub deleted plaintext from {shadow}"
        );
    }
    reopened.shutdown()?;
    Ok(())
}

/// Deterministic checks for `next_scrub_wait` deadline boundaries, future coalescing delay in
/// `schedule_forensic_scrub`, and single-node deletion forensic scrubbing.
#[test]
fn forensic_scrub_coalescing_deadline_and_single_node_delete() -> TestResult {
    use std::sync::Mutex;
    use std::time::{Duration, Instant};

    let empty = Mutex::new(None);
    assert_eq!(crate::forensic_scrub::next_scrub_wait(&empty), None);

    let future = Mutex::new(Some(Instant::now() + Duration::from_secs(10)));
    let remaining = crate::forensic_scrub::next_scrub_wait(&future)
        .ok_or("expected non-empty wait before deadline")?;
    assert!(remaining > Duration::ZERO);
    assert!(bistre_protocol::lock_or_recover(&future, "test_future").is_some());

    let elapsed = Instant::now()
        .checked_sub(Duration::from_secs(1))
        .unwrap_or_else(Instant::now);
    let past = Mutex::new(Some(elapsed));
    assert_eq!(
        crate::forensic_scrub::next_scrub_wait(&past),
        Some(Duration::ZERO)
    );
    assert!(bistre_protocol::lock_or_recover(&past, "test_past").is_none());

    let dir = tempdir()?;
    let db_path = dir.path().join("coalesce_node.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let before = Instant::now();
    storage.schedule_forensic_scrub();
    let armed = *bistre_protocol::lock_or_recover(&storage.forensic_scrub_deadline, "test_armed");
    assert!(
        armed.is_some_and(|deadline| deadline > before),
        "coalescing deadline must be scheduled strictly in the future"
    );

    let thread = storage.create_thread(None, "NodeDel", ThreadMode::Act, None, None)?;
    let node = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "Single node QZX_CANARY_771".to_owned(),
        None,
    )?;
    storage.delete_node(thread.id, node.id)?;
    storage.flush_forensic_scrub()?;

    let check_conn = open_writer_connection(&db_path, false)?;
    let mut stmt = check_conn.prepare("SELECT block FROM nodes_fts_tri_data")?;
    let blocks = stmt
        .query_map([], |r| r.get::<_, Vec<u8>>(0))?
        .collect::<Result<Vec<_>, _>>()?;
    assert!(
        !blocks.iter().any(|b| b.windows(3).any(|w| w == b"qzx")),
        "delete_node + flush_forensic_scrub must purge deleted trigrams"
    );
    Ok(())
}

/// `clear_thread_messages` must skip pending forensic scrub on empty threads and purge trigrams
/// when rows are deleted; `delete_from_node` must purge deleted subtree trigrams.
#[test]
fn delete_from_node_and_clear_thread_messages_forensic_scrub() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("clear_and_subtree_scrub.sqlite");
    let storage = StorageHandle::open(&db_path)?;

    let empty_thread = storage.create_thread(None, "Empty", ThreadMode::Act, None, None)?;
    storage.clear_thread_messages(empty_thread.id)?;
    assert_eq!(
        storage.get_kv_meta(crate::forensic_scrub::KV_FORENSIC_SCRUB_PENDING_KEY)?,
        None
    );
    assert!(
        bistre_protocol::lock_or_recover(&storage.forensic_scrub_deadline, "test_empty_clear")
            .is_none(),
        "clearing an empty thread must not arm forensic scrub"
    );

    let clear_thread = storage.create_thread(None, "Clear", ThreadMode::Act, None, None)?;
    storage.append_node(
        clear_thread.id.clone(),
        None,
        NodeRole::User,
        "Clear thread VKW_CANARY_918".to_owned(),
        None,
    )?;
    storage.clear_thread_messages(clear_thread.id)?;
    storage.flush_forensic_scrub()?;

    let check_conn = open_writer_connection(&db_path, false)?;
    let has_trigram = |needle: &[u8]| -> Result<bool, Box<dyn std::error::Error>> {
        let mut stmt = check_conn.prepare("SELECT block FROM nodes_fts_tri_data")?;
        let blocks = stmt
            .query_map([], |r| r.get::<_, Vec<u8>>(0))?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(blocks
            .iter()
            .any(|b| b.windows(needle.len()).any(|w| w == needle)))
    };
    assert!(
        !has_trigram(b"vkw")?,
        "clear_thread_messages + flush_forensic_scrub must purge deleted trigrams"
    );

    let sub_thread = storage.create_thread(None, "Subtree", ThreadMode::Act, None, None)?;
    let root = storage.append_node(
        sub_thread.id.clone(),
        None,
        NodeRole::User,
        "Root ZPQ_CANARY_412".to_owned(),
        None,
    )?;
    storage.append_node(
        sub_thread.id.clone(),
        Some(root.id.clone()),
        NodeRole::Assistant,
        "Child reply".to_owned(),
        None,
    )?;
    storage.delete_from_node(sub_thread.id, root.id)?;
    storage.flush_forensic_scrub()?;
    assert!(
        !has_trigram(b"zpq")?,
        "delete_from_node + flush_forensic_scrub must purge deleted subtree trigrams"
    );
    Ok(())
}

/// Clean restart after `shutdown()` takes the O(1) fast path without running synchronous
/// `PRAGMA integrity_check` or synchronous `cleanup_orphaned_logs`, and clears
/// `storage.clean_shutdown` lazily on the first write transaction.
#[test]
fn clean_shutdown_fast_path_skips_sync_integrity_and_log_cleanup() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("clean_fast_path.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        assert_eq!(
            storage.startup_integrity_mode(),
            crate::StartupIntegrityMode::FullMigrationCheck
        );
        assert!(storage.bootstrap_integrity_verified());
        storage.create_thread(None, "Seed", ThreadMode::Act, None, None)?;
        storage.shutdown()?;
    }

    let log_dir = dir.path().join("task_logs");
    std::fs::create_dir_all(&log_dir)?;
    let orphan_log = log_dir.join("orphan_fast_path.log");
    bistre_protocol::atomic_write_bytes(&orphan_log, b"orphan")?;

    let reopened = StorageHandle::open(&db_path)?;
    assert_eq!(
        reopened.startup_integrity_mode(),
        crate::StartupIntegrityMode::CleanFastPath
    );
    assert!(
        !reopened.bootstrap_integrity_verified(),
        "clean restart must defer deep PRAGMA integrity_check off StorageHandle::open"
    );
    assert!(
        std::fs::symlink_metadata(&orphan_log).is_ok(),
        "clean restart must not run synchronous cleanup_orphaned_logs before returning"
    );
    assert_eq!(
        reopened.get_kv_meta(crate::maintenance::post_boot::KV_CLEAN_SHUTDOWN_KEY)?,
        Some("1".to_owned()),
        "read-only cold start must keep storage.clean_shutdown intact without a sync write"
    );

    reopened.set_kv_meta("test.dirty_trigger".to_owned(), "yes".to_owned())?;
    assert_eq!(
        reopened.get_kv_meta(crate::maintenance::post_boot::KV_CLEAN_SHUTDOWN_KEY)?,
        None,
        "first write transaction must lazily clear storage.clean_shutdown"
    );
    reopened.shutdown()?;
    Ok(())
}

/// `prune_pre_migration_backups` retains highest numeric versions, supports `keep_latest == 0`,
/// ignores non-numeric suffixes, and leaves `.pre-restore-*.bak` files untouched.
#[test]
fn prune_pre_migration_backups_enforces_numeric_order_and_isolation() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("mig.sqlite");
    let files = [
        "mig.sqlite.pre-v2.bak",
        "mig.sqlite.pre-v9.bak",
        "mig.sqlite.pre-v10.bak",
        "mig.sqlite.pre-vabc.bak",
        "mig.sqlite.pre-v-1.bak",
        "mig.sqlite.pre-restore-100.bak",
    ];
    for name in files {
        bistre_protocol::atomic_write_bytes(&dir.path().join(name), b"x")?;
    }
    let exists = |name: &str| std::fs::symlink_metadata(dir.path().join(name)).is_ok();
    crate::backup::prune_pre_migration_backups(&db_path, 1);
    assert!(!exists("mig.sqlite.pre-v2.bak") && !exists("mig.sqlite.pre-v9.bak"));
    assert!(exists("mig.sqlite.pre-v10.bak") && exists("mig.sqlite.pre-vabc.bak"));
    assert!(exists("mig.sqlite.pre-v-1.bak") && exists("mig.sqlite.pre-restore-100.bak"));
    crate::backup::prune_pre_migration_backups(&db_path, 0);
    assert!(!exists("mig.sqlite.pre-v10.bak") && exists("mig.sqlite.pre-restore-100.bak"));
    Ok(())
}

#[test]
fn android_sqlite_tuning_shrinks_readonly_memory() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("shrink.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    assert_eq!(storage.read_pool.counts(), (0, 0));
    let _snap = storage.load_boot_snapshot(60)?;
    storage.read_pool.rewarm();
    assert_eq!(
        storage.read_pool.counts(),
        (crate::read_pool::INITIAL_READ_POOL_SIZE, 0)
    );
    let reader = storage.open_reader()?;
    reader.execute_batch("PRAGMA shrink_memory;")?;
    let query_only: i64 = reader.pragma_query_value(None, "query_only", |r| r.get(0))?;
    assert_eq!(query_only, 1);
    drop(reader);
    storage.shutdown()?;
    Ok(())
}

#[test]
fn concurrent_rewarm_caps_idle_pool() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("rewarm_race.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    for _ in 0..8 {
        storage.read_pool.drain_idle();
        let barrier = std::sync::Arc::new(std::sync::Barrier::new(4));
        let mut handles = Vec::with_capacity(4);
        for _ in 0..4 {
            let pool = storage.read_pool.clone();
            let b = std::sync::Arc::clone(&barrier);
            handles.push(std::thread::spawn(move || {
                b.wait();
                pool.rewarm();
            }));
        }
        for handle in handles {
            if handle.join().is_err() {
                return Err("rewarm worker panicked".into());
            }
        }
        assert_eq!(
            storage.read_pool.counts(),
            (crate::read_pool::INITIAL_READ_POOL_SIZE, 0),
            "concurrent rewarm must not overshoot INITIAL_READ_POOL_SIZE"
        );
    }
    storage.shutdown()?;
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
