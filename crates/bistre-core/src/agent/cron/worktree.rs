//! Positive-ownership cron worktree isolation and pruning (`3B D4-6`, `A-137`).
//!
//! Invariants:
//! - Cron worktrees are created strictly under `<data_dir>/scheduled_worktrees/cron-worktrees/`
//!   with directory prefix `bistre-cron-*` AND registered in SQLite `kv_meta["cron.worktrees"]`.
//! - Pruning ONLY removes completed/orphaned worktrees matching BOTH the positive path prefix
//!   AND SQLite `cron.worktrees` registration; manual user worktrees, subagent worktrees, and
//!   active runs' worktrees are NEVER inspected or touched.
//! - Fail-closed (`A-137`): if isolated worktree creation fails, returns a typed error instead
//!   of silently falling back to the live user workspace.

use std::collections::HashSet;
use std::ffi::OsStr;
use std::path::{Component, Path, PathBuf};
use std::sync::Arc;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, ensure_private_dir};
use bistre_storage::StorageHandle;
use uuid::Uuid;

use crate::process_util::{no_window_command, resolve_trusted_system_exe, run_bounded};
use crate::subagents::{SubagentSandbox, cleanup_worktree_sandbox};

/// SQLite `kv_meta` key holding the JSON array of registered cron-owned worktrees.
pub const CRON_WORKTREES_META_KEY: &str = "cron.worktrees";
/// Dedicated subdirectory name containing only cron-owned worktrees.
pub const CRON_WORKTREE_ROOT_NAME: &str = "cron-worktrees";
/// Mandatory directory-name prefix for every cron-owned worktree.
pub const CRON_WORKTREE_DIR_PREFIX: &str = "bistre-cron-";
/// Upper bound for one `git worktree add` invocation.
const GIT_WORKTREE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(120);

/// Durable registry entry recording a cron-created isolated worktree in SQLite `kv_meta`.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct RegisteredCronWorktree {
    pub path: String,
    pub source_root: String,
    pub job_id: String,
    pub thread_id: String,
    pub used_git_worktree: bool,
    pub created_at_ms: i64,
}

/// Returns `<data_dir>/scheduled_worktrees/cron-worktrees` — dedicated root for cron worktrees.
pub fn cron_worktrees_root(data_dir: &Path) -> PathBuf {
    data_dir
        .join("scheduled_worktrees")
        .join(CRON_WORKTREE_ROOT_NAME)
}

/// Positive path discriminator: `true` ONLY when `path` is a direct child of `cron_root`
/// (whose leaf folder is `cron-worktrees`), starts with `bistre-cron-`, and contains no `..`.
pub fn is_positive_cron_worktree_path(path: &Path, cron_root: &Path) -> bool {
    cron_root.file_name() == Some(OsStr::new(CRON_WORKTREE_ROOT_NAME))
        && !path.components().any(|c| matches!(c, Component::ParentDir))
        && path.parent() == Some(cron_root)
        && path
            .file_name()
            .and_then(OsStr::to_str)
            .is_some_and(|name| {
                name.starts_with(CRON_WORKTREE_DIR_PREFIX)
                    && name.len() > CRON_WORKTREE_DIR_PREFIX.len()
            })
}

/// Loads registered cron worktrees from SQLite `kv_meta["cron.worktrees"]`.
pub fn load_registered_cron_worktrees(
    storage: &StorageHandle,
) -> BistreResult<Vec<RegisteredCronWorktree>> {
    let Some(raw) = storage
        .get_kv_meta(CRON_WORKTREES_META_KEY)?
        .filter(|s| !s.trim().is_empty())
    else {
        return Ok(Vec::new());
    };
    serde_json::from_str(&raw).map_err(|_| {
        BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "cron_worktrees_registry_corrupt",
        )
    })
}

/// Persists the cron worktrees registry to SQLite `kv_meta["cron.worktrees"]`.
pub fn save_registered_cron_worktrees(
    storage: &StorageHandle,
    entries: &[RegisteredCronWorktree],
) -> BistreResult<()> {
    let encoded = serde_json::to_string(entries).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::InternalError, "cron_worktrees_serialize")
    })?;
    storage.set_kv_meta(CRON_WORKTREES_META_KEY.to_owned(), encoded)
}

