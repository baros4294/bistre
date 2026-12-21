use bistre_protocol::{
    DiagnosticKey, NodeRole, ProjectRecord, ThreadMode, ThreadPatch, UnattendedPolicy,
};

use crate::{CreateAgentRunParams, DEFAULT_WORKSPACE_ID, StorageHandle};

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn move_threads_to_project_batch_moves_atomically_and_rejects_unknown_project() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("batch_move.db"))?;
    let project = storage.save_project(ProjectRecord {
        name: "Alpha".to_owned(),
        ..ProjectRecord::default()
    })?;
    let t1 = storage.create_thread(None, "First", ThreadMode::Act, None, None)?;
    let t2 = storage.create_thread(None, "Second", ThreadMode::Act, None, None)?;

    let Err(err) = storage.move_threads_to_project_batch(
        vec![t1.id.clone(), t2.id.clone()],
        Some("unknown-project-id".to_owned()),
    ) else {
        return Err("unknown project id must fail".into());
    };
    assert_eq!(err.key, DiagnosticKey::StorageNotFound);
    assert_eq!(
        storage.get_thread(&t1.id)?.map(|t| t.workspace_id),
        Some(DEFAULT_WORKSPACE_ID.to_owned())
    );
    assert_eq!(
        storage.get_thread(&t2.id)?.map(|t| t.workspace_id),
        Some(DEFAULT_WORKSPACE_ID.to_owned())
    );

    let moved = storage.move_threads_to_project_batch(
        vec![t1.id.clone(), t2.id.clone(), t1.id.clone()],
        Some(project.id.clone()),
    )?;
    assert_eq!(moved, 2);
    assert_eq!(
        storage.get_thread(&t1.id)?.map(|t| t.workspace_id),
        Some(project.id.clone())
    );
    assert_eq!(
        storage.get_thread(&t2.id)?.map(|t| t.workspace_id),
        Some(project.id)
    );

    let moved_back =
        storage.move_threads_to_project_batch(vec![t1.id.clone(), t2.id.clone()], None)?;
    assert_eq!(moved_back, 2);
    assert_eq!(
        storage.get_thread(&t1.id)?.map(|t| t.workspace_id),
        Some(DEFAULT_WORKSPACE_ID.to_owned())
    );
    assert_eq!(
        storage.get_thread(&t2.id)?.map(|t| t.workspace_id),
        Some(DEFAULT_WORKSPACE_ID.to_owned())
    );
    Ok(())
}

#[test]
fn move_thread_to_project_updates_workspace_and_rejects_missing_project_or_thread() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("single_move.db"))?;
    let project = storage.save_project(ProjectRecord {
        name: "Single".to_owned(),
        ..ProjectRecord::default()
    })?;
    let thread = storage.create_thread(None, "Solo", ThreadMode::Act, None, None)?;

    let Err(err) =
        storage.move_thread_to_project(thread.id.clone(), Some("unknown-project-id".to_owned()))
    else {
        return Err("unknown project id must fail".into());
    };
    assert_eq!(err.key, DiagnosticKey::StorageNotFound);

    let Err(err) =
        storage.move_thread_to_project("missing-thread-id".to_owned(), Some(project.id.clone()))
    else {
        return Err("missing thread id must fail".into());
    };
    assert_eq!(err.key, DiagnosticKey::StorageNotFound);

    storage.move_thread_to_project(thread.id.clone(), Some(project.id.clone()))?;
    assert_eq!(
        storage.get_thread(&thread.id)?.map(|t| t.workspace_id),
        Some(project.id)
    );

    storage.move_thread_to_project(thread.id.clone(), None)?;
    assert_eq!(
        storage.get_thread(&thread.id)?.map(|t| t.workspace_id),
        Some(DEFAULT_WORKSPACE_ID.to_owned())
    );
    Ok(())
}

#[test]
fn update_thread_patch_supports_workspace_id_and_rejects_unknown_workspace() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("patch_ws.db"))?;
    let project = storage.save_project(ProjectRecord {
        name: "Beta".to_owned(),
        ..ProjectRecord::default()
    })?;
    let thread = storage.create_thread(None, "Chat", ThreadMode::Act, None, None)?;

    let Err(err) = storage.update_thread(
        thread.id.clone(),
        ThreadPatch {
            workspace_id: Some("missing-workspace".to_owned()),
            ..ThreadPatch::default()
        },
    ) else {
        return Err("unknown workspace must fail".into());
    };
    assert_eq!(err.key, DiagnosticKey::StorageNotFound);

    let updated = storage.update_thread(
        thread.id.clone(),
        ThreadPatch {
            workspace_id: Some(project.id.clone()),
            ..ThreadPatch::default()
        },
    )?;
    assert_eq!(updated.workspace_id, project.id);
    assert_eq!(
        storage.get_thread(&thread.id)?.map(|t| t.workspace_id),
        Some(project.id)
    );
    Ok(())
}

