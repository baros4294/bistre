//! Regression tests for storage correctness, crash recovery, and fail-closed enum boundaries.

use bistre_protocol::{
    CreateTodoInput, CronJobRecord, CronJobStatus, MoneyMicros, NodeRole, RunStatus, RunStepKind,
    RunStepStatus, SpendPurpose, SubagentMailboxDeliveryMode, SubagentMailboxSender, ThreadMode,
    ThreadSnapshotRequest, ToolRiskTier, UnattendedPolicy, WalletLedgerStatus,
};
use tempfile::tempdir;

use crate::{
    AgentRunUpdate, CreateAgentRunParams, DEFAULT_ASSISTANT_ID, DEFAULT_WORKSPACE_ID,
    StorageHandle, map_sqlite_err,
};

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn thread_snapshot_resolves_todos_from_active_head_not_last_node() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("snapshot_head.sqlite"))?;
    let thread = storage.create_thread(None, "Branches", ThreadMode::Act, None, None)?;
    let root = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "root".to_owned(),
        None,
    )?;
    let branch_a = storage.append_node(
        thread.id.clone(),
        Some(root.id.clone()),
        NodeRole::Assistant,
        "branch A".to_owned(),
        None,
    )?;
    let todo_a = storage.create_todo(CreateTodoInput {
        thread_id: thread.id.clone(),
        title: "Only on branch A".into(),
        created_at_node_id: Some(branch_a.id.clone()),
        ..Default::default()
    })?;
    let branch_b = storage.append_node(
        thread.id.clone(),
        Some(root.id),
        NodeRole::Assistant,
        "branch B".to_owned(),
        None,
    )?;
    storage.create_todo(CreateTodoInput {
        thread_id: thread.id.clone(),
        title: "Only on branch B".into(),
        created_at_node_id: Some(branch_b.id),
        ..Default::default()
    })?;

    // Switch active_head_node_id back to branch A while branch B remains the newest node.
    storage.write({
        let tid = thread.id.clone();
        let head = branch_a.id;
        move |conn| {
            conn.execute(
                "UPDATE threads SET active_head_node_id = ?1 WHERE id = ?2",
                rusqlite::params![head, tid],
            )
            .map(|_| ())
            .map_err(map_sqlite_err)
        }
    })?;
    let snap = storage.load_thread_snapshot(&ThreadSnapshotRequest {
        thread_id: thread.id,
        node_window_limit: 50,
        ..ThreadSnapshotRequest::default()
    })?;
    let todo_ids: Vec<&str> = snap.todos.iter().map(|t| t.id.as_str()).collect();
    assert_eq!(todo_ids, vec![todo_a.id.as_str()]);
    Ok(())
}

#[test]
fn delete_node_and_delete_from_node_maintain_agent_runs_root_node_id() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("dag_root_node.sqlite"))?;
    let thread = storage.create_thread(None, "DAG", ThreadMode::Act, None, None)?;
    let n1 = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "n1".to_owned(),
        None,
    )?;
    let n2 = storage.append_node(
        thread.id.clone(),
        Some(n1.id.clone()),
        NodeRole::Assistant,
        "n2".to_owned(),
        None,
    )?;
    let n3 = storage.append_node(
        thread.id.clone(),
        Some(n2.id.clone()),
        NodeRole::User,
        "n3".to_owned(),
        None,
    )?;
    let run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: Some(n3.id.clone()),
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;

    // Deleting middle node n2 remaps n3 to a new content-addressed ID; agent_runs.root_node_id must follow.
    storage.delete_node(thread.id.clone(), n2.id)?;
    let nodes_after = storage.list_nodes(&thread.id)?;
    let remapped_n3 = nodes_after
        .iter()
        .find(|n| n.content == "n3")
        .ok_or("missing remapped n3")?;
    assert_ne!(remapped_n3.id, n3.id);
    let run_after_remap = storage.get_agent_run(&run.id)?.ok_or("missing run")?;
    assert_eq!(
        run_after_remap.root_node_id.as_deref(),
        Some(remapped_n3.id.as_str())
    );

    // Diverge nodes.parent_id from dag_edges to prove delete_from_node resolves parents via dag_edges.
    storage.write({
        let target = remapped_n3.id.clone();
        move |conn| {
            conn.execute("UPDATE nodes SET parent_id = NULL WHERE id = ?1", [&target])
                .map(|_| ())
                .map_err(map_sqlite_err)
        }
    })?;
    storage.delete_from_node(thread.id.clone(), remapped_n3.id.clone())?;
    let run_after_delete = storage.get_agent_run(&run.id)?.ok_or("missing run")?;
    assert_eq!(run_after_delete.root_node_id, None);
    let thread_after = storage.get_thread(&thread.id)?.ok_or("missing thread")?;
    assert_eq!(
        thread_after.active_head_node_id.as_deref(),
        Some(n1.id.as_str())
    );
    Ok(())
}

