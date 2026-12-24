use std::path::{Path, PathBuf};

use tempfile::tempdir;

use super::super::worktree_overlay::{
    GitDirtyPaths, MAX_OVERLAY_BYTES, collect_git_dirty_paths, overlay_dirty_tree,
    overlay_git_dirty_paths, parse_git_status_porcelain_z,
};
use super::*;

type TestResult<T = ()> = Result<T, Box<dyn std::error::Error>>;

fn write_files(root: &Path, files: &[(&str, &[u8])]) -> TestResult {
    for (rel, content) in files {
        let path = root.join(rel);
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        bistre_protocol::atomic_write_bytes_private(&path, content)?;
    }
    Ok(())
}

fn pbs(items: &[&str]) -> Vec<PathBuf> {
    items.iter().map(PathBuf::from).collect()
}

#[test]
fn overlay_prunes_secrets_and_heavy_build_dirs() -> TestResult {
    let dir = tempdir()?;
    let (src, dst) = (dir.path().join("src"), dir.path().join("dst"));
    write_files(
        &src,
        &[
            (".ssh/id_rsa", b"secret"),
            ("target/big.bin", b"artifact"),
            ("code/lib.rs", b"pub fn ok() {}"),
        ],
    )?;
    overlay_dirty_tree(&src, &dst, &src, &mut 0, 0)?;
    assert!(std::fs::symlink_metadata(dst.join("code/lib.rs")).is_ok());
    assert!(std::fs::symlink_metadata(dst.join(".ssh")).is_err());
    assert!(std::fs::symlink_metadata(dst.join("target")).is_err());
    Ok(())
}

async fn run_git_ok(git_exe: &Path, repo: &Path, args: &[&str]) -> TestResult {
    let mut cmd = git_cmd(git_exe, repo);
    cmd.args(args);
    let out = run_bounded(cmd, GIT_WORKTREE_TIMEOUT).await?;
    assert!(out.status.success(), "git {args:?} failed");
    Ok(())
}

async fn init_test_repo(repo: &Path, files: &[(&str, &[u8])]) -> TestResult<PathBuf> {
    let git_exe = resolve_trusted_system_exe("git")
        .ok_or_else(|| std::io::Error::new(std::io::ErrorKind::NotFound, "git"))?;
    std::fs::create_dir_all(repo)?;
    run_git_ok(&git_exe, repo, &["init"]).await?;
    run_git_ok(&git_exe, repo, &["config", "user.name", "bistre-test"]).await?;
    run_git_ok(
        &git_exe,
        repo,
        &["config", "user.email", "test@bistre.local"],
    )
    .await?;
    write_files(repo, files)?;
    run_git_ok(&git_exe, repo, &["add", "-A"]).await?;
    run_git_ok(&git_exe, repo, &["commit", "--no-verify", "-m", "init"]).await?;
    Ok(git_exe)
}

#[test]
fn parse_porcelain_z_handles_renames_copies_deletes_and_untracked() {
    let raw = b" M mod.rs\0?? nested/new.rs\0 D gone.rs\0D  staged_gone.rs\0R  dest.rs\0orig.rs\0C  dup.rs\0src.rs\0 M after.rs\0";
    let parsed = parse_git_status_porcelain_z(raw);
    assert_eq!(
        parsed.copy,
        pbs(&["mod.rs", "nested/new.rs", "dest.rs", "dup.rs", "after.rs"])
    );
    assert_eq!(
        parsed.remove,
        pbs(&["gone.rs", "staged_gone.rs", "orig.rs"])
    );
}

#[tokio::test]
async fn clean_git_repo_reports_zero_dirty_paths_and_copies() -> TestResult {
    let dir = tempdir()?;
    let (repo, dst) = (dir.path().join("repo"), dir.path().join("dst"));
    let git_exe = init_test_repo(&repo, &[("src/lib.rs", b"pub fn clean() {}")]).await?;
    let dirty = collect_git_dirty_paths(&repo, &git_exe)
        .await
        .ok_or("expected git status result")?;
    assert_eq!(dirty, GitDirtyPaths::default());
    let mut copied = 0_u64;
    overlay_git_dirty_paths(&repo, &dst, &dirty, &mut copied)?;
    assert_eq!(copied, 0);
    assert!(std::fs::symlink_metadata(&dst).is_err());
    Ok(())
}

