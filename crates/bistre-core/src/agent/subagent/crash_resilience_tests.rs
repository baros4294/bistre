//! Deterministic failpoint tests for subagent worktree crash/GC + `ConflictPreserved`,
//! `fs_tools` atomic-write-before-checkpoint ordering, and media orphan cleanup on commit failure.

use std::time::Duration;

use bistre_protocol::{EngineEvent, MoneyMicros, RunStatus, ThreadMode, UnattendedPolicy};
use bistre_storage::failpoints::{FailAction, FailpointScope};
use bistre_storage::{AgentRunUpdate, CreateAgentRunParams, StorageHandle};
use serde_json::json;
use tempfile::tempdir;
use tokio::sync::broadcast;

use crate::agent::subagent::journal::{HelperFinishMeta, finish_helper_run_record};
use crate::agent::subagent::worktree::{gc_expired_subagent_worktrees, prepare_overlay_worktree};
use crate::tools::ReadLedger;

type TestResult = Result<(), Box<dyn std::error::Error>>;

async fn init_git_workspace(
    root: &std::path::Path,
) -> Result<(std::path::PathBuf, std::path::PathBuf), Box<dyn std::error::Error>> {
    let (data_dir, workspace) = (root.join("data"), root.join("workspace"));
    std::fs::create_dir_all(&data_dir)?;
    std::fs::create_dir_all(&workspace)?;
    bistre_protocol::atomic_write_bytes_private(&workspace.join("README.md"), b"hello")?;
    let git_exe = crate::process_util::resolve_trusted_system_exe("git")
        .ok_or_else(|| std::io::Error::new(std::io::ErrorKind::NotFound, "git"))?;
    for args in [
        &["init"][..],
        &["config", "user.name", "bistre-test"],
        &["config", "user.email", "test@bistre.local"],
        &["add", "-A"],
        &["commit", "--no-verify", "-m", "init"],
    ] {
        let mut cmd = crate::agent::subagent::worktree::git_cmd(&git_exe, &workspace);
        cmd.args(args);
        let out = crate::process_util::run_bounded(cmd, Duration::from_secs(15)).await?;
        assert!(out.status.success(), "git {args:?} failed");
    }
    Ok((data_dir, workspace))
}

