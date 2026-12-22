//! Bounded dirty-workspace overlay copy for isolated subagent worktrees (`A-028`, `A-078`).

use std::collections::HashSet;
use std::path::{Path, PathBuf};

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

use crate::process_util::run_bounded;
use crate::tools::secret_paths::is_forbidden_secret_path;

use super::worktree::{GIT_WORKTREE_TIMEOUT, git_cmd};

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

pub(super) async fn collect_git_ignored(source_root: &Path, git_exe: &Path) -> HashSet<PathBuf> {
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

pub(super) fn overlay_dirty_tree(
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