#[tokio::test]
async fn prepare_overlay_applies_modified_untracked_renamed_and_deleted() -> TestResult {
    let dir = tempdir()?;
    let (repo, data_dir) = (dir.path().join("repo"), dir.path().join("data"));
    let git_exe = init_test_repo(
        &repo,
        &[
            ("tracked.txt", b"original"),
            ("old_name.txt", b"rename me"),
            ("delete_me.txt", b"bye"),
        ],
    )
    .await?;
    write_files(
        &repo,
        &[
            ("tracked.txt", b"edited"),
            ("nested/sub/untracked.txt", b"brand new"),
        ],
    )?;
    run_git_ok(&git_exe, &repo, &["mv", "old_name.txt", "new_name.txt"]).await?;
    std::fs::remove_file(repo.join("delete_me.txt"))?;

    let state = prepare_overlay_worktree(&repo, &data_dir, "dirty-cases").await?;
    assert!(state.used_git_worktree);
    let wt = Path::new(&state.worktree_path);
    assert_eq!(std::fs::read(wt.join("tracked.txt"))?, b"edited");
    assert_eq!(
        std::fs::read(wt.join("nested/sub/untracked.txt"))?,
        b"brand new"
    );
    assert_eq!(std::fs::read(wt.join("new_name.txt"))?, b"rename me");
    assert!(std::fs::symlink_metadata(wt.join("old_name.txt")).is_err());
    assert!(std::fs::symlink_metadata(wt.join("delete_me.txt")).is_err());
    cleanup_subagent_worktree(&repo, wt).await?;
    Ok(())
}

#[test]
fn overlay_git_dirty_paths_filters_secrets_pruned_dirs_depth_and_byte_cap() -> TestResult {
    let dir = tempdir()?;
    let (src, dst) = (dir.path().join("src"), dir.path().join("dst"));
    let deep = "a/b/c/d/e/f/g/h/i/j/k/l/m/too_deep.txt";
    write_files(
        &src,
        &[
            (".env", b"SECRET=1"),
            ("target/out.bin", b"build"),
            (deep, b"deep"),
            ("small.txt", b"12345"),
            ("over_cap.txt", b"0123456789ab"),
        ],
    )?;
    let dirty = GitDirtyPaths {
        copy: pbs(&[".env", "target/out.bin", deep, "small.txt", "over_cap.txt"]),
        remove: Vec::new(),
    };
    let mut copied = MAX_OVERLAY_BYTES - 10;
    overlay_git_dirty_paths(&src, &dst, &dirty, &mut copied)?;
    assert!(std::fs::symlink_metadata(dst.join(".env")).is_err());
    assert!(std::fs::symlink_metadata(dst.join("target/out.bin")).is_err());
    assert!(std::fs::symlink_metadata(dst.join(deep)).is_err());
    assert_eq!(std::fs::read(dst.join("small.txt"))?, b"12345");
    assert!(std::fs::symlink_metadata(dst.join("over_cap.txt")).is_err());
    assert_eq!(copied, MAX_OVERLAY_BYTES - 5);
    Ok(())
}

#[cfg(unix)]
#[test]
fn overlay_git_dirty_paths_skips_symlinks() -> TestResult {
    let dir = tempdir()?;
    let (src, dst) = (dir.path().join("src"), dir.path().join("dst"));
    write_files(&src, &[("real.txt", b"ok")])?;
    std::os::unix::fs::symlink(src.join("real.txt"), src.join("link.txt"))?;
    let dirty = GitDirtyPaths {
        copy: pbs(&["link.txt", "real.txt"]),
        remove: Vec::new(),
    };
    overlay_git_dirty_paths(&src, &dst, &dirty, &mut 0)?;
    assert!(std::fs::symlink_metadata(dst.join("link.txt")).is_err());
    assert_eq!(std::fs::read(dst.join("real.txt"))?, b"ok");
    Ok(())
}

async fn git_stdout(git_exe: &Path, repo: &Path, args: &[&str]) -> TestResult<String> {
    let mut cmd = git_cmd(git_exe, repo);
    cmd.args(args);
    let out = run_bounded(cmd, GIT_WORKTREE_TIMEOUT).await?;
    assert!(out.status.success(), "git {args:?} failed");
    Ok(String::from_utf8_lossy(&out.stdout).trim().to_owned())
}

