//! Desktop-only handle-confined workspace file I/O helpers (`cap_std::fs::Dir`).

use std::io::{self, Write as _};
use std::path::{Component, Path, PathBuf};
use std::time::Duration;

use bistre_crypto::fs_confinement::{
    ConfinedOpen, file_link_count, is_path_reparse_or_symlink, normalize_windows_verbatim,
    open_confined, random_hex,
};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use cap_std::fs::Dir;

use super::{is_forbidden_secret_path, read_open_file_bounded};
use crate::tool_spill::{err_internal, err_invalid, err_not_found};

/// Maps a low-level confinement `io::Error` into a typed `BistreError`.
pub(crate) fn map_confined_io_err(err: &io::Error, not_found_detail: &'static str) -> BistreError {
    use io::ErrorKind::{InvalidData, InvalidInput, PermissionDenied};
    match err.kind() {
        PermissionDenied => crate::tool_spill::err_tier("tier3_symlink_or_hardlink_blocked"),
        InvalidData => err_invalid("file_too_large"),
        InvalidInput => err_invalid("not_a_file"),
        _ => err_not_found(not_found_detail),
    }
}

/// Opens a regular, non-symlink, single-link workspace file strictly inside `workspace_root`,
/// verifying BOTH logical `rel_path` and handle-resolved target path against
/// [`is_forbidden_secret_path`], and returns the opened `File`.
pub fn open_workspace_file_confined(
    workspace_root: &Path,
    rel_path: &str,
    not_found_detail: &'static str,
) -> BistreResult<std::fs::File> {
    let trimmed = rel_path.trim();
    if is_forbidden_secret_path(trimmed) {
        return Err(crate::tool_spill::err_tier("tier3_secret_path_blocked"));
    }
    let (file, verified_rel) =
        open_confined(workspace_root, Path::new(trimmed), ConfinedOpen::Read)
            .map_err(|err| map_confined_io_err(&err, not_found_detail))?;
    let verified_str = verified_rel.to_string_lossy().replace('\\', "/");
    if is_forbidden_secret_path(&verified_str) {
        return Err(crate::tool_spill::err_tier("tier3_secret_path_blocked"));
    }
    let meta = file
        .metadata()
        .map_err(|_| err_not_found(not_found_detail))?;
    if !meta.is_file() {
        return Err(err_invalid("not_a_file"));
    }
    let links =
        file_link_count(&file).map_err(|err| map_confined_io_err(&err, not_found_detail))?;
    if links > 1 {
        return Err(crate::tool_spill::err_tier("tier3_hardlink_blocked"));
    }
    Ok(file)
}

/// Reads a confined, non-symlink, single-link workspace file up to `max_bytes`.
pub fn read_workspace_file_confined(
    workspace_root: &Path,
    rel_path: &str,
    max_bytes: u64,
    not_found_detail: &'static str,
) -> BistreResult<Vec<u8>> {
    let file = open_workspace_file_confined(workspace_root, rel_path, not_found_detail)?;
    read_open_file_bounded(file, max_bytes)
        .map_err(|err| map_confined_io_err(&err, not_found_detail))
}

/// Verifies that no existing component along `rel_path` inside `workspace_root` is a symlink or
/// Windows reparse point/junction, returning the normalized canonical workspace root.
pub(crate) fn verify_no_reparse_ancestors(
    workspace_root: &Path,
    rel_path: &str,
) -> BistreResult<PathBuf> {
    let trimmed = rel_path.trim();
    if is_forbidden_secret_path(trimmed) {
        return Err(crate::tool_spill::err_tier("tier3_secret_path_blocked"));
    }
    let canon_root = normalize_windows_verbatim(
        std::fs::canonicalize(workspace_root).map_err(|_| err_not_found("workspace_open"))?,
    );
    let mut cur = canon_root.clone();
    for comp in Path::new(trimmed).components() {
        match comp {
            Component::Normal(seg) => {
                cur.push(seg);
                match is_path_reparse_or_symlink(&cur) {
                    Ok(true) => {
                        return Err(crate::tool_spill::err_tier("tier3_symlink_escape_blocked"));
                    }
                    Ok(false) => {}
                    Err(err) if err.kind() == io::ErrorKind::NotFound => break,
                    Err(_) => return Err(err_internal("write_target_check")),
                }
            }
            Component::CurDir => {}
            _ => return Err(crate::tool_spill::err_tier("tier3_secret_path_blocked")),
        }
    }
    Ok(canon_root)
}

