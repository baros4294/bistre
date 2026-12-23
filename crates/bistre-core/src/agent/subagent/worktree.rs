//! Host-safe `subagent-worktrees/` isolation, zero-self-conflict dirty overlay,
//! 3-way patch application with clean conflict abort, and bounded worktree GC.

use std::{
    collections::HashSet,
    path::{Path, PathBuf},
    time::{Duration, SystemTime},
};

use bistre_protocol::{BistreError, BistreResult};
use bistre_storage::StorageHandle;
use serde::{Deserialize, Serialize};

use super::worktree_overlay::{
    collect_git_dirty_paths, overlay_dirty_tree, overlay_git_dirty_paths,
};
use crate::process_util::{no_window_command, resolve_trusted_system_exe, run_bounded};

/// Directory under `<data_dir>` holding subagent worktrees (disjoint from `cron-worktrees/`).
pub(crate) const SUBAGENT_WORKTREES_DIR: &str = "subagent-worktrees";
/// Timeout for one git operation inside worktree lifecycle.
pub(crate) const GIT_WORKTREE_TIMEOUT: Duration = Duration::from_mins(2);

/// Persistent state for one isolated subagent worktree.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct SubagentWorktreeState {
    pub(crate) sub_run_id: String,
    pub(crate) source_root: String,
    pub(crate) worktree_path: String,
    pub(crate) base_commit_sha: Option<String>,
    pub(crate) used_git_worktree: bool,
}

impl SubagentWorktreeState {
    pub(crate) fn new(
        sub_run_id: &str,
        source_root: &Path,
        worktree_path: &Path,
        base_commit_sha: Option<String>,
        used_git_worktree: bool,
    ) -> Self {
        Self {
            sub_run_id: sub_run_id.to_owned(),
            source_root: source_root.display().to_string(),
            worktree_path: worktree_path.display().to_string(),
            base_commit_sha,
            used_git_worktree,
        }
    }
}

/// Read-only diff and changed file paths computed from a preserved subagent worktree.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct WorktreePreview {
    pub(crate) unified_diff: String,
    pub(crate) files_changed: Vec<String>,
}

/// Outcome of applying or checking a worker's diff against the parent workspace.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum WorktreeApplyOutcome {
    Clean {
        unified_diff: String,
    },
    ConflictPreserved {
        unified_diff: String,
        reason: String,
    },
    NoChanges,
}

pub(crate) fn git_cmd(git_exe: &Path, repo: &Path) -> tokio::process::Command {
    let mut cmd = no_window_command(git_exe);
    #[cfg(windows)]
    cmd.args(["-c", "core.longpaths=true"]);
    cmd.arg("-C").arg(repo);
    cmd
}

pub(super) fn wt_err(detail: &str) -> BistreError {
    crate::tool_spill::err_internal(detail)
}

fn prepare_worktree_parent_sync(src_c: &Path, parent_c: &Path) -> BistreResult<bool> {
    if !std::fs::symlink_metadata(src_c).is_ok_and(|m| m.is_dir()) {
        return Err(crate::tool_spill::err_not_found("workspace_root_missing"));
    }
    bistre_protocol::ensure_private_dir(parent_c).map_err(|_| wt_err("worktree_parent_dir"))?;
    Ok(std::fs::symlink_metadata(src_c.join(".git")).is_ok())
}