#[tokio::test]
async fn worktree_patch_external_retry_base_commit() -> TestResult {
    let dir = tempdir()?;
    let (repo, data) = (dir.path().join("repo"), dir.path().join("data"));
    std::fs::create_dir_all(&data)?;
    let git_exe = init_test_repo(&repo, &[("hello.txt", b"base line\n")]).await?;
    let base_sha = git_stdout(&git_exe, &repo, &["rev-parse", "HEAD"]).await?;

    let wt = prepare_overlay_worktree(&repo, &data, "sub-wt-retry").await?;
    let wt_dir = Path::new(&wt.worktree_path);
    let wt_head = git_stdout(&git_exe, wt_dir, &["rev-parse", "HEAD"]).await?;
    assert_eq!(wt.base_commit_sha.as_deref(), Some(wt_head.as_str()));

    write_files(wt_dir, &[("hello.txt", b"worker line\n")])?;
    run_git_ok(&git_exe, wt_dir, &["add", "hello.txt"]).await?;
    run_git_ok(
        &git_exe,
        wt_dir,
        &["commit", "--no-verify", "-m", "worker change"],
    )
    .await?;
    write_files(wt_dir, &[("extra.txt", b"uncommitted\n")])?;

    write_files(&repo, &[("hello.txt", b"base conflict line\n")])?;
    run_git_ok(&git_exe, &repo, &["add", "hello.txt"]).await?;
    run_git_ok(
        &git_exe,
        &repo,
        &["commit", "--no-verify", "-m", "conflicting base"],
    )
    .await?;

    match apply_worktree_diff(&wt).await? {
        WorktreeApplyOutcome::ConflictPreserved { unified_diff, .. } => {
            assert!(unified_diff.contains("worker line"));
            assert!(unified_diff.contains("uncommitted"));
        }
        other => return Err(format!("expected conflict, got {other:?}").into()),
    }
    assert!(std::fs::metadata(wt_dir.join(".bistre-worker.patch")).is_err());

    run_git_ok(&git_exe, &repo, &["reset", "--hard", &base_sha]).await?;
    assert!(matches!(
        apply_worktree_diff(&wt).await?,
        WorktreeApplyOutcome::Clean { .. }
    ));
    assert_eq!(
        std::fs::read_to_string(repo.join("hello.txt"))?.replace("\r\n", "\n"),
        "worker line\n"
    );
    assert_eq!(
        std::fs::read_to_string(repo.join("extra.txt"))?.replace("\r\n", "\n"),
        "uncommitted\n"
    );
    assert!(std::fs::metadata(repo.join(".bistre-worker.patch")).is_err());
    cleanup_subagent_worktree(&repo, wt_dir).await?;
    Ok(())
}

