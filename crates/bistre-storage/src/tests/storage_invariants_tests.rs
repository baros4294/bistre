//! Unit tests for storage invariants across durability, read-pool lifecycle,
//! run chunk retention, FTS/trigram/scan fallbacks, wallet reconciliation, and v19 cascade rebuild.

use std::sync::atomic::Ordering;

use bistre_protocol::{DiagnosticKey, NodeRole, ThreadMode, UnattendedPolicy};
use rusqlite::Connection;
use tempfile::tempdir;

use crate::durability::{checkpoint_truncate_checked_with_pool, enable_fts5_secure_delete};
use crate::wal_maintenance::{ChunkKind, StagedChunkWrite};
use crate::wallet_repo::extract_committed_meta_spend;
use crate::{AgentRunUpdate, CreateAgentRunParams, ScopedHistoryQuery, StorageHandle};

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn fts5_secure_delete_only_clears_word_enabled_when_nodes_fts_fails() -> TestResult {
    let conn = Connection::open_in_memory()?;
    conn.execute_batch(
        "CREATE VIRTUAL TABLE nodes_fts USING fts5(content);
         CREATE TABLE memory_entries_fts(x TEXT);",
    )?;
    let status = enable_fts5_secure_delete(&conn)?;
    assert!(
        status.nodes_word,
        "failure on memory_entries_fts must not mark nodes_fts secure-delete disabled"
    );
    assert!(
        !status.memory_entries,
        "failure on memory_entries_fts must mark memory_entries secure-delete disabled"
    );
    Ok(())
}

#[test]
fn checkpoint_truncate_drains_idle_readers_when_wal_is_busy() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("ckpt_drain.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let _thread = storage.create_thread(None, "WalThread", ThreadMode::Act, None, None)?;
    assert!(storage.read_pool.counts().0 > 0);

    let blocker = Connection::open(&db_path)?;
    blocker.execute_batch("BEGIN DEFERRED; SELECT count(*) FROM threads;")?;
    let writer = Connection::open(&db_path)?;
    let res = checkpoint_truncate_checked_with_pool(&writer, 0, Some(&storage.read_pool));
    assert!(
        matches!(res, Err(ref err) if err.key == DiagnosticKey::StorageBusy),
        "expected StorageBusy while external reader holds snapshot, got {res:?}"
    );
    assert_eq!(
        storage.read_pool.counts().0,
        0,
        "busy checkpoint must drain idle pooled readers on first retry"
    );
    blocker.execute_batch("COMMIT;")?;
    Ok(())
}

#[test]
fn read_pool_quiesce_blocks_rewarm_and_drop_closes_while_quiescing() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("pool_cap.sqlite"))?;

    let guard = storage.read_pool.quiesce();
    storage.read_pool.drain_idle();
    storage.read_pool.rewarm();
    assert_eq!(
        storage.read_pool.counts().0,
        0,
        "rewarm must be a no-op while quiescing > 0"
    );
    drop(guard);

    let reader = storage.read_pool.checkout()?;
    storage.read_pool.drain_idle();
    let pool_clone = std::sync::Arc::clone(&storage);
    let (started_tx, started_rx) = std::sync::mpsc::channel();
    let handle = std::thread::spawn(move || {
        assert!(started_tx.send(()).is_ok());
        let q = pool_clone.read_pool.quiesce();
        let idle = pool_clone.read_pool.counts().0;
        drop(q);
        idle
    });
    started_rx.recv()?;
    std::thread::park_timeout(std::time::Duration::from_millis(20));
    drop(reader);
    let idle_while_quiescing = handle.join().map_err(|_| "quiesce thread panicked")?;
    assert_eq!(
        idle_while_quiescing, 0,
        "dropping a reader while quiescing must close it instead of returning to idle"
    );
    Ok(())
}

