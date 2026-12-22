use super::*;
use tempfile::tempdir;

#[test]
fn overlay_prunes_secrets_and_heavy_build_dirs() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let src = dir.path().join("src");
    let dst = dir.path().join("dst");
    std::fs::create_dir_all(src.join(".ssh"))?;
    std::fs::create_dir_all(src.join("target"))?;
    std::fs::create_dir_all(src.join("code"))?;
    bistre_protocol::atomic_write_bytes_private(&src.join(".ssh/id_rsa"), b"secret")?;
    bistre_protocol::atomic_write_bytes_private(&src.join("target/big.bin"), b"artifact")?;
    bistre_protocol::atomic_write_bytes_private(&src.join("code/lib.rs"), b"pub fn ok() {}")?;

    let mut copied = 0;
    overlay_dirty_tree(&src, &dst, &src, &HashSet::new(), &mut copied, 0)?;
    assert!(std::fs::symlink_metadata(dst.join("code/lib.rs")).is_ok());
    assert!(std::fs::symlink_metadata(dst.join(".ssh")).is_err());
    assert!(std::fs::symlink_metadata(dst.join("target")).is_err());
    Ok(())
}

#[tokio::test]
async fn preview_and_check_worktree_leave_source_root_unmodified_until_apply()
-> Result<(), Box<dyn std::error::Error>> {
    let Some(git_exe) = resolve_trusted_system_exe("git") else {
        return Ok(());
    };
    let dir = tempdir()?;
    let repo = dir.path().join("repo");
    let data = dir.path().join("data");
    std::fs::create_dir_all(&repo)?;
    bistre_protocol::atomic_write_bytes_private(&repo.join("hello.txt"), b"before\n")?;
    for args in [
        &["init"][..],
        &["add", "-A"][..],
        &[
            "-c",
            "user.name=test",
            "-c",
            "user.email=test@bistre.local",
            "commit",
            "-m",
            "init",
        ][..],
    ] {
        let mut cmd = git_cmd(&git_exe, &repo);
        cmd.args(args);
        let out = run_bounded(cmd, GIT_WORKTREE_TIMEOUT).await?;
        assert!(out.status.success());
    }

    let state = prepare_overlay_worktree(&repo, &data, "sub-review-1").await?;
    assert!(state.used_git_worktree);
    bistre_protocol::atomic_write_bytes_private(
        &Path::new(&state.worktree_path).join("hello.txt"),
        b"after\n",
    )?;

    let preview = preview_worktree_diff(&state).await?;
    assert_eq!(preview.files_changed, vec!["hello.txt".to_owned()]);
    assert!(preview.unified_diff.contains("-before"));
    assert!(preview.unified_diff.contains("+after"));
    assert_eq!(std::fs::read_to_string(repo.join("hello.txt"))?, "before\n");

    let checked = check_worktree_diff(&state).await?;
    assert!(matches!(checked, WorktreeApplyOutcome::Clean { .. }));
    assert_eq!(std::fs::read_to_string(repo.join("hello.txt"))?, "before\n");

    let applied = apply_worktree_diff(&state).await?;
    assert!(matches!(applied, WorktreeApplyOutcome::Clean { .. }));
    assert_eq!(
        std::fs::read_to_string(repo.join("hello.txt"))?.replace("\r\n", "\n"),
        "after\n"
    );

    cleanup_subagent_worktree(&repo, Path::new(&state.worktree_path)).await?;
    Ok(())
}

#[tokio::test]
async fn gc_protects_review_pending_worktrees() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let engine =
        crate::InProcessEngine::open_for_test(dir.path(), crate::http_clients::provider_client()?)?;
    let wt_dir = dir.path().join(SUBAGENT_WORKTREES_DIR);
    let pending_wt = wt_dir.join("wt-review-1");
    let done_wt = wt_dir.join("wt-done-1");
    std::fs::create_dir_all(&pending_wt)?;
    std::fs::create_dir_all(&done_wt)?;
    let thread =
        engine
            .storage
            .create_thread(None, "GC", bistre_protocol::ThreadMode::Act, None, None)?;
    let run = engine
        .storage
        .create_agent_run(bistre_storage::CreateAgentRunParams {
            thread_id: thread.id,
            parent_run_id: None,
            root_node_id: None,
            mode: bistre_protocol::ThreadMode::Act,
            max_steps: 4,
            unattended_policy: bistre_protocol::UnattendedPolicy::DenyTier2AndContinue,
            worktree_path: Some(pending_wt.display().to_string()),
        })?;
    engine.storage.update_agent_run(
        run.id,
        bistre_storage::AgentRunUpdate {
            status: Some(RunStatus::ReviewPending),
            ..bistre_storage::AgentRunUpdate::default()
        },
    )?;

    let pruned = gc_expired_subagent_worktrees(&engine.storage, dir.path(), Duration::ZERO).await?;
    assert_eq!(pruned, 1);
    assert!(std::fs::symlink_metadata(&pending_wt).is_ok());
    assert!(std::fs::symlink_metadata(&done_wt).is_err());
    Ok(())
}
