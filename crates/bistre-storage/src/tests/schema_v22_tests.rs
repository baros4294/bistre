//! Tests for Schema v23 (`agent_runs` nullable `base_commit_sha`, `conflict_diff`, `profile_name`
//! columns, `update_last_subagent_transcript_meta`, and unbounded `list_protected_worktree_paths`).

use bistre_protocol::{NodeRole, RunStatus, ThreadMode, UnattendedPolicy};
use tempfile::tempdir;

use crate::durability::{open_writer_connection, verify_db_integrity};
use crate::{AgentRunUpdate, CURRENT_SCHEMA_VERSION, CreateAgentRunParams, StorageHandle};

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn v22_to_v23_adds_nullable_subagent_columns_and_roundtrips_metadata() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("upgrade_v22.sqlite");
    {
        let storage = StorageHandle::open_test_ephemeral(&db_path)?;
        let thread = storage.create_thread(None, "Subagents", ThreadMode::Act, None, None)?;
        let run = storage.create_agent_run(CreateAgentRunParams {
            thread_id: thread.id,
            parent_run_id: None,
            root_node_id: None,
            mode: ThreadMode::Act,
            max_steps: 8,
            unattended_policy: UnattendedPolicy::PauseAndNotify,
            worktree_path: None,
        })?;
        storage.shutdown()?;
        let conn = open_writer_connection(&db_path, false)?;
        conn.pragma_update(None, "user_version", 22_u32)?;
        assert_eq!(run.status, RunStatus::Running);
    }

    let upgraded = StorageHandle::open_test_ephemeral(&db_path)?;
    assert_eq!(upgraded.health()?.schema_version, CURRENT_SCHEMA_VERSION);
    let reader = upgraded.open_reader()?;
    verify_db_integrity(&reader, &db_path)?;
    drop(reader);

    let thread = upgraded.create_thread(None, "Roundtrip", ThreadMode::Act, None, None)?;
    let run = upgraded.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 12,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: Some("/tmp/wt-test".to_owned()),
    })?;
    let updated = upgraded.update_agent_run(
        run.id.clone(),
        AgentRunUpdate {
            base_commit_sha: Some(Some("abc123def".to_owned())),
            conflict_diff: Some(Some("diff --git a/x b/x\n+hello\n".to_owned())),
            profile_name: Some(Some("worker".to_owned())),
            ..AgentRunUpdate::default()
        },
    )?;
    assert_eq!(updated.base_commit_sha.as_deref(), Some("abc123def"));
    assert_eq!(
        updated.conflict_diff.as_deref(),
        Some("diff --git a/x b/x\n+hello\n")
    );
    assert_eq!(updated.profile_name.as_deref(), Some("worker"));

    upgraded.append_subagent_transcript_node(
        run.id.clone(),
        thread.id,
        NodeRole::Assistant,
        "partial".to_owned(),
        None,
    )?;
    upgraded.update_last_subagent_transcript_meta(
        run.id.clone(),
        Some(r#"{"stopped":true}"#.to_owned()),
    )?;
    let nodes = upgraded.list_subagent_transcript_nodes(&run.id)?;
    assert_eq!(
        nodes.last().and_then(|n| n.provider_meta_json.as_deref()),
        Some(r#"{"stopped":true}"#)
    );
    upgraded.shutdown()?;
    Ok(())
}

#[test]
fn list_protected_worktree_paths_ignores_200_row_cap() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("gc_cap.sqlite"))?;
    let thread = storage.create_thread(None, "GC", ThreadMode::Act, None, None)?;

    let protected_run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 8,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: Some("/tmp/wt-protected-oldest".to_owned()),
    })?;
    storage.update_agent_run(
        protected_run.id,
        AgentRunUpdate {
            status: Some(RunStatus::ConflictPreserved),
            ..AgentRunUpdate::default()
        },
    )?;

    for i in 0..210 {
        let completed = storage.create_agent_run(CreateAgentRunParams {
            thread_id: thread.id.clone(),
            parent_run_id: None,
            root_node_id: None,
            mode: ThreadMode::Act,
            max_steps: 4,
            unattended_policy: UnattendedPolicy::PauseAndNotify,
            worktree_path: Some(format!("/tmp/wt-done-{i}")),
        })?;
        storage.update_agent_run(
            completed.id,
            AgentRunUpdate {
                status: Some(RunStatus::Completed),
                ..AgentRunUpdate::default()
            },
        )?;
    }

    let protected = storage.list_protected_worktree_paths()?;
    assert!(protected.iter().any(|p| p == "/tmp/wt-protected-oldest"));
    assert_eq!(protected.len(), 1);
    storage.shutdown()?;
    Ok(())
}