#[test]
fn update_agent_run_preserves_chunks_for_non_empty_partial_buffer_and_clears_on_empty() -> TestResult
{
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("run_chunks.sqlite"))?;
    let thread = storage.create_thread(None, "ChunkThread", ThreadMode::Act, None, None)?;
    let run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id,
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::default(),
        worktree_path: None,
    })?;
    storage.append_agent_run_chunks(vec![StagedChunkWrite {
        run_id: run.id.clone(),
        kind: ChunkKind::Text,
        seq: 1,
        payload: "hello".to_owned(),
    }])?;

    storage.update_agent_run(
        run.id.clone(),
        AgentRunUpdate {
            partial_text_buffer: Some("hello".to_owned()),
            ..Default::default()
        },
    )?;
    let reader = storage.open_reader()?;
    let count_after_partial: i64 = reader.query_row(
        "SELECT COUNT(*) FROM agent_run_chunks WHERE run_id = ?1",
        [&run.id],
        |r| r.get(0),
    )?;
    assert_eq!(count_after_partial, 1);

    storage.update_agent_run(
        run.id.clone(),
        AgentRunUpdate {
            partial_text_buffer: Some(String::new()),
            ..Default::default()
        },
    )?;
    let count_after_clear: i64 = reader.query_row(
        "SELECT COUNT(*) FROM agent_run_chunks WHERE run_id = ?1",
        [&run.id],
        |r| r.get(0),
    )?;
    assert_eq!(count_after_clear, 0);
    Ok(())
}

#[test]
fn search_nodes_exercises_word_fts_short_scan_trigram_and_non_corrupt_errors() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("search_paths.sqlite"))?;
    let thread = storage.create_thread(None, "SearchThread", ThreadMode::Act, None, None)?;
    storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "xy zw abcdef xqz".to_owned(),
        None,
    )?;

    // Multi-short-token word FTS match (chars == 5 >= 3, must return bracketed FTS hit, not scan).
    let word_hits = storage.search_nodes("xy zw", Some(&thread.id), 10)?;
    assert_eq!(word_hits.len(), 1);
    assert!(
        word_hits
            .first()
            .is_some_and(|h| h.snippet.contains("[xy]"))
    );

    // 2-char substring (< 3): word FTS misses, falls back to LIKE scan (no brackets).
    let short_hits = storage.search_nodes("qz", Some(&thread.id), 10)?;
    assert_eq!(short_hits.len(), 1);
    assert!(
        !short_hits
            .first()
            .is_some_and(|h| h.snippet.contains("[qz]"))
    );

    // 3-char (== 3) and 4-char (> 3) substrings must use trigram FTS (bracketed snippet), not scan.
    let tri_hits = storage.search_nodes("def", Some(&thread.id), 10)?;
    assert_eq!(tri_hits.len(), 1);
    assert!(
        tri_hits
            .first()
            .is_some_and(|h| h.snippet.contains("[def]"))
    );
    let quad_hits = storage.search_nodes("cdef", Some(&thread.id), 10)?;
    assert_eq!(quad_hits.len(), 1);
    assert!(
        quad_hits
            .first()
            .is_some_and(|h| h.snippet.contains("[cdef]"))
    );

    // Non-corrupt SQLite error on trigram table must propagate instead of falling back to scan.
    storage.write(|conn| {
        conn.execute_batch("DROP TABLE nodes_fts_tri;")
            .map_err(crate::map_sqlite_err)?;
        Ok(())
    })?;
    assert!(storage.search_nodes("def", Some(&thread.id), 10).is_err());

    // Non-corrupt SQLite error on word FTS table must propagate instead of falling back to scan.
    storage.write(|conn| {
        conn.execute_batch("DROP TABLE nodes_fts;")
            .map_err(crate::map_sqlite_err)?;
        Ok(())
    })?;
    assert!(storage.search_nodes("xy", Some(&thread.id), 10).is_err());
    Ok(())
}