#[tokio::test]
async fn subagent_crash_leaked_worktree_prunes_while_conflict_preserved_survives() -> TestResult {
    let dir = tempdir()?;
    let (data_dir, workspace) = init_git_workspace(dir.path()).await?;

    let storage = StorageHandle::open(data_dir.join("bistre.sqlite"))?;
    let thread = storage.create_thread(None, "Subagent GC", ThreadMode::Act, None, None)?;

    // 1. Subagent 1 creates an overlay worktree, persists worktree_path + worktree_owner, then crashes.
    let crashed_run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::default(),
        worktree_path: None,
    })?;
    let crashed_wt = prepare_overlay_worktree(&workspace, &data_dir, &crashed_run.id).await?;
    storage.update_agent_run(
        crashed_run.id.clone(),
        AgentRunUpdate {
            worktree_path: Some(Some(crashed_wt.worktree_path.clone())),
            worktree_owner: Some(Some("subagent".to_owned())),
            ..AgentRunUpdate::default()
        },
    )?;
    {
        let mut fp = FailpointScope::new();
        fp.arm_once("subagent_after_worktree_create", FailAction::Hit, 0);
        assert!(bistre_storage::fail_point_hit!(
            "subagent_after_worktree_create"
        ));
    }

    // 2. Subagent 2 creates an overlay worktree and finishes with ConflictPreserved.
    let conflict_run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id,
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::default(),
        worktree_path: None,
    })?;
    let conflict_wt = prepare_overlay_worktree(&workspace, &data_dir, &conflict_run.id).await?;
    storage.update_agent_run(
        conflict_run.id.clone(),
        AgentRunUpdate {
            worktree_path: Some(Some(conflict_wt.worktree_path.clone())),
            worktree_owner: Some(Some("subagent".to_owned())),
            ..AgentRunUpdate::default()
        },
    )?;
    let (events_tx, _rx) = broadcast::channel::<EngineEvent>(16);
    let finish_meta = HelperFinishMeta {
        cancelled: false,
        child_stopped: false,
        status_override: Some(RunStatus::ConflictPreserved),
        cost_micros: MoneyMicros::ZERO,
    };
    let (bg_status, _summary) = finish_helper_run_record(
        &storage,
        &events_tx,
        Some(&conflict_run.id),
        &Ok("diff conflicted".to_owned()),
        finish_meta,
    );
    assert_eq!(bg_status, bistre_protocol::BackgroundTaskStatus::Completed);

    // 3. Boot recovery marks crashed subagent as Interrupted; ConflictPreserved is untouched.
    let recovery = storage.recover_interrupted_runs_atomic(&[])?;
    assert_eq!(recovery.recovered_runs.len(), 1);
    let rec = recovery
        .recovered_runs
        .first()
        .ok_or("missing recovered subagent")?;
    assert_eq!(rec.id, crashed_run.id);
    assert_eq!(rec.status, RunStatus::Interrupted);

    // 4. Boot worktree GC prunes expired crashed worktree while preserving ConflictPreserved.
    let pruned = gc_expired_subagent_worktrees(&storage, &data_dir, Duration::ZERO).await?;
    assert_eq!(pruned, 1);
    assert!(std::fs::symlink_metadata(&crashed_wt.worktree_path).is_err());
    assert!(std::fs::symlink_metadata(&conflict_wt.worktree_path).is_ok());

    let persisted_conflict = storage
        .get_agent_run(&conflict_run.id)?
        .ok_or("missing conflict run")?;
    assert_eq!(persisted_conflict.status, RunStatus::ConflictPreserved);
    let _stats = storage.shutdown()?;
    Ok(())
}

#[test]
fn fs_tools_crash_before_checkpoint_leaves_zero_orphan_checkpoints() -> TestResult {
    let dir = tempdir()?;
    let workspace = dir.path().join("ws");
    std::fs::create_dir_all(&workspace)?;
    let storage = StorageHandle::open(dir.path().join("fs_tools.sqlite"))?;
    let thread = storage.create_thread(None, "FS Crash", ThreadMode::Act, None, None)?;
    let ledger = ReadLedger::default();
    let roots = vec![workspace.clone()];

    // Inject failpoint between atomic_write_in_workspace and save_workspace_checkpoint.
    {
        let mut fp = FailpointScope::new();
        fp.arm_once("fs_write_before_checkpoint", FailAction::Error, 0);
        let res = crate::tools::fs_tools::run(
            &storage,
            &ledger,
            &roots,
            (&thread.id, None, None),
            "fs_write",
            &json!({ "path": "notes.txt", "content": "atomic-disk-content" }),
        );
        assert!(res.is_err());
    }

    // File reached disk atomically, and SQLite has ZERO orphan checkpoint rows.
    assert_eq!(
        std::fs::read_to_string(workspace.join("notes.txt"))?,
        "atomic-disk-content"
    );
    assert_eq!(storage.list_checkpoints_metadata(&thread.id, 10)?.len(), 0);

    // Without failpoint, writing a new file saves a valid checkpoint matching disk content.
    let out = crate::tools::fs_tools::run(
        &storage,
        &ledger,
        &roots,
        (&thread.id, None, None),
        "fs_write",
        &json!({ "path": "notes2.txt", "content": "second-content" }),
    )?;
    assert_ne!(out.output_text, "");
    let cps = storage.list_checkpoints_metadata(&thread.id, 10)?;
    assert_eq!(cps.len(), 1);
    assert_eq!(
        std::fs::read_to_string(workspace.join("notes2.txt"))?,
        "second-content"
    );
    let _stats = storage.shutdown()?;
    Ok(())
}
