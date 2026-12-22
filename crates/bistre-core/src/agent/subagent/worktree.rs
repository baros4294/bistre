//! Host-safe `subagent-worktrees/` isolation, zero-self-conflict dirty overlay (`A-028`, `A-078`),
//! 3-way patch application with clean conflict abort, and bounded worktree GC.

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, RunStatus};
use bistre_storage::StorageHandle;
use serde::{Deserialize, Serialize};

use crate::process_util::{no_window_command, resolve_trusted_system_exe, run_bounded};
use crate::tools::secret_paths::is_forbidden_secret_path;

/// Directory under `<data_dir>` holding subagent worktrees (disjoint from `cron-worktrees/`).
pub(crate) const SUBAGENT_WORKTREES_DIR: &str = "subagent-worktrees";
/// Timeout for one git operation inside worktree lifecycle.
const GIT_WORKTREE_TIMEOUT: Duration = Duration::from_secs(120);
/// Maximum bytes copied during dirty overlay (`64 MiB`).
const MAX_OVERLAY_BYTES: u64 = 64 * 1024 * 1024;
/// Maximum directory depth walked during dirty overlay.
const MAX_OVERLAY_DEPTH: u8 = 12;
/// Directories pruned BEFORE descending during overlay copy (`A-028`, `A-078`).
const PRUNED_OVERLAY_DIRS: &[&str] = &[
    ".git",
    "target",
    "build",
    "node_modules",
    ".dart_tool",
    ".bistre-dev",
    ".ssh",
    ".aws",
    ".kube",
    ".docker",
];

/// Persistent state for one isolated subagent worktree.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct SubagentWorktreeState {
    pub(crate) sub_run_id: String,
    pub(crate) source_root: String,
    pub(crate) worktree_path: String,
    pub(crate) base_commit_sha: Option<String>,
    pub(crate) used_git_worktree: bool,
}

/// Read-only diff and changed file paths computed from a preserved subagent worktree.
#[derive(Debug, Clone, PartialEq, Eq)]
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

fn git_cmd(git_exe: &Path, repo: &Path) -> tokio::process::Command {
    let mut cmd = no_window_command(git_exe);
    #[cfg(windows)]
    cmd.args(["-c", "core.longpaths=true"]);
    cmd.arg("-C").arg(repo);
    cmd
}

fn prepare_worktree_parent_sync(src_c: &Path, parent_c: &Path) -> BistreResult<bool> {
    if !std::fs::symlink_metadata(src_c).is_ok_and(|m| m.is_dir()) {
        return Err(BistreError::with_detail(
            DiagnosticKey::StorageNotFound,
            "workspace_root_missing",
        ));
    }
    bistre_protocol::ensure_private_dir(parent_c).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::InternalError, "worktree_parent_dir")
    })?;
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
            let ignored = collect_git_ignored(source_root, &git_exe).await;
            let (s_dir, t_dir) = (source_root.to_path_buf(), target_dir.clone());
            crate::off_worker::blocking(move || {
                let mut copied = 0_u64;
                overlay_dirty_tree(&s_dir, &t_dir, &s_dir, &ignored, &mut copied, 0)
            })
            .await?;
            let base_sha = commit_overlay_base(&git_exe, &target_dir).await?;
            return Ok(SubagentWorktreeState {
                sub_run_id: sub_run_id.to_owned(),
                source_root: source_root.display().to_string(),
                worktree_path: target_dir.display().to_string(),
                base_commit_sha: Some(base_sha),
                used_git_worktree: true,
            });
        }
    }

    let (s_dir, t_dir) = (source_root.to_path_buf(), target_dir.clone());
    crate::off_worker::blocking(move || {
        let mut copied = 0_u64;
        overlay_dirty_tree(&s_dir, &t_dir, &s_dir, &HashSet::new(), &mut copied, 0)
    })
    .await?;
    Ok(SubagentWorktreeState {
        sub_run_id: sub_run_id.to_owned(),
        source_root: source_root.display().to_string(),
        worktree_path: target_dir.display().to_string(),
        base_commit_sha: None,
        used_git_worktree: false,
    })
}