#[tokio::test]
async fn worktree_preview_check_preserve_source_root() -> TestResult {
    if resolve_trusted_system_exe("git").is_none() {
        return Ok(());
    }
    let dir = tempdir()?;
    let (repo, data) = (dir.path().join("repo"), dir.path().join("data"));
    init_test_repo(&repo, &[("hello.txt", b"before\n")]).await?;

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
async fn gc_worktrees_protects_past_200_runs() -> TestResult {
    use bistre_protocol::{RunStatus, ThreadMode, UnattendedPolicy};
    use bistre_storage::{AgentRunUpdate, CreateAgentRunParams};

    let dir = tempdir()?;
    let data = dir.path().join("data");
    std::fs::create_dir_all(&data)?;
    let storage = StorageHandle::open_test_ephemeral(data.join("gc.sqlite"))?;
    let thread = storage.create_thread(None, "GC", ThreadMode::Act, None, None)?;

    let wt_root = data.join(SUBAGENT_WORKTREES_DIR);
    let (protected_dir, expired_dir) = (wt_root.join("wt-protected"), wt_root.join("wt-expired"));
    std::fs::create_dir_all(&protected_dir)?;
    std::fs::create_dir_all(&expired_dir)?;

    let mk_run = |path: String, status: RunStatus| -> TestResult {
        let run = storage.create_agent_run(CreateAgentRunParams {
            thread_id: thread.id.clone(),
            parent_run_id: None,
            root_node_id: None,
            mode: ThreadMode::Act,
            max_steps: 4,
            unattended_policy: UnattendedPolicy::PauseAndNotify,
            worktree_path: Some(path),
        })?;
        storage.update_agent_run(
            run.id,
            AgentRunUpdate {
                status: Some(status),
                ..AgentRunUpdate::default()
            },
        )?;
        Ok(())
    };
    mk_run(
        protected_dir.display().to_string(),
        RunStatus::ConflictPreserved,
    )?;
    for i in 0..205 {
        mk_run(format!("/tmp/wt-old-{i}"), RunStatus::Completed)?;
    }

    let removed = gc_expired_subagent_worktrees(&storage, &data, Duration::ZERO).await?;
    assert_eq!(removed, 1);
    assert!(std::fs::metadata(&protected_dir).is_ok());
    assert!(std::fs::metadata(&expired_dir).is_err());
    storage.shutdown()?;
    Ok(())
}

#[tokio::test]
async fn gc_protects_review_pending_worktrees() -> TestResult {
    use bistre_protocol::RunStatus;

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

#[test]
fn subagent_summary_caps_utf8_boundary() {
    let raw = "héllo ".repeat(2000);
    let capped = bistre_protocol::stage_handoff::cap_subagent_summary(&raw);
    assert!(capped.len() <= bistre_protocol::stage_handoff::MAX_SUBAGENT_SUMMARY_BYTES);
    assert!(capped.ends_with("...[truncated]"));
}

#[tokio::test]
async fn copy_sandbox_fallback_isolates_secrets() -> TestResult {
    let dir = tempdir()?;
    let (workspace, data) = (dir.path().join("workspace"), dir.path().join("data"));
    write_files(
        &workspace,
        &[
            ("hello.txt", b"original"),
            (".env", b"API_KEY=secret"),
            ("target/c.bin", b"junk"),
        ],
    )?;
    let session = prepare_overlay_worktree(&workspace, &data, "copy-fallback-1").await?;
    let wt_path = Path::new(&session.worktree_path);
    assert!(!session.used_git_worktree);
    assert!(
        !crate::agent::subagent::worktree_ops::detect_used_git_worktree(
            wt_path,
            session.base_commit_sha.as_deref(),
        )
    );
    assert_eq!(
        std::fs::read_to_string(wt_path.join("hello.txt"))?,
        "original"
    );
    assert!(std::fs::symlink_metadata(wt_path.join(".env")).is_err());
    assert!(std::fs::symlink_metadata(wt_path.join("target/c.bin")).is_err());
    write_files(wt_path, &[("hello.txt", b"modified")])?;
    assert_eq!(
        std::fs::read_to_string(workspace.join("hello.txt"))?,
        "original"
    );
    cleanup_subagent_worktree(&workspace, wt_path).await?;
    assert!(std::fs::symlink_metadata(wt_path).is_err());
    Ok(())
}

#[tokio::test]
async fn non_git_fallback_worktree_preview_apply() -> TestResult {
    let dir = tempdir()?;
    let (workspace, data) = (dir.path().join("non_git_ws"), dir.path().join("data"));
    write_files(&workspace, &[("app.txt", b"v1\n"), ("keep.txt", b"same\n")])?;
    let session = prepare_overlay_worktree(&workspace, &data, "non-git-apply").await?;
    let wt_path = Path::new(&session.worktree_path);
    assert!(!session.used_git_worktree);
    write_files(wt_path, &[("app.txt", b"v2\n"), ("added.txt", b"new\n")])?;
    let preview = preview_worktree_diff(&session).await?;
    assert!(preview.unified_diff.contains("app.txt") && preview.unified_diff.contains("added.txt"));
    assert_eq!(preview.files_changed.len(), 2);
    match apply_worktree_diff(&session).await? {
        WorktreeApplyOutcome::Clean { files_changed, .. } => assert_eq!(files_changed.len(), 2),
        other => return Err(format!("unexpected outcome: {other:?}").into()),
    }
    assert_eq!(std::fs::read_to_string(workspace.join("app.txt"))?, "v2\n");
    assert_eq!(
        std::fs::read_to_string(workspace.join("added.txt"))?,
        "new\n"
    );
    cleanup_subagent_worktree(&workspace, wt_path).await?;
    Ok(())
}

#[tokio::test]
async fn gc_worktrees_prunes_git_metadata() -> TestResult {
    let dir = tempdir()?;
    let (repo, data) = (dir.path().join("repo"), dir.path().join("data"));
    std::fs::create_dir_all(&data)?;
    init_test_repo(&repo, &[("base.txt", b"hello\n")]).await?;
    let session = prepare_overlay_worktree(&repo, &data, "gc-git-wt").await?;
    let wt_path = Path::new(&session.worktree_path);
    assert!(session.used_git_worktree);
    assert!(
        crate::agent::subagent::worktree_ops::detect_used_git_worktree(
            wt_path,
            session.base_commit_sha.as_deref(),
        )
    );
    let engine =
        crate::InProcessEngine::open_for_test(&data, crate::http_clients::provider_client()?)?;
    assert_eq!(
        gc_expired_subagent_worktrees(&engine.storage, &data, Duration::ZERO).await?,
        1
    );
    assert!(std::fs::symlink_metadata(wt_path).is_err());
    let remaining =
        std::fs::read_dir(repo.join(".git/worktrees")).map_or(0, |rd| rd.flatten().count());
    assert_eq!(remaining, 0);
    engine.storage.shutdown()?;
    Ok(())
}

#[tokio::test]
async fn parent_worktree_tool_checks_ownership() -> TestResult {
    let dir = tempdir()?;
    let (repo, data) = (dir.path().join("repo"), dir.path().join("data"));
    std::fs::create_dir_all(&data)?;
    init_test_repo(&repo, &[("base.txt", b"hello\n")]).await?;
    let engine =
        crate::InProcessEngine::open_for_test(&data, crate::http_clients::provider_client()?)?;
    engine.storage.set_kv_meta(
        "agent.workspace_root".to_owned(),
        repo.to_string_lossy().into_owned(),
    )?;
    let wake = std::sync::Arc::new(tokio::sync::Notify::new());
    let services = engine.stream_services(&wake)?;
    let thread =
        engine
            .storage
            .create_thread(None, "WT", bistre_protocol::ThreadMode::Act, None, None)?;
    let mk_run =
        |parent: Option<String>, wt: Option<String>| bistre_storage::CreateAgentRunParams {
            thread_id: thread.id.clone(),
            parent_run_id: parent,
            root_node_id: None,
            mode: bistre_protocol::ThreadMode::Act,
            max_steps: 4,
            unattended_policy: bistre_protocol::UnattendedPolicy::DenyTier2AndContinue,
            worktree_path: wt,
        };
    let parent = engine.storage.create_agent_run(mk_run(None, None))?;
    let session = prepare_overlay_worktree(&repo, &data, "wt-tool-child").await?;
    let wt_path = Path::new(&session.worktree_path);
    write_files(wt_path, &[("base.txt", b"hello\nfrom-child\n")])?;
    let child = engine.storage.create_agent_run(mk_run(
        Some(parent.id.clone()),
        Some(session.worktree_path.clone()),
    ))?;
    let foreign = engine
        .storage
        .create_agent_run(mk_run(None, Some(session.worktree_path.clone())))?;
    let dispatch = crate::agent::subagent::worktree_ops::dispatch_subagent_worktree_tool;
    assert!(
        dispatch(
            &engine.storage,
            &services,
            &engine.events_tx,
            &thread.id,
            &parent.id,
            &serde_json::json!({"action": "preview", "sub_run_id": foreign.id})
        )
        .await
        .is_err()
    );
    let prev = dispatch(
        &engine.storage,
        &services,
        &engine.events_tx,
        &thread.id,
        &parent.id,
        &serde_json::json!({"action": "preview", "sub_run_id": child.id}),
    )
    .await?;
    assert!(prev.ok && prev.output_text.contains("from-child"));
    let app = dispatch(
        &engine.storage,
        &services,
        &engine.events_tx,
        &thread.id,
        &parent.id,
        &serde_json::json!({"action": "apply", "sub_run_id": child.id}),
    )
    .await?;
    assert!(app.ok);
    assert_eq!(
        std::fs::read_to_string(repo.join("base.txt"))?,
        "hello\nfrom-child\n"
    );
    assert!(std::fs::symlink_metadata(wt_path).is_err());
    engine.storage.shutdown()?;
    Ok(())
}
