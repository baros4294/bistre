//! Non-mocked integration and crash-recovery regression tests for `bistre-storage`:
//! abrupt-drop WAL recovery, tampered clean-sentinel fail-closed checks, FTS5 `pgsz = 4096`
//! preservation, DAG delete/truncate orphan cleanup, and concurrent-reader WAL checkpointing.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use bistre_protocol::{CreateTodoInput, NodeRole, RunStatus, ThreadMode, UnattendedPolicy};
use bistre_storage::durability::{clean_shutdown_sentinel_path, verify_db_integrity};
use bistre_storage::wal_maintenance::{ChunkKind, StagedChunkWrite};
use bistre_storage::{CreateAgentRunParams, StorageHandle};
use rusqlite::Connection;
use tempfile::tempdir;

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn unclean_drop_fix_wal_keeps_fts() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("crash_recovery.sqlite");

    let (thread_id, run_id) = {
        let storage = StorageHandle::open(&db_path)?;
        let thread = storage.create_thread(None, "Crash Recovery", ThreadMode::Act, None, None)?;
        let user = storage.append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            "durable_crash_marker_alpha".to_owned(),
            None,
        )?;
        let run = storage.create_agent_run(CreateAgentRunParams {
            thread_id: thread.id.clone(),
            parent_run_id: None,
            root_node_id: Some(user.id),
            mode: ThreadMode::Act,
            max_steps: 4,
            unattended_policy: UnattendedPolicy::default(),
            worktree_path: None,
        })?;
        storage.append_agent_run_chunks(vec![StagedChunkWrite {
            run_id: run.id.clone(),
            kind: ChunkKind::Text,
            seq: 0,
            payload: "streamed-before-crash".to_owned(),
        }])?;
        // Drop without calling `shutdown()` to simulate abrupt termination without `.clean`.
        (thread.id, run.id)
    };

    assert!(std::fs::symlink_metadata(clean_shutdown_sentinel_path(&db_path)).is_err());

    let reopened = StorageHandle::open(&db_path)?;
    assert!(!reopened.boot_integrity_skipped());

    let nodes = reopened.list_nodes(&thread_id)?;
    assert_eq!(nodes.len(), 1);
    assert_eq!(
        nodes.first().map(|n| n.content.as_str()),
        Some("durable_crash_marker_alpha")
    );

    let batch = reopened.reconcile_cold_boot_atomic(2_000)?;
    assert_eq!(batch.recovered_runs.len(), 1);
    let rec = batch
        .recovered_runs
        .first()
        .ok_or("missing recovered run")?;
    assert_eq!(rec.id, run_id);
    assert_eq!(rec.status, RunStatus::Running);
    assert_eq!(rec.partial_text_buffer, "streamed-before-crash");
    assert_eq!(
        batch.actions,
        vec![bistre_protocol::run_machine::RecoveryAction::AutoResume {
            run_id,
            thread_id: thread_id.clone(),
        }]
    );

    let ro = Connection::open(&db_path)?;
    verify_db_integrity(&ro, &db_path)?;
    let nodes_pgsz: i64 =
        ro.query_row("SELECT v FROM nodes_fts_config WHERE k = 'pgsz'", [], |r| {
            r.get(0)
        })?;
    let cjk_pgsz: i64 = ro.query_row(
        "SELECT v FROM nodes_fts_cjk_config WHERE k = 'pgsz'",
        [],
        |r| r.get(0),
    )?;
    assert_eq!(nodes_pgsz, 4096);
    assert_eq!(cjk_pgsz, 4096);
    drop(ro);

    let stats = reopened.shutdown()?;
    assert_eq!(stats.busy, 0);
    let wal_len =
        std::fs::metadata(dir.path().join("crash_recovery.sqlite-wal")).map_or(0, |m| m.len());
    assert_eq!(wal_len, 0);
    assert!(std::fs::symlink_metadata(clean_shutdown_sentinel_path(&db_path)).is_ok());
    Ok(())
}

#[test]
fn tampered_ok_sentinel_forces_full() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("sentinel_tamper.sqlite");

    let thread_id = {
        let storage = StorageHandle::open(&db_path)?;
        let thread = storage.create_thread(None, "Sentinel Test", ThreadMode::Act, None, None)?;
        storage.append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            "sentinel_payload".to_owned(),
            None,
        )?;
        let _stats = storage.shutdown()?;
        thread.id
    };

    let sentinel_path = clean_shutdown_sentinel_path(&db_path);
    assert!(std::fs::symlink_metadata(&sentinel_path).is_ok());
    bistre_protocol::atomic_write_bytes(&sentinel_path, b"CORRUPT")?;

    let reopened = StorageHandle::open(&db_path)?;
    assert!(
        !reopened.boot_integrity_skipped(),
        "tampered .clean sentinel must fail closed and run full integrity check"
    );
    assert_eq!(reopened.list_nodes(&thread_id)?.len(), 1);
    let _stats = reopened.shutdown()?;
    Ok(())
}