async fn collect_git_ignored(source_root: &Path, git_exe: &Path) -> HashSet<PathBuf> {
    let mut cmd = git_cmd(git_exe, source_root);
    cmd.args(["status", "--ignored", "--porcelain", "-z"]);
    let Ok(out) = run_bounded(cmd, GIT_WORKTREE_TIMEOUT).await else {
        return HashSet::new();
    };
    if !out.status.success() {
        return HashSet::new();
    }
    let mut ignored = HashSet::new();
    for entry in out.stdout.split(|&b| b == 0) {
        if entry.starts_with(b"!! ")
            && let Some(path_bytes) = entry.get(3..)
            && let Ok(rel) = std::str::from_utf8(path_bytes)
        {
            ignored.insert(PathBuf::from(rel.trim_end_matches('/')));
        }
    }
    ignored
}

fn overlay_dirty_tree(
    src: &Path,
    dst: &Path,
    root: &Path,
    ignored: &HashSet<PathBuf>,
    copied_bytes: &mut u64,
    depth: u8,
) -> BistreResult<()> {
    if depth > MAX_OVERLAY_DEPTH || *copied_bytes >= MAX_OVERLAY_BYTES {
        return Ok(());
    }
    bistre_protocol::ensure_private_dir(dst)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "overlay_mkdir"))?;
    let Ok(entries) = std::fs::read_dir(src) else {
        return Ok(());
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let name_str = name.to_string_lossy();
        if PRUNED_OVERLAY_DIRS.contains(&name_str.as_ref()) {
            continue;
        }
        let from = entry.path();
        let rel = from.strip_prefix(root).unwrap_or(&from);
        let rel_str = rel.to_string_lossy().replace('\\', "/");
        if ignored.contains(rel) || is_forbidden_secret_path(&rel_str) {
            continue;
        }
        let Ok(meta) = std::fs::symlink_metadata(&from) else {
            continue;
        };
        if meta.is_symlink() {
            continue;
        }
        let to = dst.join(&name);
        if meta.is_dir() {
            overlay_dirty_tree(
                &from,
                &to,
                root,
                ignored,
                copied_bytes,
                depth.saturating_add(1),
            )?;
        } else if meta.is_file() {
            let file_len = meta.len();
            if copied_bytes.saturating_add(file_len) > MAX_OVERLAY_BYTES {
                continue;
            }
            if let Ok(bytes) = std::fs::read(&from) {
                let same = std::fs::read(&to).is_ok_and(|existing| existing == bytes);
                if !same {
                    bistre_protocol::atomic_write_bytes_private(&to, &bytes).map_err(|_| {
                        BistreError::with_detail(DiagnosticKey::InternalError, "overlay_copy")
                    })?;
                    *copied_bytes = copied_bytes.saturating_add(file_len);
                }
            }
        }
    }
    Ok(())
}

async fn run_git_best_effort(cmd: tokio::process::Command, label: &str) {
    match run_bounded(cmd, GIT_WORKTREE_TIMEOUT).await {
        Ok(out) if !out.status.success() => {
            tracing::debug!(code = ?out.status.code(), label, "git subcommand exited non-zero");
        }
        Ok(_) => {}
        Err(err) => {
            tracing::debug!(key = err.key.as_key(), label, "git subcommand failed");
        }
    }
}

async fn commit_overlay_base(git_exe: &Path, worktree: &Path) -> BistreResult<String> {
    let mut add = git_cmd(git_exe, worktree);
    add.args(["add", "-A"]);
    run_git_best_effort(add, "overlay_add").await;

    let mut commit = git_cmd(git_exe, worktree);
    commit.args([
        "-c",
        "user.name=bistre-subagent",
        "-c",
        "user.email=subagent@bistre.local",
        "commit",
        "--allow-empty",
        "--no-verify",
        "-m",
        "bistre-overlay-base",
    ]);
    run_git_best_effort(commit, "overlay_commit").await;

    let mut rev = git_cmd(git_exe, worktree);
    rev.args(["rev-parse", "HEAD"]);
    let out = run_bounded(rev, GIT_WORKTREE_TIMEOUT)
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "worktree_base_rev"))?;
    Ok(String::from_utf8_lossy(&out.stdout).trim().to_owned())
}