static CRON_WORKTREES_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

/// Appends one newly created cron worktree to SQLite `kv_meta["cron.worktrees"]`.
pub fn register_cron_worktree(
    storage: &StorageHandle,
    entry: RegisteredCronWorktree,
) -> BistreResult<()> {
    let _guard = bistre_protocol::lock_or_recover(&CRON_WORKTREES_LOCK, "cron_worktrees_register");
    let mut entries = load_registered_cron_worktrees(storage)?;
    entries.retain(|existing| existing.path != entry.path);
    entries.push(entry);
    save_registered_cron_worktrees(storage, &entries)
}

fn prepare_cron_worktree_dirs_sync(source_root: &Path, cron_root: &Path) -> BistreResult<bool> {
    let src_meta = std::fs::symlink_metadata(source_root).map_err(|_| {
        BistreError::with_detail(
            DiagnosticKey::StorageNotFound,
            "cron_workspace_root_missing",
        )
    })?;
    if src_meta.is_symlink() || !src_meta.is_dir() {
        return Err(BistreError::with_detail(
            DiagnosticKey::StorageNotFound,
            "cron_workspace_root_invalid",
        ));
    }
    ensure_private_dir(cron_root).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::InternalError, "cron_worktree_root_create")
    })?;
    Ok(std::fs::symlink_metadata(source_root.join(".git")).is_ok())
}

fn verify_dir_created_sync(path: &Path) -> bool {
    std::fs::symlink_metadata(path).is_ok_and(|m| !m.is_symlink() && m.is_dir())
}

fn remove_dir_best_effort_sync(path: &Path) {
    if std::fs::symlink_metadata(path).is_ok()
        && let Err(err) = std::fs::remove_dir_all(path)
    {
        tracing::debug!(error = %err, "could not remove failed cron worktree dir");
    }
}

async fn cleanup_partial_worktree_dir(path: PathBuf) {
    if let Err(err) = crate::off_worker::blocking(move || {
        remove_dir_best_effort_sync(&path);
        Ok(())
    })
    .await
    {
        tracing::debug!(
            key = err.key.as_key(),
            "failed to clean partial cron worktree"
        );
    }
}

async fn create_git_cron_worktree(source_root: &Path, target_dir: &Path) -> BistreResult<()> {
    let git_exe = resolve_trusted_system_exe("git").ok_or_else(|| {
        BistreError::with_detail(DiagnosticKey::InternalError, "cron_worktree_git_missing")
    })?;
    let mut cmd = no_window_command(git_exe);
    cmd.arg("-C")
        .arg(source_root)
        .args(["worktree", "add", "--detach"])
        .arg(target_dir)
        .arg("HEAD");
    let out = run_bounded(cmd, GIT_WORKTREE_TIMEOUT).await.map_err(|_| {
        BistreError::with_detail(DiagnosticKey::InternalError, "cron_worktree_git_failed")
    })?;
    let target_verify = target_dir.to_path_buf();
    let created =
        crate::off_worker::blocking(move || Ok(verify_dir_created_sync(&target_verify))).await?;
    if !out.status.success() || !created {
        cleanup_partial_worktree_dir(target_dir.to_path_buf()).await;
        return Err(BistreError::with_detail(
            DiagnosticKey::InternalError,
            "cron_worktree_git_failed",
        ));
    }
    Ok(())
}