#[test]
fn scoped_search_enforces_stale_thread_isolation_workspace_filter_and_error_propagation()
-> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("scoped_paths.sqlite"))?;
    storage.write(|conn| {
        crate::project_repo::upsert_workspace_on(conn, "ws_a", "WS A", Some("/tmp/ws_a"), "", 1)?;
        crate::project_repo::upsert_workspace_on(conn, "ws_b", "WS B", Some("/tmp/ws_b"), "", 1)
    })?;
    let t_a = storage.create_thread(Some("ws_a".to_owned()), "A", ThreadMode::Act, None, None)?;
    let t_b = storage.create_thread(Some("ws_b".to_owned()), "B", ThreadMode::Act, None, None)?;
    storage.append_node(
        t_a.id.clone(),
        None,
        NodeRole::User,
        "zephyr token".to_owned(),
        None,
    )?;
    storage.append_node(
        t_b.id.clone(),
        None,
        NodeRole::User,
        "zephyr token".to_owned(),
        None,
    )?;

    // Workspace root filter excludes threads in other workspaces.
    let ws_hits = storage.search_nodes_scoped(
        "zephyr",
        &ScopedHistoryQuery {
            thread_id: &t_a.id,
            workspace_root: Some("/tmp/ws_a"),
            allow_cross_thread: true,
        },
        10,
    )?;
    assert_eq!(ws_hits.len(), 1);
    assert_eq!(
        ws_hits.first().map(|h| h.thread_id.as_str()),
        Some(t_a.id.as_str())
    );

    // Stale-FTS scan respects allow_cross_thread == false.
    storage.fts_stale.store(true, Ordering::Release);
    let stale_hits = storage.search_nodes_scoped(
        "zephyr",
        &ScopedHistoryQuery {
            thread_id: &t_a.id,
            workspace_root: None,
            allow_cross_thread: false,
        },
        10,
    )?;
    storage.fts_stale.store(false, Ordering::Release);
    assert_eq!(stale_hits.len(), 1);
    assert_eq!(
        stale_hits.first().map(|h| h.thread_id.as_str()),
        Some(t_a.id.as_str())
    );

    // Non-corrupt error on nodes_fts propagates instead of scanning.
    storage.write(|conn| {
        conn.execute_batch("DROP TABLE nodes_fts;")
            .map_err(crate::map_sqlite_err)?;
        Ok(())
    })?;
    assert!(
        storage
            .search_nodes_scoped(
                "zephyr",
                &ScopedHistoryQuery {
                    thread_id: &t_a.id,
                    workspace_root: None,
                    allow_cross_thread: false,
                },
                10,
            )
            .is_err()
    );
    Ok(())
}

#[test]
fn scoped_search_corrupt_vtab_respects_thread_scope_and_memory_search_preserves_pinned()
-> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("scoped_corrupt.sqlite"))?;
    let t_a = storage.create_thread(None, "A", ThreadMode::Act, None, None)?;
    let t_b = storage.create_thread(None, "B", ThreadMode::Act, None, None)?;
    storage.append_node(
        t_a.id.clone(),
        None,
        NodeRole::User,
        "quasar_beacon".to_owned(),
        None,
    )?;
    storage.append_node(
        t_b.id.clone(),
        None,
        NodeRole::User,
        "quasar_beacon".to_owned(),
        None,
    )?;

    // Pinned bit round-trips through search_memory_entries.
    storage.upsert_memory_entry(
        None,
        "global".to_owned(),
        String::new(),
        "pin_key".to_owned(),
        "quasar_memory_note".to_owned(),
        Some(t_a.id.clone()),
        true,
    )?;
    let mem_hits = storage.search_memory_entries("quasar_memory_note", Some("global"), None, 10)?;
    assert_eq!(mem_hits.len(), 1);
    assert_eq!(mem_hits.first().map(|m| m.pinned), Some(true));

    // Non-corrupt error on memory_entries_fts propagates instead of scanning while FTS is healthy.
    storage.write(|conn| {
        conn.execute_batch("DROP TABLE memory_entries_fts;")
            .map_err(crate::map_sqlite_err)?;
        Ok(())
    })?;
    assert!(
        storage
            .search_memory_entries("quasar_memory_note", Some("global"), None, 10)
            .is_err()
    );

    // Corrupt nodes_fts_data to trigger SQLITE_CORRUPT_VTAB fallback while keeping thread scope.
    storage.write(|conn| {
        conn.execute("DELETE FROM nodes_fts_data WHERE id = 1", [])
            .map_err(crate::map_sqlite_err)?;
        Ok(())
    })?;
    let corrupt_hits = storage.search_nodes_scoped(
        "quasar_beacon",
        &ScopedHistoryQuery {
            thread_id: &t_a.id,
            workspace_root: None,
            allow_cross_thread: false,
        },
        10,
    )?;
    assert_eq!(corrupt_hits.len(), 1);
    assert_eq!(
        corrupt_hits.first().map(|h| h.thread_id.as_str()),
        Some(t_a.id.as_str())
    );
    Ok(())
}