async fn stage_and_diff_worktree(
    git_exe: &Path,
    wt: &Path,
    base: &str,
) -> BistreResult<WorktreePreview> {
    // Stage worker untracked files so `git diff <base>` captures new files too.
    let mut add_cmd = git_cmd(git_exe, wt);
    add_cmd.args(["add", "-A"]);
    run_git_best_effort(add_cmd, "worktree_stage").await;

    let mut diff_cmd = git_cmd(git_exe, wt);
    diff_cmd.args(["diff", "--cached", base]);
    let diff_out = run_bounded(diff_cmd, GIT_WORKTREE_TIMEOUT)
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "worktree_diff"))?;
    let unified_diff = String::from_utf8_lossy(&diff_out.stdout).into_owned();
    if unified_diff.trim().is_empty() {
        return Ok(WorktreePreview {
            unified_diff: String::new(),
            files_changed: Vec::new(),
        });
    }

    let mut names_cmd = git_cmd(git_exe, wt);
    names_cmd.args(["diff", "--cached", "--name-only", base]);
    let names_out = run_bounded(names_cmd, GIT_WORKTREE_TIMEOUT)
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "worktree_diff"))?;
    let files_changed = String::from_utf8_lossy(&names_out.stdout)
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

fn path_exists_sync(target: &Path) -> bool {
    std::fs::symlink_metadata(target).is_ok()
}

/// Computes worker-only unified diff and changed file paths without modifying `source_root`.
pub(crate) async fn preview_worktree_diff(
    state: &SubagentWorktreeState,
) -> BistreResult<WorktreePreview> {
    if !state.used_git_worktree {
        return Ok(WorktreePreview {
            unified_diff: String::new(),
            files_changed: Vec::new(),
        });
    }
    let Some(git_exe) = resolve_trusted_system_exe("git") else {
        return Err(BistreError::with_detail(
            DiagnosticKey::InternalError,
            "git_unavailable",
        ));
    };
    let wt = Path::new(&state.worktree_path);
    let wt_check = wt.to_path_buf();
    if !crate::off_worker::blocking(move || Ok(path_exists_sync(&wt_check))).await? {
        return Ok(WorktreePreview {
            unified_diff: String::new(),
            files_changed: Vec::new(),
        });
    }
    let base = state.base_commit_sha.as_deref().unwrap_or("HEAD");
    stage_and_diff_worktree(&git_exe, wt, base).await
}