/// Verifies that no existing ancestor of `rel_path` inside `workspace_root` is a symlink/junction,
/// and if the target file already exists it is not a symlink, not secret, and has `nlink <= 1`.
pub fn verify_workspace_target_writable(workspace_root: &Path, rel_path: &str) -> BistreResult<()> {
    let trimmed = rel_path.trim();
    let _canon = verify_no_reparse_ancestors(workspace_root, trimmed)?;
    match open_workspace_file_confined(workspace_root, trimmed, "target_missing") {
        Ok(_) => Ok(()),
        Err(err) if err.key == DiagnosticKey::StorageNotFound => Ok(()),
        Err(err) => Err(err),
    }
}

/// Atomic CSPRNG `O_EXCL` temp-file write + rename inside `workspace_root`.
pub(crate) fn atomic_write_in_workspace(
    workspace_root: &Path,
    dir: &Dir,
    rel_path: &str,
    bytes: &[u8],
) -> BistreResult<()> {
    verify_workspace_target_writable(workspace_root, rel_path)?;
    let target = Path::new(rel_path);
    let parent = target.parent().unwrap_or_else(|| Path::new(""));
    let file_name = target
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or_else(|| BistreError::new(DiagnosticKey::InvalidInput))?;
    let rand_hex = random_hex(16).map_err(|_| err_internal("temp_rng"))?;
    let tmp_name = format!(".{file_name}.{rand_hex}.tmp");
    let tmp_rel = if parent.as_os_str().is_empty() {
        PathBuf::from(tmp_name)
    } else {
        parent.join(tmp_name)
    };

    let (mut tmp, _) = open_confined(
        workspace_root,
        &tmp_rel,
        ConfinedOpen::CreateNew { private: false },
    )
    .map_err(|_| err_internal("temp_create"))?;
    if tmp.write_all(bytes).and_then(|()| tmp.sync_all()).is_err() {
        drop(tmp);
        if dir.remove_file(&tmp_rel).is_err() {
            tracing::debug!("atomic edit temp file cleanup skipped after write error");
        }
        return Err(err_internal("temp_write"));
    }
    drop(tmp);

    for attempt in 0..3_u64 {
        match dir.rename(&tmp_rel, dir, target) {
            Ok(()) => return Ok(()),
            Err(_) if attempt < 2 => {
                #[expect(
                    clippy::disallowed_methods,
                    reason = "bounded Windows sharing-violation retry (at most 75 ms in total) inside a synchronous file write"
                )]
                std::thread::sleep(Duration::from_millis(25 * (attempt + 1)));
            }
            Err(_) => {
                if dir.remove_file(&tmp_rel).is_err() {
                    tracing::debug!("atomic edit temp file was already gone");
                }
                return Err(err_internal("atomic_rename_failed"));
            }
        }
    }
    Ok(())
}

/// Ensures `to` does not exist inside `dir` (without following symlinks).
pub(crate) fn ensure_target_absent(dir: &Dir, to: &str) -> BistreResult<()> {
    match dir.symlink_metadata(to) {
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(()),
        Ok(_) => Err(err_invalid("move_target_exists")),
        Err(_) => Err(err_internal("move_target")),
    }
}

/// Atomically renames `from` to `to` without overwrite inside `dir`, rolling back any
/// newly created empty parent directory on failure.
pub fn rename_with_rollback(dir: &Dir, from: &str, to: &str) -> BistreResult<()> {
    let parent = Path::new(to).parent().filter(|p| !p.as_os_str().is_empty());
    let created_parent = match parent {
        Some(p) => match dir.symlink_metadata(p) {
            Ok(_) => false,
            Err(err) if err.kind() == io::ErrorKind::NotFound => {
                dir.create_dir_all(p).map_err(|create_err| {
                    if create_err.kind() == io::ErrorKind::PermissionDenied {
                        map_confined_io_err(&create_err, "parent_create")
                    } else {
                        err_internal("parent_create")
                    }
                })?;
                true
            }
            Err(err) if err.kind() == io::ErrorKind::PermissionDenied => {
                return Err(map_confined_io_err(&err, "parent_create"));
            }
            Err(_) => return Err(err_internal("parent_create")),
        },
        None => false,
    };
    let Err(err) =
        bistre_crypto::fs_confinement::rename_noreplace_in_dir(dir, Path::new(from), Path::new(to))
    else {
        return Ok(());
    };
    if created_parent
        && let Some(p) = parent
        && dir.remove_dir(p).is_err()
    {
        tracing::debug!("move rollback left non-empty parent directory");
    }
    if err.kind() == io::ErrorKind::AlreadyExists {
        Err(err_invalid("move_target_exists"))
    } else if err.kind() == io::ErrorKind::PermissionDenied {
        Err(map_confined_io_err(&err, "move_failed"))
    } else {
        Err(err_internal("move_failed"))
    }
}