#[test]
fn dag_del_truncate_leave_zero() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("dag_orphans.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let t = storage.create_thread(None, "Orphan Audit", ThreadMode::Act, None, None)?;
    let n1 = storage.append_node(
        t.id.clone(),
        None,
        NodeRole::User,
        "root msg".to_owned(),
        None,
    )?;
    let n2 = storage.append_node(
        t.id.clone(),
        Some(n1.id.clone()),
        NodeRole::Assistant,
        "mid reply".to_owned(),
        None,
    )?;
    let n3 = storage.append_node(
        t.id.clone(),
        Some(n2.id.clone()),
        NodeRole::User,
        "leaf followup".to_owned(),
        None,
    )?;

    let _todo = storage.create_todo(CreateTodoInput {
        thread_id: t.id.clone(),
        title: "Anchored task".to_owned(),
        created_at_node_id: Some(n2.id.clone()),
        ..CreateTodoInput::default()
    })?;
    let _run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: t.id.clone(),
        parent_run_id: None,
        root_node_id: Some(n2.id.clone()),
        mode: ThreadMode::Act,
        max_steps: 2,
        unattended_policy: UnattendedPolicy::default(),
        worktree_path: None,
    })?;
    storage.set_kv_meta(
        format!("thread_pinned_nodes:{}", t.id),
        serde_json::to_string(&vec![n2.id.clone(), n3.id.clone()])?,
    )?;
    storage.set_kv_meta(format!("thread_context_start:{}", t.id), n2.id.clone())?;

    // Delete intermediate node, then clear remaining messages.
    storage.delete_node(t.id.clone(), n2.id)?;
    assert_eq!(storage.list_nodes(&t.id)?.len(), 2);
    assert!(
        storage
            .get_kv_meta(&format!("thread_context_start:{}", t.id))?
            .is_none()
    );

    storage.clear_thread_messages(t.id.clone())?;
    assert_eq!(storage.list_nodes(&t.id)?.len(), 0);
    assert!(
        storage
            .get_kv_meta(&format!("thread_pinned_nodes:{}", t.id))?
            .is_none()
    );

    let _stats = storage.shutdown()?;
    let conn = Connection::open(&db_path)?;
    verify_db_integrity(&conn, &db_path)?;
    let orphan_edges: i64 = conn.query_row(
        "SELECT COUNT(*) FROM dag_edges WHERE thread_id = ?1",
        [&t.id],
        |r| r.get(0),
    )?;
    let orphan_refs: i64 = conn.query_row(
        "SELECT COUNT(*) FROM dag_refs WHERE thread_id = ?1",
        [&t.id],
        |r| r.get(0),
    )?;
    let orphan_run_roots: i64 = conn.query_row(
        "SELECT COUNT(*) FROM agent_runs WHERE thread_id = ?1 AND root_node_id IS NOT NULL",
        [&t.id],
        |r| r.get(0),
    )?;
    assert_eq!((orphan_edges, orphan_refs, orphan_run_roots), (0, 0, 0));
    Ok(())
}

#[test]
fn wal_ckpt_truncates_parallel() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("concurrent_wal.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let t = storage.create_thread(None, "Concurrent WAL", ThreadMode::Act, None, None)?;
    for idx in 0..12_u32 {
        storage.append_node(
            t.id.clone(),
            None,
            NodeRole::User,
            format!("wal-entry-{idx}"),
            None,
        )?;
    }

    let stop = Arc::new(AtomicBool::new(false));
    let barrier = Arc::new(std::sync::Barrier::new(4));
    let mut readers = Vec::new();
    for _ in 0..3 {
        let handle = Arc::clone(&storage);
        let flag = Arc::clone(&stop);
        let gate = Arc::clone(&barrier);
        let tid = t.id.clone();
        readers.push(std::thread::spawn(move || -> usize {
            let mut reads = usize::from(handle.list_nodes(&tid).is_ok());
            gate.wait();
            while !flag.load(Ordering::Acquire) {
                if handle.list_nodes(&tid).is_ok() {
                    reads += 1;
                }
            }
            reads
        }));
    }

    barrier.wait();
    let ckpt = storage.checkpoint_wal_lightweight()?;
    assert_eq!(ckpt.busy, 0);
    let reclaim = storage.reclaim_storage()?;
    assert_eq!(reclaim.busy, 0);

    stop.store(true, Ordering::Release);
    for reader in readers {
        let count = reader.join().map_err(|_| "reader thread panicked")?;
        assert!(count > 0);
    }

    let _stats = storage.shutdown()?;
    let wal_len =
        std::fs::metadata(dir.path().join("concurrent_wal.sqlite-wal")).map_or(0, |m| m.len());
    assert_eq!(wal_len, 0);
    Ok(())
}
