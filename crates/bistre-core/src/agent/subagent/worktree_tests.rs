use std::path::{Path, PathBuf};

use tempfile::tempdir;

use super::super::worktree_overlay::{
    GitDirtyPaths, MAX_OVERLAY_BYTES, collect_git_dirty_paths, overlay_dirty_tree,
    overlay_git_dirty_paths, parse_git_status_porcelain_z,
};
use super::*;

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
    overlay_dirty_tree(&src, &dst, &src, &mut copied, 0)?;
    assert!(std::fs::symlink_metadata(dst.join("code/lib.rs")).is_ok());
    assert!(std::fs::symlink_metadata(dst.join(".ssh")).is_err());
    assert!(std::fs::symlink_metadata(dst.join("target")).is_err());
    Ok(())
}

async fn run_git_ok(
    git_exe: &Path,
    repo: &Path,
    args: &[&str],
) -> Result<(), Box<dyn std::error::Error>> {
    let mut cmd = git_cmd(git_exe, repo);
    cmd.args(args);
    let out = run_bounded(cmd, GIT_WORKTREE_TIMEOUT).await?;
    assert!(out.status.success(), "git {args:?} failed");
    Ok(())
}

async fn init_test_repo(
    repo: &Path,
    files: &[(&str, &[u8])],
) -> Result<PathBuf, Box<dyn std::error::Error>> {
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
    for (rel, content) in files {
        let path = repo.join(rel);
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        bistre_protocol::atomic_write_bytes_private(&path, content)?;
    }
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
        vec![
            PathBuf::from("mod.rs"),
            PathBuf::from("nested/new.rs"),
            PathBuf::from("dest.rs"),
            PathBuf::from("dup.rs"),
            PathBuf::from("after.rs"),
        ]
    );
    assert_eq!(
        parsed.remove,
        vec![
            PathBuf::from("gone.rs"),
            PathBuf::from("staged_gone.rs"),
            PathBuf::from("orig.rs"),
        ]
    );
}

#[tokio::test]
async fn clean_git_repo_reports_zero_dirty_paths_and_copies()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let repo = dir.path().join("repo");
    let dst = dir.path().join("dst");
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
async fn prepare_overlay_applies_modified_untracked_renamed_and_deleted()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let repo = dir.path().join("repo");
    let data_dir = dir.path().join("data");
    let git_exe = init_test_repo(
        &repo,
        &[
            ("tracked.txt", b"original"),
            ("old_name.txt", b"rename me"),
            ("delete_me.txt", b"bye"),
        ],
    )
    .await?;

    bistre_protocol::atomic_write_bytes_private(&repo.join("tracked.txt"), b"edited")?;
    std::fs::create_dir_all(repo.join("nested/sub"))?;
    bistre_protocol::atomic_write_bytes_private(
        &repo.join("nested/sub/untracked.txt"),
        b"brand new",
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
fn overlay_git_dirty_paths_filters_secrets_pruned_dirs_depth_and_byte_cap()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let src = dir.path().join("src");
    let dst = dir.path().join("dst");
    std::fs::create_dir_all(src.join("target"))?;
    std::fs::create_dir_all(src.join("a/b/c/d/e/f/g/h/i/j/k/l/m"))?;
    bistre_protocol::atomic_write_bytes_private(&src.join(".env"), b"SECRET=1")?;
    bistre_protocol::atomic_write_bytes_private(&src.join("target/out.bin"), b"build")?;
    bistre_protocol::atomic_write_bytes_private(
        &src.join("a/b/c/d/e/f/g/h/i/j/k/l/m/too_deep.txt"),
        b"deep",
    )?;
    bistre_protocol::atomic_write_bytes_private(&src.join("small.txt"), b"12345")?;
    bistre_protocol::atomic_write_bytes_private(&src.join("over_cap.txt"), b"0123456789ab")?;

    let dirty = GitDirtyPaths {
        copy: vec![
            PathBuf::from(".env"),
            PathBuf::from("target/out.bin"),
            PathBuf::from("a/b/c/d/e/f/g/h/i/j/k/l/m/too_deep.txt"),
            PathBuf::from("small.txt"),
            PathBuf::from("over_cap.txt"),
        ],
        remove: Vec::new(),
    };
    let mut copied = MAX_OVERLAY_BYTES - 10;
    overlay_git_dirty_paths(&src, &dst, &dirty, &mut copied)?;

    assert!(std::fs::symlink_metadata(dst.join(".env")).is_err());
    assert!(std::fs::symlink_metadata(dst.join("target/out.bin")).is_err());
    assert!(std::fs::symlink_metadata(dst.join("a/b/c/d/e/f/g/h/i/j/k/l/m/too_deep.txt")).is_err());
    assert_eq!(std::fs::read(dst.join("small.txt"))?, b"12345");
    assert!(std::fs::symlink_metadata(dst.join("over_cap.txt")).is_err());
    assert_eq!(copied, MAX_OVERLAY_BYTES - 5);
    Ok(())
}

#[cfg(unix)]
#[test]
fn overlay_git_dirty_paths_skips_symlinks() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let src = dir.path().join("src");
    let dst = dir.path().join("dst");
    std::fs::create_dir_all(&src)?;
    bistre_protocol::atomic_write_bytes_private(&src.join("real.txt"), b"ok")?;
    std::os::unix::fs::symlink(src.join("real.txt"), src.join("link.txt"))?;

    let dirty = GitDirtyPaths {
        copy: vec![PathBuf::from("link.txt"), PathBuf::from("real.txt")],
        remove: Vec::new(),
    };
    let mut copied = 0_u64;
    overlay_git_dirty_paths(&src, &dst, &dirty, &mut copied)?;

    assert!(std::fs::symlink_metadata(dst.join("link.txt")).is_err());
    assert_eq!(std::fs::read(dst.join("real.txt"))?, b"ok");
    Ok(())
}