/// Prepares a detached-HEAD worktree under `<data_dir>/subagent-worktrees/wt-<sub_run_id>`,
/// overlays filtered uncommitted parent edits, and commits that overlay as a temporary base
/// commit so `git diff <base_commit_sha>` contains ONLY worker edits (`W`).
pub(crate) async fn prepare_overlay_worktree(
    source_root: &Path,
    data_dir: &Path,
    sub_run_id: &str,
) -> BistreResult<SubagentWorktreeState> {
    let scratch_parent = data_dir.join(SUBAGENT_WORKTREES_DIR);
    let target_dir = scratch_parent.join(format!("wt-{sub_run_id}"));
    let (src_c, parent_c) = (source_root.to_path_buf(), scratch_parent.clone());
    let is_git_repo =
        crate::off_worker::blocking(move || prepare_worktree_parent_sync(&src_c, &parent_c))
            .await?;

    let mut base_commit_sha = None;
    if is_git_repo && let Some(git_exe) = resolve_trusted_system_exe("git") {
        let mut add = git_cmd(&git_exe, source_root);
        add.args(["worktree", "add", "--detach"])
            .arg(&target_dir)
            .arg("HEAD");
        let target_check = target_dir.clone();
        if let Ok(out) = run_bounded(add, GIT_WORKTREE_TIMEOUT).await
            && out.status.success()
            && tokio::task::spawn_blocking(move || std::fs::symlink_metadata(target_check))
                .await
                .is_ok_and(|res| res.is_ok_and(|m| m.is_dir()))
        {
            let dirty = collect_git_dirty_paths(source_root, &git_exe).await;
            let (s_dir, t_dir) = (source_root.to_path_buf(), target_dir.clone());
            crate::off_worker::blocking(move || {
                let mut copied = 0_u64;
                match dirty {
                    Some(paths) => overlay_git_dirty_paths(&s_dir, &t_dir, &paths, &mut copied),
                    None => overlay_dirty_tree(&s_dir, &t_dir, &s_dir, &mut copied, 0),
                }
            })
            .await?;
            base_commit_sha = Some(commit_overlay_base(&git_exe, &target_dir).await?);
        }
    }
    let used_git = base_commit_sha.is_some();
    if !used_git {
        let (s_dir, t_dir) = (source_root.to_path_buf(), target_dir.clone());
        crate::off_worker::blocking(move || overlay_dirty_tree(&s_dir, &t_dir, &s_dir, &mut 0, 0))
            .await?;
    }
    Ok(SubagentWorktreeState::new(
        sub_run_id,
        source_root,
        &target_dir,
        base_commit_sha,
        used_git,
    ))
}

async fn run_git_best_effort(git_exe: &Path, repo: &Path, args: &[&str], label: &str) {
    let mut cmd = git_cmd(git_exe, repo);
    cmd.args(args);
    match run_bounded(cmd, GIT_WORKTREE_TIMEOUT).await {
        Ok(out) if out.status.success() => {}
        other => tracing::debug!(?other, label, "git subcommand did not succeed"),
    }
}

