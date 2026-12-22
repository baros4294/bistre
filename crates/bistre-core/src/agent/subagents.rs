//! Isolated background subagent sandboxes using `git worktree` with automatic copy-sandbox
//! fallback on non-git directories and Android, plus compact structured progress receipts
//! so parent runs stay uncluttered (Spec 04).

use std::path::{Path, PathBuf};

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use serde::{Deserialize, Serialize};
#[cfg(test)]
use uuid::Uuid;

use crate::process_util::{no_window_command, resolve_trusted_system_exe, run_bounded};

/// Upper bound for one `git worktree` call before the whole tree is killed.
const GIT_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(120);

/// Isolated workspace handle created for a background subagent run.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct SubagentSandbox {
    pub sandbox_id: String,
    pub source_root: String,
    pub sandbox_path: String,
    pub used_git_worktree: bool,
}

/// Prepares an isolated sandbox directory for a background subagent under `scratch_parent`:
/// - Uses `git worktree add --detach` when `source_root` is a valid Git repository and `git` is available.
/// - Falls back deterministically to a clean filtered directory copy on non-git folders or Android.
#[cfg(test)]
pub(crate) async fn prepare_worktree_sandbox(
    source_root: &Path,
    scratch_parent: &Path,
) -> BistreResult<SubagentSandbox> {
    let source_owned = source_root.to_path_buf();
    let scratch_owned = scratch_parent.to_path_buf();
    let is_git_repo = crate::off_worker::blocking(move || {
        if !std::fs::symlink_metadata(&source_owned).is_ok_and(|m| m.is_dir()) {
            return Err(BistreError::with_detail(
                DiagnosticKey::StorageNotFound,
                "workspace_root_missing",
            ));
        }
        std::fs::create_dir_all(&scratch_owned).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InternalError, "sandbox_parent_dir")
        })?;
        Ok(std::fs::symlink_metadata(source_owned.join(".git")).is_ok())
    })
    .await?;

    let sandbox_id = Uuid::now_v7().to_string();
    let target_dir = scratch_parent.join(format!("wt-{sandbox_id}"));
    if is_git_repo && let Some(git_exe) = resolve_trusted_system_exe("git") {
        let mut cmd = no_window_command(git_exe);
        cmd.arg("-C")
            .arg(source_root)
            .args(["worktree", "add", "--detach"])
            .arg(&target_dir)
            .arg("HEAD");
        if let Ok(out) = run_bounded(cmd, GIT_TIMEOUT).await
            && out.status.success()
            && std::fs::symlink_metadata(&target_dir).is_ok_and(|m| m.is_dir())
        {
            return Ok(SubagentSandbox {
                sandbox_id,
                source_root: source_root.display().to_string(),
                sandbox_path: target_dir.display().to_string(),
                used_git_worktree: true,
            });
        }
    }

    // Deterministic non-git / Android copy-sandbox fallback (skipping heavy VCS/build caches).
    let (src, dst) = (source_root.to_path_buf(), target_dir.clone());
    crate::off_worker::blocking(move || copy_dir_filtered(&src, &dst, 0)).await?;
    Ok(SubagentSandbox {
        sandbox_id,
        source_root: source_root.display().to_string(),
        sandbox_path: target_dir.display().to_string(),
        used_git_worktree: false,
    })
}

/// Cleans up a subagent sandbox cleanly (pruning `git worktree` registration if used).
pub(crate) async fn cleanup_worktree_sandbox(sandbox: &SubagentSandbox) -> BistreResult<()> {
    let target = PathBuf::from(&sandbox.sandbox_path);
    if sandbox.used_git_worktree
        && let Some(git_exe) = resolve_trusted_system_exe("git")
    {
        let mut cmd = no_window_command(git_exe);
        cmd.arg("-C")
            .arg(&sandbox.source_root)
            .args(["worktree", "remove", "--force"])
            .arg(&target);
        // A failed `worktree remove` is recovered below by deleting the directory, and git
        // prunes the stale registration on its next `worktree prune`.
        if let Ok(out) = run_bounded(cmd, GIT_TIMEOUT).await
            && !out.status.success()
        {
            tracing::debug!(code = ?out.status.code(), "git worktree remove failed; removing directory");
        }
    }
    crate::off_worker::blocking(move || {
        if std::fs::symlink_metadata(&target).is_ok() {
            std::fs::remove_dir_all(&target).map_err(|_| {
                BistreError::with_detail(DiagnosticKey::InternalError, "sandbox_cleanup")
            })?;
        }
        Ok(())
    })
    .await
}

pub(crate) fn copy_dir_filtered(src: &Path, dst: &Path, depth: u8) -> BistreResult<()> {
    if depth > 8 {
        return Ok(());
    }
    bistre_protocol::ensure_private_dir(dst)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "sandbox_mkdir"))?;
    let entries = std::fs::read_dir(src)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "sandbox_readdir"))?;

    for entry in entries.flatten() {
        let name = entry.file_name();
        let name_str = name.to_string_lossy();
        if matches!(
            name_str.as_ref(),
            ".git" | "target" | "build" | "node_modules" | ".dart_tool" | ".bistre-dev"
        ) {
            continue;
        }
        let Ok(meta) = std::fs::symlink_metadata(entry.path()) else {
            continue;
        };
        if meta.is_symlink() {
            continue;
        }
        let from = entry.path();
        let to = dst.join(&name);
        if meta.is_dir() {
            copy_dir_filtered(&from, &to, depth.saturating_add(1))?;
        } else if meta.is_file() {
            // Never copy secret files into scratch sandboxes.
            if crate::tools::is_forbidden_secret_path(&name_str) {
                continue;
            }
            std::fs::copy(&from, &to).map_err(|_| {
                BistreError::with_detail(DiagnosticKey::InternalError, "sandbox_copy")
            })?;
        }
    }
    Ok(())
}

