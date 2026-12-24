//! Filtered Git-dirty overlay and non-Git fallback copy for isolated subagent worktrees.

use std::path::{Component, Path, PathBuf};

use bistre_protocol::BistreResult;

use super::worktree::{GIT_WORKTREE_TIMEOUT, git_cmd, wt_err};
use crate::{process_util::run_bounded, tools::secret_paths::is_forbidden_secret_path};

/// Maximum bytes copied during dirty overlay (`64 MiB`).
pub(super) const MAX_OVERLAY_BYTES: u64 = 64 * 1024 * 1024;
/// Maximum directory depth walked during dirty overlay.
const MAX_OVERLAY_DEPTH: u8 = 12;
/// Directories pruned BEFORE descending during overlay copy.
const PRUNED_OVERLAY_DIRS: &str =
    ".git .ssh .aws .kube .docker target build node_modules .dart_tool .bistre-dev";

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
        other => {
            tracing::debug!(?other, "git status unavailable; falling back to tree walk");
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
        let orig_token = (is_rename || *x == b'C' || *y == b'C')
            .then(|| tokens.next())
            .flatten();
        if let Ok(rel) = std::str::from_utf8(rest) {
            let target = if *y == b'D' || (*x == b'D' && *y == b' ') {
                &mut dirty.remove
            } else {
                &mut dirty.copy
            };
            target.push(PathBuf::from(rel));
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

fn is_pruned_dir(name: &std::ffi::OsStr) -> bool {
    PRUNED_OVERLAY_DIRS
        .split_ascii_whitespace()
        .any(|d| d == name.to_string_lossy().as_ref())
}

fn is_allowed_overlay_path(src_root: Option<&Path>, rel: &Path) -> bool {
    let mut normal_count = 0_usize;
    let mut cur = src_root.map(Path::to_path_buf);
    for comp in rel.components() {
        match comp {
            Component::Normal(part) => {
                normal_count = normal_count.saturating_add(1);
                if is_pruned_dir(part) {
                    return false;
                }
                if let Some(path) = cur.as_mut() {
                    path.push(part);
                    if std::fs::symlink_metadata(path).is_ok_and(|m| m.is_symlink()) {
                        return false;
                    }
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
        bistre_protocol::ensure_private_dir(parent).map_err(|_| wt_err("overlay_mkdir"))?;
    }
    bistre_protocol::atomic_write_bytes_private(to, &bytes).map_err(|_| wt_err("overlay_copy"))?;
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
        if !is_allowed_overlay_path(None, rel) {
            continue;
        }
        let to = dst.join(rel);
        if matches!(std::fs::symlink_metadata(src.join(rel)), Err(e) if e.kind() == std::io::ErrorKind::NotFound)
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
        if !is_allowed_overlay_path(Some(src), rel) {
            continue;
        }
        let from = src.join(rel);
        if let Ok(meta) = std::fs::symlink_metadata(&from)
            && meta.is_file()
        {
            copy_regular_file(&from, &dst.join(rel), meta.len(), copied_bytes, false)?;
        }
    }
    Ok(())
}

fn walk_filtered_tree<F>(dir: &Path, root: &Path, depth: u8, on_file: &mut F) -> BistreResult<()>
where
    F: FnMut(&Path, &Path, u64) -> BistreResult<bool>,
{
    if depth > MAX_OVERLAY_DEPTH {
        return Ok(());
    }
    let Ok(entries) = std::fs::read_dir(dir) else {
        return Ok(());
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        if is_pruned_dir(&name) {
            continue;
        }
        let path = entry.path();
        let rel = path.strip_prefix(root).unwrap_or(&path);
        if is_forbidden_secret_path(&rel.to_string_lossy().replace('\\', "/")) {
            continue;
        }
        let Ok(meta) = std::fs::symlink_metadata(&path) else {
            continue;
        };
        if meta.is_symlink() {
            continue;
        }
        if meta.is_dir() {
            walk_filtered_tree(&path, root, depth.saturating_add(1), on_file)?;
        } else if meta.is_file() && !on_file(&path, rel, meta.len())? {
            break;
        }
    }
    Ok(())
}

pub(crate) fn overlay_dirty_tree(
    src: &Path,
    dst: &Path,
    root: &Path,
    copied_bytes: &mut u64,
    depth: u8,
) -> BistreResult<()> {
    if depth > MAX_OVERLAY_DEPTH || *copied_bytes >= MAX_OVERLAY_BYTES {
        return Ok(());
    }
    bistre_protocol::ensure_private_dir(dst).map_err(|_| wt_err("overlay_mkdir"))?;
    walk_filtered_tree(src, root, depth, &mut |from, rel, len| {
        if *copied_bytes >= MAX_OVERLAY_BYTES {
            return Ok(false);
        }
        let to = dst.join(
            rel.strip_prefix(src.strip_prefix(root).unwrap_or(Path::new("")))
                .unwrap_or(rel),
        );
        copy_regular_file(from, &to, len, copied_bytes, true)?;
        Ok(true)
    })
}

fn format_copy_file_diff(rel: &str, old: Option<&[u8]>, new: &[u8]) -> String {
    let mut out = format!("--- a/{rel}\n+++ b/{rel}\n");
    for (prefix, bytes) in old
        .into_iter()
        .map(|b| ('-', b))
        .chain(std::iter::once(('+', new)))
    {
        for line in String::from_utf8_lossy(bytes).lines() {
            out.push(prefix);
            out.push_str(line);
            out.push('\n');
        }
    }
    out
}

/// Computes changed files and unified diff for a non-Git fallback copy worktree, optionally
/// applying changes atomically back to `source_root`.
pub(super) fn diff_or_apply_copy_worktree_sync(
    source_root: &Path,
    worktree_root: &Path,
    apply_patch: bool,
) -> BistreResult<(String, Vec<String>)> {
    let mut changed = Vec::new();
    walk_filtered_tree(worktree_root, worktree_root, 0, &mut |path, rel, _| {
        if let Ok(wt_bytes) = std::fs::read(path) {
            let src_bytes = match std::fs::read(source_root.join(rel)) {
                Ok(bytes) => Some(bytes),
                Err(_) => None,
            };
            if src_bytes.as_deref() != Some(wt_bytes.as_slice()) {
                changed.push((rel.to_path_buf(), wt_bytes, src_bytes));
            }
        }
        Ok(true)
    })?;
    changed.sort_by(|a, b| a.0.cmp(&b.0));
    let mut unified_diff = String::new();
    let mut files_changed = Vec::with_capacity(changed.len());
    for (rel, wt_bytes, src_bytes) in changed {
        let rel_str = rel.to_string_lossy().replace('\\', "/");
        unified_diff.push_str(&format_copy_file_diff(
            &rel_str,
            src_bytes.as_deref(),
            &wt_bytes,
        ));
        if apply_patch {
            let dest = source_root.join(&rel);
            if let Some(parent) = dest.parent() {
                bistre_protocol::ensure_private_dir(parent)
                    .map_err(|_| wt_err("copy_apply_dir"))?;
            }
            bistre_protocol::atomic_write_bytes_private(&dest, &wt_bytes)
                .map_err(|_| wt_err("copy_apply_write"))?;
        }
        files_changed.push(rel_str);
    }
    Ok((unified_diff, files_changed))
}