#[test]
fn set_threads_pinned_batch_updates_pin_state_atomically() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("batch_pin.db"))?;
    let t1 = storage.create_thread(None, "One", ThreadMode::Act, None, None)?;
    let t2 = storage.create_thread(None, "Two", ThreadMode::Act, None, None)?;

    let pinned = storage.set_threads_pinned_batch(vec![t1.id.clone(), t2.id.clone()], true)?;
    assert_eq!(pinned, 2);
    assert_eq!(storage.get_thread(&t1.id)?.map(|t| t.is_pinned), Some(true));
    assert_eq!(storage.get_thread(&t2.id)?.map(|t| t.is_pinned), Some(true));

    let unpinned = storage.set_threads_pinned_batch(vec![t1.id.clone(), t2.id.clone()], false)?;
    assert_eq!(unpinned, 2);
    assert_eq!(
        storage.get_thread(&t1.id)?.map(|t| t.is_pinned),
        Some(false)
    );
    assert_eq!(
        storage.get_thread(&t2.id)?.map(|t| t.is_pinned),
        Some(false)
    );
    Ok(())
}

#[test]
fn delete_threads_batch_removes_threads_nodes_runs_events_kv_and_scrubs_fts() -> TestResult {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("batch_delete.db");
    let storage = StorageHandle::open(&db_path)?;
    let t1 = storage.create_thread(None, "Secret One", ThreadMode::Act, None, None)?;
    let t2 = storage.create_thread(None, "Secret Two", ThreadMode::Act, None, None)?;
    let keep = storage.create_thread(None, "Keep Me", ThreadMode::Act, None, None)?;

    storage.append_node(
        t1.id.clone(),
        None,
        NodeRole::User,
        "xylophone_canary_alpha".to_owned(),
        None,
    )?;
    storage.append_node(
        t2.id.clone(),
        None,
        NodeRole::User,
        "xylophone_canary_beta".to_owned(),
        None,
    )?;
    storage.append_node(
        keep.id.clone(),
        None,
        NodeRole::User,
        "kept_message_content".to_owned(),
        None,
    )?;
    storage.create_agent_run(CreateAgentRunParams {
        thread_id: t1.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    storage.set_kv_meta(format!("thread_goal:{}", t1.id), "goal-1".to_owned())?;
    storage.set_kv_meta(format!("thread_goal:{}", t2.id), "goal-2".to_owned())?;
    storage.set_kv_meta(format!("thread_goal:{}", keep.id), "goal-keep".to_owned())?;

    let deleted = storage.delete_threads_batch(vec![t1.id.clone(), t2.id.clone()])?;
    assert_eq!(deleted, 2);
    assert!(storage.get_thread(&t1.id)?.is_none());
    assert!(storage.get_thread(&t2.id)?.is_none());
    assert!(storage.get_thread(&keep.id)?.is_some());
    assert_eq!(storage.list_nodes(&t1.id)?.len(), 0);
    assert_eq!(storage.list_nodes(&t2.id)?.len(), 0);
    assert_eq!(storage.list_nodes(&keep.id)?.len(), 1);
    assert_eq!(storage.list_agent_runs(Some(&t1.id), false, 10)?.len(), 0);
    assert!(
        storage
            .get_kv_meta(&format!("thread_goal:{}", t1.id))?
            .is_none()
    );
    assert!(
        storage
            .get_kv_meta(&format!("thread_goal:{}", t2.id))?
            .is_none()
    );
    assert_eq!(
        storage.get_kv_meta(&format!("thread_goal:{}", keep.id))?,
        Some("goal-keep".to_owned())
    );
    assert_eq!(storage.search_nodes("xylophone_canary", None, 10)?.len(), 0);
    storage.flush_forensic_scrub()?;
    let wal_path = db_path.with_extension("db-wal");
    match std::fs::metadata(&wal_path) {
        Ok(meta) => assert_eq!(meta.len(), 0),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
        Err(err) => return Err(err.into()),
    }
    Ok(())
}

#[test]
fn delete_threads_batch_scrubs_fts5_shadow_tables_and_skips_forensic_when_missing() -> TestResult {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("batch_forensic.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let canary = "BATCH_FORENSIC_CANARY_83912";
    let thread = storage.create_thread(None, "Secret", ThreadMode::Act, None, None)?;
    storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        format!("Confidential {canary}"),
        None,
    )?;

    let bak = dir.path().join("batch_forensic.sqlite.pre-v15.bak");
    bistre_protocol::atomic_write_bytes(&bak, canary.as_bytes())?;

    // Deleting only nonexistent thread IDs must return 0 and skip forensic backup pruning.
    let missing_deleted = storage.delete_threads_batch(vec!["missing-thread-id".to_owned()])?;
    assert_eq!(missing_deleted, 0);
    assert!(
        bistre_protocol::lock_or_recover(&storage.forensic_scrub_deadline, "test_scrub_deadline")
            .is_none(),
        "deleting zero threads must not arm the background forensic scrub timer"
    );
    storage.flush_forensic_scrub()?;
    assert!(std::fs::symlink_metadata(&bak).is_ok());

    let deleted = storage.delete_threads_batch(vec![thread.id])?;
    assert_eq!(deleted, 1);
    let deadline_armed =
        bistre_protocol::lock_or_recover(&storage.forensic_scrub_deadline, "test_scrub_deadline")
            .is_some();
    let scrub_already_ran = storage
        .get_kv_meta(crate::forensic_scrub::KV_FORENSIC_SCRUB_PENDING_KEY)?
        .is_none();
    assert!(
        deadline_armed || scrub_already_ran,
        "deleting threads must schedule the background forensic scrub"
    );
    storage.flush_forensic_scrub()?;
    assert!(std::fs::symlink_metadata(&bak).is_err());

    let check_conn = crate::durability::open_writer_connection(&db_path, false)?;
    for shadow in ["nodes_fts_data", "nodes_fts_tri_data"] {
        let mut stmt = check_conn.prepare(&format!("SELECT block FROM {shadow}"))?;
        let blocks = stmt
            .query_map([], |r| r.get::<_, Vec<u8>>(0))?
            .collect::<Result<Vec<_>, _>>()?;
        assert!(
            !blocks
                .iter()
                .any(|b| b.windows(canary.len()).any(|w| w == canary.as_bytes())),
            "deleted plaintext must not survive in FTS5 shadow table {shadow}"
        );
    }
    Ok(())
}

#[test]
fn delete_threads_batch_defers_scrub_allows_concurrent_readers_and_rewarms_pool() -> TestResult {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("batch_concurrent.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let t1 = storage.create_thread(None, "BatchOne", ThreadMode::Act, None, None)?;
    let t2 = storage.create_thread(None, "BatchTwo", ThreadMode::Act, None, None)?;
    let keep = storage.create_thread(None, "BatchKeep", ThreadMode::Act, None, None)?;
    storage.append_node(
        t1.id.clone(),
        None,
        NodeRole::User,
        "batch_concurrent_canary_1".to_owned(),
        None,
    )?;
    storage.append_node(
        t2.id.clone(),
        None,
        NodeRole::User,
        "batch_concurrent_canary_2".to_owned(),
        None,
    )?;
    storage.append_node(
        keep.id.clone(),
        None,
        NodeRole::User,
        "kept_concurrent_body".to_owned(),
        None,
    )?;

    // Hold a pooled reader across `delete_threads_batch`; holding `quiesce_read_pool` during
    // batch deletion would block the writer thread until timeout.
    let held_reader = storage.read_pool.checkout()?;
    let del_storage = std::sync::Arc::clone(&storage);
    let ids = vec![t1.id, t2.id];
    let (done_tx, done_rx) = std::sync::mpsc::channel();
    let del_thread = std::thread::spawn(move || {
        let res = del_storage.delete_threads_batch(ids);
        let _sent = done_tx.send(res);
    });
    let deleted = match done_rx.recv_timeout(std::time::Duration::from_secs(5)) {
        Ok(res) => res?,
        Err(err) => {
            drop(held_reader);
            if del_thread.join().is_err() {
                return Err("delete thread panicked after timeout".into());
            }
            return Err(format!("delete_threads_batch blocked on active reader: {err}").into());
        }
    };
    if del_thread.join().is_err() {
        return Err("delete thread panicked".into());
    }
    assert_eq!(deleted, 2);

    let second_reader = storage.read_pool.checkout()?;
    let kept_count: i64 = second_reader.query_row(
        "SELECT COUNT(*) FROM threads WHERE id = ?1",
        [&keep.id],
        |r| r.get(0),
    )?;
    assert_eq!(kept_count, 1);
    assert_eq!(
        storage.get_kv_meta(crate::forensic_scrub::KV_FORENSIC_SCRUB_PENDING_KEY)?,
        Some("1".to_owned())
    );
    drop(second_reader);
    drop(held_reader);

    storage.flush_forensic_scrub()?;
    assert!(
        storage
            .get_kv_meta(crate::forensic_scrub::KV_FORENSIC_SCRUB_PENDING_KEY)?
            .is_none()
    );
    let (idle, checked_out) = storage.read_pool.counts();
    assert!(
        idle >= crate::read_pool::INITIAL_READ_POOL_SIZE,
        "read pool must be rewarmed after deferred forensic scrub: idle={idle}"
    );
    assert_eq!(checked_out, 0);
    Ok(())
}