/// Upper bound on a subagent summary returned to its parent run (`4 KiB`).
pub(crate) const MAX_SUBAGENT_SUMMARY_BYTES: usize = 4 * 1024;

/// Bounds a subagent summary to [`MAX_SUBAGENT_SUMMARY_BYTES`] on a UTF-8 char boundary so a
/// subagent can never flood its parent context window, while preserving any compact
/// `Solved & Locked` / `Dismissed / Working-as-Intended` ledger sections reported by the helper.
#[must_use]
pub(crate) fn cap_subagent_summary(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.len() <= MAX_SUBAGENT_SUMMARY_BYTES {
        return trimmed.to_owned();
    }
    let ledgers = crate::compaction::StageHandoffLedgers::parse_from_text(trimmed);
    let ledger_block = ledgers.render_markdown();
    let suffix = if ledger_block.is_empty() {
        "\n...[truncated]".to_owned()
    } else {
        let cap = MAX_SUBAGENT_SUMMARY_BYTES / 3;
        let bounded = if ledger_block.len() <= cap {
            ledger_block
        } else {
            let cut = ledger_block.floor_char_boundary(cap);
            ledger_block
                .get(..cut)
                .unwrap_or(&ledger_block)
                .trim_end()
                .to_owned()
        };
        format!("\n...[truncated]\n\n{bounded}")
    };
    let head_budget = MAX_SUBAGENT_SUMMARY_BYTES.saturating_sub(suffix.len());
    let cut = trimmed.floor_char_boundary(head_budget);
    let mut out = trimmed.get(..cut).unwrap_or(trimmed).trim_end().to_owned();
    out.push_str(&suffix);
    out
}

pub(crate) fn format_helper_results(
    tasks: &[String],
    results: Vec<BistreResult<String>>,
    cancelled: bool,
) -> (bool, String) {
    let mut text = String::new();
    let mut any_ok = false;
    for (index, (task, result)) in tasks.iter().zip(results).enumerate() {
        let title: String = task.chars().take(80).collect();
        let body = match result {
            Ok(summary) => {
                any_ok = true;
                cap_subagent_summary(&summary)
            }
            Err(err) => format!("Helper failed: {err}"),
        };
        let number = (index + 1).to_string();
        text.extend(["## Helper ", &number, ": ", &title, "\n", &body, "\n\n"]);
    }
    if cancelled {
        text.push_str("Stopped before every helper finished.\n");
    }
    (any_ok, text.trim_end().to_owned())
}

/// Runs every future concurrently and returns their outputs in input order.
pub(crate) async fn join_in_order<F: Future>(futures: impl Iterator<Item = F>) -> Vec<F::Output> {
    let mut set: Vec<std::pin::Pin<Box<F>>> = futures.map(Box::pin).collect();
    let mut done: Vec<Option<F::Output>> = (0..set.len()).map(|_| None).collect();
    std::future::poll_fn(|cx| {
        let mut pending = false;
        for (slot, fut) in done.iter_mut().zip(set.iter_mut()) {
            if slot.is_none() {
                match fut.as_mut().poll(cx) {
                    std::task::Poll::Ready(out) => *slot = Some(out),
                    std::task::Poll::Pending => pending = true,
                }
            }
        }
        if pending {
            std::task::Poll::Pending
        } else {
            std::task::Poll::Ready(())
        }
    })
    .await;
    done.into_iter().flatten().collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    #[test]
    fn subagent_summary_is_capped_on_utf8_boundary() {
        let short = "All checks green.";
        assert_eq!(cap_subagent_summary(short), short);

        let long = "é".repeat(3_000);
        let capped = cap_subagent_summary(&long);
        assert!(capped.ends_with("\n...[truncated]"));
        assert!(capped.len() <= MAX_SUBAGENT_SUMMARY_BYTES + "\n...[truncated]".len());

        let with_ledgers = format!(
            "{}\n\n## Solved & Locked\n- Preserve cap-std confinement\n\n## Dismissed / Working-as-Intended\n- Raw std::fs fallback (blocked by policy)",
            "detail line ".repeat(600)
        );
        let capped_ledgers = cap_subagent_summary(&with_ledgers);
        assert!(capped_ledgers.len() <= MAX_SUBAGENT_SUMMARY_BYTES);
        assert!(capped_ledgers.contains("Preserve cap-std confinement"));
        assert!(capped_ledgers.contains("Raw std::fs fallback (blocked by policy)"));
    }

    #[tokio::test]
    async fn copy_sandbox_fallback_isolates_workspace_and_skips_secrets() -> TestResult {
        let dir = tempdir()?;
        let src = dir.path().join("project");
        let scratch = dir.path().join("sandboxes");
        assert!(std::fs::create_dir_all(&src).is_ok());
        bistre_protocol::atomic_write_bytes(&src.join("main.rs"), b"fn main() {}\n")?;
        bistre_protocol::atomic_write_bytes(&src.join(".env"), b"SECRET=do-not-copy\n")?;

        let sb = prepare_worktree_sandbox(&src, &scratch).await?;
        assert!(!sb.used_git_worktree);

        let sb_root = PathBuf::from(&sb.sandbox_path);
        assert!(std::fs::symlink_metadata(sb_root.join("main.rs")).is_ok());
        assert!(std::fs::symlink_metadata(sb_root.join(".env")).is_err());

        assert!(cleanup_worktree_sandbox(&sb).await.is_ok());
        assert!(std::fs::symlink_metadata(&sb_root).is_err());
        Ok(())
    }
}