async fn apply_or_check_worktree_diff(
    state: &SubagentWorktreeState,
    apply_patch: bool,
) -> BistreResult<WorktreeApplyOutcome> {
    if !state.used_git_worktree {
        return Ok(WorktreeApplyOutcome::NoChanges);
    }
    let Some(git_exe) = resolve_trusted_system_exe("git") else {
        return Err(BistreError::with_detail(
            DiagnosticKey::InternalError,
            "git_unavailable",
        ));
    };
    let wt = Path::new(&state.worktree_path);
    let src = Path::new(&state.source_root);
    let base = state.base_commit_sha.as_deref().unwrap_or("HEAD");
    let preview = stage_and_diff_worktree(&git_exe, wt, base).await?;
    if preview.unified_diff.trim().is_empty() {
        return Ok(WorktreeApplyOutcome::NoChanges);
    }

    let patch_file = wt.join(".bistre-worker.patch");
    let patch_bytes = preview.unified_diff.as_bytes().to_vec();
    let patch_path_c = patch_file.clone();
    crate::off_worker::blocking(move || {
        bistre_protocol::atomic_write_bytes_private(&patch_path_c, &patch_bytes)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "patch_write"))
    })
    .await?;

    // Check first so overlapping edits fail closed with zero conflict markers left in workspace.
    let mut check = git_cmd(&git_exe, src);
    check.args(["apply", "--check", "--3way"]).arg(&patch_file);
    let check_out = run_bounded(check, GIT_WORKTREE_TIMEOUT)
        .await
        .map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InternalError, "worktree_apply_check")
        })?;
    if !check_out.status.success() {
        let reason = String::from_utf8_lossy(&check_out.stderr).trim().to_owned();
        return Ok(WorktreeApplyOutcome::ConflictPreserved {
            unified_diff: preview.unified_diff,
            reason,
        });
    }
    if !apply_patch {
        return Ok(WorktreeApplyOutcome::Clean {
            unified_diff: preview.unified_diff,
        });
    }

    let mut apply = git_cmd(&git_exe, src);
    apply.args(["apply", "--3way"]).arg(&patch_file);
    let apply_out = run_bounded(apply, GIT_WORKTREE_TIMEOUT)
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "worktree_apply"))?;
    if !apply_out.status.success() {
        let reason = String::from_utf8_lossy(&apply_out.stderr).trim().to_owned();
        return Ok(WorktreeApplyOutcome::ConflictPreserved {
            unified_diff: preview.unified_diff,
            reason,
        });
    }
    Ok(WorktreeApplyOutcome::Clean {
        unified_diff: preview.unified_diff,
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
    if std::fs::symlink_metadata(target).is_err() {
        return true;
    }
    match std::fs::remove_dir_all(target) {
        Ok(()) => true,
        Err(err) => {
            tracing::debug!(error = %err, path = %target.display(), "deferred locked worktree cleanup");
            false
        }
    }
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
        run_git_best_effort(rm, "worktree_remove").await;

        let mut prune = git_cmd(&git_exe, source_root);
        prune.args(["worktree", "prune"]);
        run_git_best_effort(prune, "worktree_prune").await;
    }
    for attempt in 0..3_u8 {
        let target = worktree_path.to_path_buf();
        let removed =
            crate::off_worker::blocking(move || Ok(remove_dir_if_present_sync(&target))).await?;
        if removed || attempt >= 2 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    Ok(())
}

/// Discards a preserved conflict worktree cleanly and removes its directory.
pub(crate) async fn discard_subagent_worktree(
    source_root: &Path,
    worktree_path: &Path,
) -> BistreResult<()> {
    cleanup_subagent_worktree(source_root, worktree_path).await
}

/// Bounded GC: prunes ONLY expired `Completed`, `Failed`, or `Interrupted` worktrees under
/// `subagent-worktrees/`; NEVER touches active, `Stopped`, `ReviewPending`, `ConflictPreserved`,
/// or `cron-worktrees/`.
pub(crate) async fn gc_expired_subagent_worktrees(
    storage: &StorageHandle,
    data_dir: &Path,
    max_age: Duration,
) -> BistreResult<u32> {
    let wt_dir = data_dir.join(SUBAGENT_WORKTREES_DIR);
    let runs = storage.list_agent_runs(None, false, 200)?;
    let protected: HashSet<String> = runs
        .iter()
        .filter(|r| {
            matches!(
                r.status,
                RunStatus::Running
                    | RunStatus::WaitingApproval
                    | RunStatus::WaitingForTasks
                    | RunStatus::BackoffWait
                    | RunStatus::SleepPaused
                    | RunStatus::IndeterminateHalt
                    | RunStatus::Stopped
                    | RunStatus::ReviewPending
                    | RunStatus::ConflictPreserved
            )
        })
        .filter_map(|r| r.worktree_path.clone())
        .collect();

    crate::off_worker::blocking(move || Ok(gc_expired_worktrees_sync(&wt_dir, &protected, max_age)))
        .await
}

fn gc_expired_worktrees_sync(wt_dir: &Path, protected: &HashSet<String>, max_age: Duration) -> u32 {
    let Ok(entries) = std::fs::read_dir(wt_dir) else {
        return 0;
    };
    let now = SystemTime::now();
    let mut pruned = 0_u32;
    for entry in entries.flatten().take(128) {
        let path = entry.path();
        if protected.contains(&path.display().to_string()) {
            continue;
        }
        let Ok(meta) = entry.metadata() else {
            continue;
        };
        let Ok(modified) = meta.modified() else {
            continue;
        };
        let Ok(age) = now.duration_since(modified) else {
            continue;
        };
        if age >= max_age && std::fs::remove_dir_all(&path).is_ok() {
            pruned = pruned.saturating_add(1);
        }
    }
    pruned
}

/// Evaluates a finished subagent worktree: retains it as `ReviewPending` or `ConflictPreserved`
/// when changes exist, or cleans it up automatically on failure or empty diff.
pub(crate) async fn finalize_subagent_worktree(
    state: &SubagentWorktreeState,
    run_succeeded: bool,
) -> Option<RunStatus> {
    let src_root = Path::new(&state.source_root);
    let wt_path = Path::new(&state.worktree_path);
    if !run_succeeded {
        if let Err(err) = cleanup_subagent_worktree(src_root, wt_path).await {
            tracing::warn!(key = err.key.as_key(), "worktree cleanup failed");
        }
        return None;
    }
    match check_worktree_diff(state).await {
        Ok(WorktreeApplyOutcome::ConflictPreserved { .. }) => Some(RunStatus::ConflictPreserved),
        Ok(WorktreeApplyOutcome::Clean { .. }) => Some(RunStatus::ReviewPending),
        Ok(WorktreeApplyOutcome::NoChanges) => {
            if let Err(err) = cleanup_subagent_worktree(src_root, wt_path).await {
                tracing::warn!(key = err.key.as_key(), "worktree cleanup failed");
            }
            None
        }
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), "worktree diff check failed");
            None
        }
    }
}

#[cfg(test)]
#[path = "worktree_tests.rs"]
mod tests;
