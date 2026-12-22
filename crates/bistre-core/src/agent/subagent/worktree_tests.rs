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

#[tokio::test]
async fn preview_and_check_worktree_leave_source_root_unmodified_until_apply() -> TestResult {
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
async fn gc_protects_review_pending_worktrees() -> TestResult {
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
