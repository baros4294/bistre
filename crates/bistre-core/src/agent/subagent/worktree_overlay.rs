//! Filtered Git-dirty overlay and non-Git fallback copy for isolated subagent worktrees
//! (`A-028`, `A-078`).

use std::path::{Component, Path, PathBuf};

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

use super::worktree::{GIT_WORKTREE_TIMEOUT, git_cmd};
use crate::process_util::run_bounded;
use crate::tools::secret_paths::is_forbidden_secret_path;

/// Maximum bytes copied during dirty overlay (`64 MiB`).
pub(super) const MAX_OVERLAY_BYTES: u64 = 64 * 1024 * 1024;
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

#[derive(Debug, Default, PartialEq, Eq)]
pub(super) struct GitDirtyPaths {
    pub(super) copy: Vec<PathBuf>,
    pub(super) remove: Vec<PathBuf>,
}

pub(super) async fn collect_git_dirty_paths(
    source_root: &Path,
    git_exe: &Path,
) -> Option<GitDirtyPaths> {
    let mut cmd = git_cmd(git_exe, source_root);
    cmd.args(["status", "--porcelain=v1", "-z", "--untracked-files=all"]);
    match run_bounded(cmd, GIT_WORKTREE_TIMEOUT).await {
        Ok(out) if out.status.success() => Some(parse_git_status_porcelain_z(&out.stdout)),
        Ok(out) => {
            tracing::debug!(code = ?out.status.code(), "git status non-zero; falling back");
            None
        }
        Err(err) => {
            tracing::debug!(key = err.key.as_key(), "git status failed; falling back");
            None
        }
    }
}

pub(super) fn parse_git_status_porcelain_z(stdout: &[u8]) -> GitDirtyPaths {
    let mut dirty = GitDirtyPaths::default();
    let mut tokens = stdout.split(|&b| b == 0);
    while let Some(entry) = tokens.next() {
        let [x, y, b' ', rest @ ..] = entry else {
            continue;
        };
        if rest.is_empty() {
            continue;
        }
        let is_rename = *x == b'R' || *y == b'R';
        let is_copy = *x == b'C' || *y == b'C';
        let orig_token = if is_rename || is_copy {
            tokens.next()
        } else {
            None
        };
        if let Ok(rel) = std::str::from_utf8(rest) {
            if *y == b'D' || (*x == b'D' && *y == b' ') {
                dirty.remove.push(PathBuf::from(rel));
            } else {
                dirty.copy.push(PathBuf::from(rel));
            }
        }
        if is_rename
            && let Some(orig) = orig_token
            && let Ok(old_rel) = std::str::from_utf8(orig)
        {
            dirty.remove.push(PathBuf::from(old_rel));
        }
    }
    dirty
}

fn is_allowed_overlay_rel_path(rel: &Path) -> bool {
    let mut normal_count = 0_usize;
    for comp in rel.components() {
        match comp {
            Component::Normal(part) => {
                normal_count = normal_count.saturating_add(1);
                if PRUNED_OVERLAY_DIRS.contains(&part.to_string_lossy().as_ref()) {
                    return false;
                }
            }
            Component::CurDir => {}
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => return false,
        }
    }
    normal_count > 0
        && normal_count.saturating_sub(1) <= usize::from(MAX_OVERLAY_DEPTH)
        && !is_forbidden_secret_path(&rel.to_string_lossy().replace('\\', "/"))
}

fn has_symlink_ancestor(root: &Path, rel: &Path) -> bool {
    let mut cur = root.to_path_buf();
    let Some(parent) = rel.parent() else {
        return false;
    };
    parent.components().any(|comp| match comp {
        Component::Normal(part) => {
            cur.push(part);
            std::fs::symlink_metadata(&cur).is_ok_and(|m| m.is_symlink())
        }
        _ => false,
    })
}

fn copy_regular_file(
    from: &Path,
    to: &Path,
    file_len: u64,
    copied_bytes: &mut u64,
    skip_if_same: bool,
) -> BistreResult<()> {
    if copied_bytes.saturating_add(file_len) > MAX_OVERLAY_BYTES {
        return Ok(());
    }
    let Ok(bytes) = std::fs::read(from) else {
        return Ok(());
    };
    if skip_if_same && std::fs::read(to).is_ok_and(|existing| existing == bytes) {
        return Ok(());
    }
    if let Some(parent) = to.parent() {
        bistre_protocol::ensure_private_dir(parent)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "overlay_mkdir"))?;
    }
    bistre_protocol::atomic_write_bytes_private(to, &bytes)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "overlay_copy"))?;
    *copied_bytes = copied_bytes.saturating_add(file_len);
    Ok(())
}

pub(super) fn overlay_git_dirty_paths(
    src: &Path,
    dst: &Path,
    dirty: &GitDirtyPaths,
    copied_bytes: &mut u64,
) -> BistreResult<()> {
    for rel in &dirty.remove {
        if !is_allowed_overlay_rel_path(rel) {
            continue;
        }
        let missing = matches!(
            std::fs::symlink_metadata(src.join(rel)),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound
        );
        let to = dst.join(rel);
        if missing
            && let Ok(meta) = std::fs::symlink_metadata(&to)
            && !meta.is_dir()
            && let Err(err) = std::fs::remove_file(&to)
            && err.kind() != std::io::ErrorKind::NotFound
        {
            tracing::debug!(error = %err, path = %to.display(), "overlay remove skipped");
        }
    }
    for rel in &dirty.copy {
        if *copied_bytes >= MAX_OVERLAY_BYTES {
            break;
        }
        if !is_allowed_overlay_rel_path(rel) || has_symlink_ancestor(src, rel) {
            continue;
        }
        let from = src.join(rel);
        if let Ok(meta) = std::fs::symlink_metadata(&from)
            && !meta.is_symlink()
            && meta.is_file()
        {
            copy_regular_file(&from, &dst.join(rel), meta.len(), copied_bytes, false)?;
        }
    }
    Ok(())
}

pub(super) fn overlay_dirty_tree(
    src: &Path,
    dst: &Path,
    root: &Path,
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
        if PRUNED_OVERLAY_DIRS.contains(&name.to_string_lossy().as_ref()) {
            continue;
        }
        let from = entry.path();
        let rel = from.strip_prefix(root).unwrap_or(&from);
        if is_forbidden_secret_path(&rel.to_string_lossy().replace('\\', "/")) {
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
            overlay_dirty_tree(&from, &to, root, copied_bytes, depth.saturating_add(1))?;
        } else if meta.is_file() {
            copy_regular_file(&from, &to, meta.len(), copied_bytes, true)?;
        }
    }
    Ok(())
}