#[test]
fn recovery_interrupts_empty_tool_name_and_orphaned_terminal_run_steps() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("recovery_steps.sqlite"))?;
    let thread = storage.create_thread(None, "Recovery", ThreadMode::Act, None, None)?;

    let active_run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    storage.record_run_step(
        active_run.id.clone(),
        1,
        RunStepKind::ToolCall,
        String::new(),
        ToolRiskTier::Tier0ReadOnly,
        "idem-empty-tool".to_owned(),
        RunStepStatus::Running,
        "{}".to_owned(),
        "{}".to_owned(),
        0,
        None,
    )?;

    let terminal_run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id,
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    storage.record_run_step(
        terminal_run.id.clone(),
        1,
        RunStepKind::ToolCall,
        "shell".to_owned(),
        ToolRiskTier::Tier2ExternalSideEffect,
        "idem-orphan-tool".to_owned(),
        RunStepStatus::Running,
        "{}".to_owned(),
        "{}".to_owned(),
        0,
        None,
    )?;
    storage.update_agent_run(
        terminal_run.id.clone(),
        AgentRunUpdate {
            status: Some(RunStatus::Completed),
            ..AgentRunUpdate::default()
        },
    )?;

    let batch = storage.recover_interrupted_runs_atomic(&["read"])?;
    assert_eq!(batch.interrupted_non_idempotent_steps, 2);
    assert_eq!(
        storage
            .list_run_steps(&active_run.id)?
            .first()
            .map(|s| s.status),
        Some(RunStepStatus::Interrupted)
    );
    assert_eq!(
        storage
            .list_run_steps(&terminal_run.id)?
            .first()
            .map(|s| s.status),
        Some(RunStepStatus::Interrupted)
    );

    let second = storage.recover_interrupted_runs_atomic(&["read"])?;
    assert_eq!(second.interrupted_non_idempotent_steps, 0);
    assert_eq!(second.recovered_runs.len(), 0);
    Ok(())
}

#[test]
fn remove_sqlite_sidecars_deletes_clean_marker() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    let clean_path = dir.path().join("bistre.sqlite.clean");
    let wal_path = dir.path().join("bistre.sqlite-wal");
    bistre_protocol::atomic_write_bytes(&clean_path, b"")?;
    bistre_protocol::atomic_write_bytes(&wal_path, b"")?;

    crate::maintenance::backup::remove_sqlite_sidecars(&db_path);
    assert!(std::fs::symlink_metadata(&clean_path).is_err());
    assert!(std::fs::symlink_metadata(&wal_path).is_err());
    Ok(())
}