async fn run_git_stdout(
    git_exe: &Path,
    repo: &Path,
    args: &[&str],
    detail: &'static str,
) -> BistreResult<String> {
    let mut cmd = git_cmd(git_exe, repo);
    cmd.args(args);
    let out = run_bounded(cmd, GIT_WORKTREE_TIMEOUT)
        .await
        .map_err(|_| wt_err(detail))?;
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

async fn commit_overlay_base(git_exe: &Path, worktree: &Path) -> BistreResult<String> {
    const COMMIT_ARGS: &[&str] = &[
        "-c",
        "user.name=bistre-subagent",
        "-c",
        "user.email=subagent@bistre.local",
        "commit",
        "--allow-empty",
        "--no-verify",
        "-m",
        "bistre-overlay-base",
    ];
    run_git_best_effort(git_exe, worktree, &["add", "-A"], "overlay_add").await;
    run_git_best_effort(git_exe, worktree, COMMIT_ARGS, "overlay_commit").await;
    Ok(run_git_stdout(
        git_exe,
        worktree,
        &["rev-parse", "HEAD"],
        "worktree_base_rev",
    )
    .await?
    .trim()
    .to_owned())
}

/// Private directory under `<data_dir>/subagent-worktrees/` holding `.patch` files outside any worktree.
const SUBAGENT_PATCHES_DIR: &str = ".patches";

fn patch_file_path(wt: &Path, sub_run_id: &str) -> PathBuf {
    wt.parent()
        .unwrap_or(wt)
        .join(SUBAGENT_PATCHES_DIR)
        .join(format!("{sub_run_id}.patch"))
}

fn remove_patch_file_for_worktree_sync(worktree_path: &Path) {
    let Some(sub_run_id) = worktree_path
        .file_name()
        .and_then(|n| n.to_str())
        .and_then(|n| n.strip_prefix("wt-"))
    else {
        return;
    };
    let patch_path = patch_file_path(worktree_path, sub_run_id);
    if std::fs::symlink_metadata(&patch_path).is_ok()
        && let Err(err) = std::fs::remove_file(&patch_path)
    {
        tracing::debug!(error = %err, path = %patch_path.display(), "patch file cleanup failed");
    }
}

/// Computes the worker-only unified diff against `state.base_commit_sha` (or `HEAD`).
pub(crate) async fn compute_worktree_diff(
    state: &SubagentWorktreeState,
) -> BistreResult<Option<String>> {
    let preview = preview_worktree_diff(state).await?;
    Ok((!preview.unified_diff.trim().is_empty()).then_some(preview.unified_diff))
}

async fn capture_worktree_diff(
    git_exe: &Path,
    wt: &Path,
    base: &str,
) -> BistreResult<WorktreePreview> {
    // Stage worker untracked files so `git diff <base>` captures new files too.
    run_git_best_effort(git_exe, wt, &["add", "-A"], "worktree_stage").await;
    let unified_diff =
        run_git_stdout(git_exe, wt, &["diff", "--cached", base], "worktree_diff").await?;
    if unified_diff.trim().is_empty() {
        return Ok(WorktreePreview::default());
    }
    let names_out = run_git_stdout(
        git_exe,
        wt,
        &["diff", "--cached", "--name-only", base],
        "worktree_diff",
    )
    .await?;
    let files_changed = names_out
        .lines()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .collect();
    Ok(WorktreePreview {
        unified_diff,
        files_changed,
    })
}

fn resolve_git_exe() -> BistreResult<PathBuf> {
    resolve_trusted_system_exe("git").ok_or_else(|| wt_err("git_unavailable"))
}

/// Computes worker-only unified diff and changed file paths without modifying `source_root`.
pub(crate) async fn preview_worktree_diff(
    state: &SubagentWorktreeState,
) -> BistreResult<WorktreePreview> {
    let wt = Path::new(&state.worktree_path);
    if !state.used_git_worktree || tokio::fs::symlink_metadata(wt).await.is_err() {
        return Ok(WorktreePreview::default());
    }
    let git_exe = resolve_git_exe()?;
    let base = state.base_commit_sha.as_deref().unwrap_or("HEAD");
    capture_worktree_diff(&git_exe, wt, base).await
}

async fn run_git_apply_step(
    git_exe: &Path,
    src: &Path,
    patch_file: &Path,
    check_only: bool,
) -> BistreResult<Option<String>> {
    let mut cmd = git_cmd(git_exe, src);
    let (args, detail): (&[&str], &str) = if check_only {
        (&["apply", "--check", "--3way"], "worktree_apply_check")
    } else {
        (&["apply", "--3way"], "worktree_apply")
    };
    cmd.args(args).arg(patch_file);
    let out = run_bounded(cmd, GIT_WORKTREE_TIMEOUT)
        .await
        .map_err(|_| wt_err(detail))?;
    Ok((!out.status.success()).then(|| String::from_utf8_lossy(&out.stderr).trim().to_owned()))
}

async fn apply_or_check_worktree_diff(
    state: &SubagentWorktreeState,
    apply_patch: bool,
) -> BistreResult<WorktreeApplyOutcome> {
    if !state.used_git_worktree {
        return Ok(WorktreeApplyOutcome::NoChanges);
    }
    let git_exe = resolve_git_exe()?;
    let (wt, src) = (
        Path::new(&state.worktree_path),
        Path::new(&state.source_root),
    );
    let base = state.base_commit_sha.as_deref().unwrap_or("HEAD");
    let preview = capture_worktree_diff(&git_exe, wt, base).await?;
    if preview.unified_diff.trim().is_empty() {
        return Ok(WorktreeApplyOutcome::NoChanges);
    }
    let patch_file = patch_file_path(wt, &state.sub_run_id);
    let (patch_bytes, patch_path_c) =
        (preview.unified_diff.as_bytes().to_vec(), patch_file.clone());
    crate::off_worker::blocking(move || {
        if let Some(parent) = patch_path_c.parent() {
            bistre_protocol::ensure_private_dir(parent).map_err(|_| wt_err("patch_dir"))?;
        }
        bistre_protocol::atomic_write_bytes_private(&patch_path_c, &patch_bytes)
            .map_err(|_| wt_err("patch_write"))
    })
    .await?;
    // Check first so overlapping edits fail closed with zero conflict markers left in workspace.
    let conflict = match run_git_apply_step(&git_exe, src, &patch_file, true).await? {
        Some(reason) => Some(reason),
        None if apply_patch => run_git_apply_step(&git_exe, src, &patch_file, false).await?,
        None => None,
    };
    Ok(match conflict {
        Some(reason) => WorktreeApplyOutcome::ConflictPreserved {
            unified_diff: preview.unified_diff,
            reason,
        },
        None => WorktreeApplyOutcome::Clean {
            unified_diff: preview.unified_diff,
        },
    })
}

/// Checks worker-only `unified_diff` against `source_root` without mutating it.
pub(crate) async fn check_worktree_diff(
    state: &SubagentWorktreeState,
) -> BistreResult<WorktreeApplyOutcome> {
    apply_or_check_worktree_diff(state, false).await
}

/// Computes worker-only `unified_diff` strictly against `base_commit_sha` and applies it to
/// `source_root` via `git apply --3way`; aborts cleanly with zero conflict markers on conflict.
pub(crate) async fn apply_worktree_diff(
    state: &SubagentWorktreeState,
) -> BistreResult<WorktreeApplyOutcome> {
    apply_or_check_worktree_diff(state, true).await
}

fn remove_dir_if_present_sync(target: &Path) -> bool {
    std::fs::symlink_metadata(target).is_err()
        || std::fs::remove_dir_all(target)
            .inspect_err(|err| {
                tracing::debug!(error = %err, path = %target.display(), "deferred locked worktree cleanup");
            })
            .is_ok()
}

/// Removes one subagent worktree cleanly (`--force --force` + `git worktree prune` + retry).
pub(crate) async fn cleanup_subagent_worktree(
    source_root: &Path,
    worktree_path: &Path,
) -> BistreResult<()> {
    if let Some(git_exe) = resolve_trusted_system_exe("git") {
        let mut rm = git_cmd(&git_exe, source_root);
        rm.args(["worktree", "remove", "--force", "--force"])
            .arg(worktree_path);
        if let Err(err) = run_bounded(rm, GIT_WORKTREE_TIMEOUT).await {
            tracing::debug!(key = err.key.as_key(), "worktree_remove failed");
        }
        run_git_best_effort(
            &git_exe,
            source_root,
            &["worktree", "prune"],
            "worktree_prune",
        )
        .await;
    }
    for attempt in 0..3_u8 {
        let target = worktree_path.to_path_buf();
        let removed = crate::off_worker::blocking(move || {
            remove_patch_file_for_worktree_sync(&target);
            Ok(remove_dir_if_present_sync(&target))
        })
        .await?;
        if removed || attempt >= 2 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    Ok(())
}

/// Bounded GC: prunes ONLY expired `Completed`, `Failed`, `Cancelled`, or `Interrupted` worktrees
/// under `subagent-worktrees/`; NEVER touches active, `Stopped`, `ReviewPending`,
/// `ConflictPreserved`, or `cron-worktrees/`.
pub(crate) async fn gc_expired_subagent_worktrees(
    storage: &StorageHandle,
    data_dir: &Path,
    max_age: Duration,
) -> BistreResult<u32> {
    let wt_dir = data_dir.join(SUBAGENT_WORKTREES_DIR);
    let protected: HashSet<String> = storage
        .list_protected_worktree_paths()?
        .into_iter()
        .collect();

    crate::off_worker::blocking(move || Ok(gc_expired_worktrees_sync(&wt_dir, &protected, max_age)))
        .await
}

/// Spawns bounded boot-time GC for expired subagent worktrees (`24h` TTL) when running inside a
/// Tokio runtime. Protects active, `Stopped`, and `ConflictPreserved` runs and ignores `cron-worktrees/`.
pub(crate) fn spawn_startup_worktree_gc(storage: std::sync::Arc<StorageHandle>, data_dir: PathBuf) {
    let Ok(handle) = tokio::runtime::Handle::try_current() else {
        return;
    };
    handle.spawn(async move {
        match gc_expired_subagent_worktrees(&storage, &data_dir, Duration::from_hours(24)).await {
            Ok(0) => {}
            Ok(pruned) => tracing::info!(pruned, "pruned expired subagent worktrees on boot"),
            Err(err) => tracing::warn!(key = err.key.as_key(), "boot subagent worktree GC failed"),
        }
    });
}

fn gc_expired_worktrees_sync(wt_dir: &Path, protected: &HashSet<String>, max_age: Duration) -> u32 {
    let Ok(entries) = std::fs::read_dir(wt_dir) else {
        return 0;
    };
    let now = SystemTime::now();
    let mut pruned = 0_u32;
    for entry in entries.flatten().take(128) {
        let name = entry.file_name();
        if !name.to_string_lossy().starts_with("wt-") {
            continue;
        }
        let path = entry.path();
        if !protected.contains(&path.display().to_string())
            && let Ok(meta) = entry.metadata()
            && let Ok(modified) = meta.modified()
            && let Ok(age) = now.duration_since(modified)
            && age >= max_age
            && std::fs::remove_dir_all(&path).is_ok()
        {
            remove_patch_file_for_worktree_sync(&path);
            pruned = pruned.saturating_add(1);
        }
    }
    pruned
}

#[cfg(test)]
#[path = "worktree_tests.rs"]
mod tests;