/// Creates a fail-closed isolated cron worktree under `<data_dir>/scheduled_worktrees/cron-worktrees/bistre-cron-<uuid>`
/// and registers it in SQLite `kv_meta["cron.worktrees"]` (`3B D4-6`, `A-137`).
pub async fn create_isolated_cron_worktree(
    storage: &StorageHandle,
    data_dir: &Path,
    source_root: &Path,
    job_id: &str,
    thread_id: &str,
) -> BistreResult<PathBuf> {
    let cron_root = cron_worktrees_root(data_dir);
    let (src_check, root_check) = (source_root.to_path_buf(), cron_root.clone());
    let is_git_repo = crate::off_worker::blocking(move || {
        prepare_cron_worktree_dirs_sync(&src_check, &root_check)
    })
    .await?;

    let target_dir = cron_root.join(format!("{CRON_WORKTREE_DIR_PREFIX}{}", Uuid::now_v7()));
    let used_git_worktree = if is_git_repo {
        create_git_cron_worktree(source_root, &target_dir).await?;
        true
    } else {
        let (src, dst) = (source_root.to_path_buf(), target_dir.clone());
        if let Err(err) =
            crate::off_worker::blocking(move || crate::subagents::copy_dir_filtered(&src, &dst, 0))
                .await
        {
            cleanup_partial_worktree_dir(target_dir).await;
            return Err(err);
        }
        false
    };

    let entry = RegisteredCronWorktree {
        path: target_dir.display().to_string(),
        source_root: source_root.display().to_string(),
        job_id: job_id.to_owned(),
        thread_id: thread_id.to_owned(),
        used_git_worktree,
        created_at_ms: crate::turn_context::utc_now_unix_ms(),
    };
    if let Err(err) = register_cron_worktree(storage, entry) {
        let sandbox = SubagentSandbox {
            sandbox_id: String::new(),
            source_root: source_root.display().to_string(),
            sandbox_path: target_dir.display().to_string(),
            used_git_worktree,
        };
        if let Err(clean_err) = cleanup_worktree_sandbox(&sandbox).await {
            tracing::warn!(
                key = clean_err.key.as_key(),
                "failed to rollback unregistered cron worktree"
            );
        }
        return Err(err);
    }
    Ok(target_dir)
}

/// Prunes ONLY completed/orphaned worktrees matching BOTH SQLite `cron.worktrees` registration
/// AND the positive `cron-worktrees/bistre-cron-*` path prefix, keeping the newest `keep`.
/// Never inspects or prunes manual user worktrees, subagent worktrees, or active runs' worktrees.
pub async fn prune_completed_cron_worktrees(
    storage: &Arc<StorageHandle>,
    data_dir: &Path,
    keep: usize,
) -> BistreResult<usize> {
    let snapshot = crate::off_worker::off_worker(storage, |s| {
        let entries = load_registered_cron_worktrees(s)?;
        if entries.is_empty() {
            return Ok(None);
        }
        let active_runs = s.list_agent_runs(None, true, 200)?;
        Ok(Some((entries, active_runs)))
    })
    .await?;
    let Some((entries, active_runs)) = snapshot else {
        return Ok(0);
    };
    let active_threads: HashSet<String> = active_runs.iter().map(|r| r.thread_id.clone()).collect();
    let active_paths: HashSet<String> = active_runs
        .iter()
        .filter_map(|r| r.worktree_path.clone())
        .collect();
    let cron_root = cron_worktrees_root(data_dir);

    let mut eligible = Vec::new();
    for entry in entries {
        let path = Path::new(&entry.path);
        let is_active =
            active_threads.contains(&entry.thread_id) || active_paths.contains(&entry.path);
        let positive_match = is_positive_cron_worktree_path(path, &cron_root);
        if !is_active && positive_match {
            eligible.push(entry);
        }
    }

    eligible.sort_by(|a, b| {
        a.created_at_ms
            .cmp(&b.created_at_ms)
            .then_with(|| a.path.cmp(&b.path))
    });
    let excess = eligible.len().saturating_sub(keep);
    let mut removed_paths = HashSet::new();
    let mut removed = 0_usize;

    for (idx, entry) in eligible.into_iter().enumerate() {
        if idx >= excess {
            continue;
        }
        let sandbox = SubagentSandbox {
            sandbox_id: String::new(),
            source_root: entry.source_root.clone(),
            sandbox_path: entry.path.clone(),
            used_git_worktree: entry.used_git_worktree,
        };
        if let Err(err) = cleanup_worktree_sandbox(&sandbox).await {
            tracing::warn!(
                key = err.key.as_key(),
                "completed cron worktree not removed"
            );
        } else {
            removed_paths.insert(entry.path);
            removed += 1;
        }
    }

    if !removed_paths.is_empty() {
        crate::off_worker::off_worker(storage, move |s| {
            let _guard =
                bistre_protocol::lock_or_recover(&CRON_WORKTREES_LOCK, "cron_worktrees_prune");
            let mut current = load_registered_cron_worktrees(s)?;
            current.retain(|e| !removed_paths.contains(&e.path));
            save_registered_cron_worktrees(s, &current)
        })
        .await?;
    }
    Ok(removed)
}