#[test]
fn extract_committed_meta_spend_enforces_job_id_and_model_matching() {
    let meta = r#"{"request_id":"req-1","provider_id":"openai","model_id":"test-chat-model","cost_micros":500}"#;
    assert!(
        extract_committed_meta_spend(meta, "openai", "test-chat-model", Some("req-1")).is_some()
    );
    assert!(
        extract_committed_meta_spend(meta, "openai", "test-chat-model", Some("req-2")).is_none()
    );
    assert!(extract_committed_meta_spend(meta, "openai", "test-chat-model", Some("   ")).is_some());
    assert!(extract_committed_meta_spend(meta, "openai", "test-other-model", None).is_none());
    assert!(extract_committed_meta_spend(meta, "openai", "", None).is_some());

    let empty_model =
        r#"{"request_id":"req-1","provider_id":"openai","model_id":"","cost_micros":500}"#;
    assert!(extract_committed_meta_spend(empty_model, "openai", "test-chat-model", None).is_some());
}

#[test]
fn v19_migration_rebuilds_tool_execution_intents_missing_on_delete_cascade() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("v18_no_cascade.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    drop(storage);

    let conn = Connection::open(&db_path)?;
    conn.execute_batch(
        "PRAGMA foreign_keys = OFF;
         DROP TABLE tool_execution_intents;
         CREATE TABLE tool_execution_intents (
             run_id TEXT NOT NULL REFERENCES agent_runs(id),
             tool_call_id TEXT NOT NULL,
             idempotency_key TEXT NOT NULL,
             replay_safe INTEGER NOT NULL DEFAULT 0,
             state TEXT NOT NULL,
             updated_at_ms INTEGER NOT NULL,
             PRIMARY KEY (run_id, tool_call_id)
         );
         PRAGMA user_version = 18;
         PRAGMA foreign_keys = ON;",
    )?;
    drop(conn);

    let reopened = StorageHandle::open(&db_path)?;
    let reader = reopened.open_reader()?;
    let ddl: String = reader.query_row(
        "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'tool_execution_intents'",
        [],
        |r| r.get(0),
    )?;
    assert!(
        ddl.to_ascii_uppercase().contains("ON DELETE CASCADE"),
        "v19 migration must rebuild tool_execution_intents with ON DELETE CASCADE, got: {ddl}"
    );
    Ok(())
}

#[test]
fn non_draft_revision_advances_on_non_draft_writes_and_restore_but_not_drafts() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("non_draft_rev.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    assert_eq!(storage.non_draft_revision(), 0);
    assert_eq!(storage.write_commit_count(), 0);

    let thread = storage.create_thread(None, "RevThread", ThreadMode::Act, None, None)?;
    assert_eq!(storage.non_draft_revision(), 1);
    assert_eq!(storage.write_commit_count(), 1);

    storage.save_draft(thread.id.clone(), "draft 1".to_owned())?;
    storage.save_draft(thread.id.clone(), "draft 2".to_owned())?;
    assert_eq!(storage.non_draft_revision(), 1);
    assert_eq!(storage.write_commit_count(), 3);

    storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "hello".to_owned(),
        None,
    )?;
    assert_eq!(storage.non_draft_revision(), 2);
    assert_eq!(storage.write_commit_count(), 4);

    let backup_path = dir.path().join("backup.sqlite3");
    storage.backup_database(&backup_path)?;
    let before_restore = storage.non_draft_revision();
    storage.restore_database(&backup_path)?;
    assert_eq!(storage.non_draft_revision(), before_restore + 1);
    Ok(())
}
