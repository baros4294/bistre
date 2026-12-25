use bistre_protocol::{NodeRole, ThreadMode, UnattendedPolicy};

use crate::{CreateAgentRunParams, StorageHandle};

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn set_threads_pinned_batch_atomic() -> TestResult {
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
fn delete_threads_batch_removes_scrubs_fts() -> TestResult {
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
    Ok(())
}