#[test]
fn storage_reads_fail_closed_on_unknown_enum_strings() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("fail_closed.sqlite"))?;
    let thread = storage.create_thread(None, "Closed", ThreadMode::Act, None, None)?;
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
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    let step = storage.record_run_step(
        run.id.clone(),
        1,
        RunStepKind::ToolCall,
        "read".to_owned(),
        ToolRiskTier::Tier0ReadOnly,
        "idem-1".to_owned(),
        RunStepStatus::Running,
        "{}".to_owned(),
        "{}".to_owned(),
        0,
        None,
    )?;
    let cron = storage.upsert_cron_job(CronJobRecord {
        id: String::new(),
        name: "Job".to_owned(),
        workspace_id: DEFAULT_WORKSPACE_ID.to_owned(),
        assistant_id: DEFAULT_ASSISTANT_ID.to_owned(),
        schedule_expr: "0 * * * *".to_owned(),
        prompt: "hi".to_owned(),
        mode: ThreadMode::Act,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        use_worktree: false,
        enabled: true,
        next_run_ms: 1000,
        last_run_id: None,
        last_status: CronJobStatus::Idle,
    })?;
    let mailbox_msg = storage.enqueue_subagent_mailbox(
        run.id.clone(),
        SubagentMailboxSender::Parent,
        SubagentMailboxDeliveryMode::NextStep,
        "ping".to_owned(),
    )?;
    storage.record_wallet_entry_with_usage(
        Some(thread.id.clone()),
        "openai".to_owned(),
        "test-model".to_owned(),
        MoneyMicros::from_micros(100),
        10,
        5,
        WalletLedgerStatus::Settled,
        SpendPurpose::Chat,
    )?;

    storage.write({
        let node_id = node.id;
        let step_id = step.id;
        let cron_id = cron.id;
        let msg_id = mailbox_msg.id;
        move |conn| {
            conn.execute_batch("PRAGMA ignore_check_constraints = ON;")
                .and_then(|()| {
                    conn.execute(
                        "UPDATE nodes SET role = 'bogus_role' WHERE id = ?1",
                        [&node_id],
                    )
                })
                .and_then(|_| {
                    conn.execute(
                        "UPDATE run_steps SET status = 'bogus_status' WHERE id = ?1",
                        [&step_id],
                    )
                })
                .and_then(|_| {
                    conn.execute(
                        "UPDATE cron_jobs SET last_status = 'bogus_cron' WHERE id = ?1",
                        [&cron_id],
                    )
                })
                .and_then(|_| {
                    conn.execute(
                        "UPDATE subagent_mailbox SET sender = 'bogus_sender' WHERE id = ?1",
                        [&msg_id],
                    )
                })
                .and_then(|_| conn.execute_batch("PRAGMA ignore_check_constraints = OFF;"))
                .map_err(map_sqlite_err)
        }
    })?;

    assert!(storage.list_nodes(&thread.id).is_err());
    assert!(storage.list_run_steps(&run.id).is_err());
    assert!(storage.list_cron_jobs().is_err());
    assert!(storage.consume_next_subagent_mailbox(run.id, 1).is_err());
    Ok(())
}

#[test]
fn with_deferred_snapshot_panic_rolls_back_and_recovers() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("snapshot_panic.sqlite"))?;
    let thread = storage.create_thread(None, "Panic", ThreadMode::Act, None, None)?;
    storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "first".to_owned(),
        None,
    )?;

    let panicked = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        crate::node_lookup::with_deferred_snapshot(
            &storage,
            "panic_test",
            |snap| -> crate::BistreResult<i64> {
                let count: i64 = snap
                    .query_row("SELECT COUNT(*) FROM nodes", [], |r| r.get(0))
                    .map_err(map_sqlite_err)?;
                assert_eq!(count, 1);
                std::panic::resume_unwind(Box::new("simulated snapshot closure panic"));
            },
        )
    }));
    assert!(panicked.is_err());

    storage.append_node(thread.id, None, NodeRole::User, "second".to_owned(), None)?;
    let count_after: i64 =
        crate::node_lookup::with_deferred_snapshot(&storage, "after_panic", |snap| {
            snap.query_row("SELECT COUNT(*) FROM nodes", [], |r| r.get(0))
                .map_err(map_sqlite_err)
        })?;
    assert_eq!(count_after, 2);
    Ok(())
}

#[test]
fn read_pool_evicts_reader_dropped_outside_autocommit() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("dirty_reader.sqlite"))?;
    storage.read_pool.drain_idle();

    let reader = storage.read_pool.checkout()?;
    reader.execute_batch("BEGIN DEFERRED;")?;
    let _count: i64 = reader.query_row("SELECT COUNT(*) FROM threads", [], |r| r.get(0))?;
    assert!(!reader.is_autocommit());
    drop(reader);

    assert_eq!(storage.read_pool.counts(), (0, 0));
    Ok(())
}
