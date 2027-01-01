//! Data-directory Storage & File Manager plus safe Export/Import for chats and settings.
//!
//! Invariants:
//! - Every path stays strictly inside `data_dir` (zero path traversal, zero UNC paths).
//! - Live SQLite files (`bistre.db*`) and vault key material (`vault*`) are marked non-deletable.
//! - Imported settings pass through fail-closed sanitization (never smuggling workspace/shell/MCP
//!   or UNC paths from untrusted exports).

use std::path::Path;
use std::time::UNIX_EPOCH;

use bistre_protocol::{BistreResult, StorageFileCategory, StorageFileEntry};

#[cfg(test)]
pub(crate) use super::chat_archive::export_all_threads_json;
pub(crate) use super::chat_archive::{MAX_IMPORT_JSON_BYTES, import_threads_json};
pub(crate) use super::storage_gc::clean_unused_storage_files;
pub(crate) use crate::settings_bundle::{
    export_settings_json, import_settings_json, reset_user_settings,
};
use crate::{internal_err, invalid_input};
use bistre_platform::net::is_windows_unc_path;

/// Maximum files listed in the Storage File Manager to keep UI snappy.
const MAX_LISTED_FILES: usize = 512;

fn is_vault_or_db_file(lower: &str) -> bool {
    let rel = lower.strip_prefix('.').unwrap_or(lower);
    let name = Path::new(lower)
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or(lower);
    let stem = name.strip_prefix('.').unwrap_or(name);
    rel.starts_with("bistre.sqlite")
        || rel.starts_with("bistre.db")
        || stem.starts_with("vault")
        || stem.starts_with("bistre_vault")
}

pub(super) fn has_ext_ci(path: &str, ext: &str) -> bool {
    Path::new(path)
        .extension()
        .is_some_and(|e| e.eq_ignore_ascii_case(ext))
}

pub(super) fn is_protected_file(rel_path: &str) -> bool {
    let lower = rel_path.to_ascii_lowercase();
    is_vault_or_db_file(&lower) || has_ext_ci(&lower, "lock")
}

pub(super) fn categorize_rel_path(rel_path: &str) -> StorageFileCategory {
    let lower = rel_path.to_ascii_lowercase();
    if is_vault_or_db_file(&lower) {
        StorageFileCategory::Database
    } else if lower.starts_with("attachments/") {
        StorageFileCategory::Attachments
    } else if lower.starts_with("media/") {
        StorageFileCategory::Media
    } else if lower.starts_with("updates/") || lower.starts_with("ota") {
        StorageFileCategory::Updates
    } else if lower.contains("cache") || lower.starts_with("tmp") || has_ext_ci(&lower, "tmp") {
        StorageFileCategory::Cache
    } else {
        StorageFileCategory::Other
    }
}

pub(super) fn walk_confined_files(
    root: &Path,
    max_depth: u8,
    max_files: usize,
    mut on_file: impl FnMut(String, &std::fs::Metadata),
) {
    let mut stack = vec![(root.to_path_buf(), 0_u8)];
    let mut visited = 0_usize;
    while let Some((dir, depth)) = stack.pop() {
        if depth > max_depth || visited >= max_files {
            continue;
        }
        let Ok(read_dir) = std::fs::read_dir(&dir) else {
            continue;
        };
        for item in read_dir.flatten() {
            if visited >= max_files {
                break;
            }
            let path = item.path();
            if bistre_crypto::fs_confinement::is_path_reparse_or_symlink(&path).unwrap_or(true) {
                continue;
            }
            let Ok(meta) = std::fs::symlink_metadata(&path) else {
                continue;
            };
            if meta.is_dir() {
                stack.push((path, depth + 1));
                continue;
            }
            if !meta.is_file() {
                continue;
            }
            visited += 1;
            let Ok(rel) = path.strip_prefix(root) else {
                continue;
            };
            on_file(rel.to_string_lossy().replace('\\', "/"), &meta);
        }
    }
}

/// Walks `data_dir` (bounded depth <= 3, <= 512 entries) and returns file entries sorted by size desc.
pub(crate) fn list_storage_files(data_dir: &Path) -> Vec<StorageFileEntry> {
    let mut entries = Vec::new();
    walk_confined_files(data_dir, 3, MAX_LISTED_FILES, |rel_str, meta| {
        let modified_ms = meta
            .modified()
            .and_then(|t| t.duration_since(UNIX_EPOCH).map_err(std::io::Error::other))
            .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX));
        entries.push(StorageFileEntry {
            category: categorize_rel_path(&rel_str),
            deletable: !is_protected_file(&rel_str),
            rel_path: rel_str,
            size_bytes: meta.len(),
            modified_ms,
        });
    });
    bistre_protocol::sort_by_thin(&mut entries, &mut |a, b| {
        b.size_bytes
            .cmp(&a.size_bytes)
            .then_with(|| a.rel_path.cmp(&b.rel_path))
    });
    entries
}

/// Deletes a single non-protected file strictly inside `data_dir`.
pub(crate) fn delete_storage_file(data_dir: &Path, rel_path: &str) -> BistreResult<bool> {
    let protected = || invalid_input("storage_file_protected");
    let raw = rel_path.trim().replace('\\', "/");
    if raw.is_empty() || raw.starts_with('/') || raw.contains(':') || is_windows_unc_path(&raw) {
        return Err(protected());
    }
    let parts = Path::new(&raw)
        .components()
        .map(|c| match c {
            std::path::Component::Normal(seg) => seg.to_str().filter(|s| !s.is_empty()),
            _ => None,
        })
        .collect::<Option<Vec<_>>>()
        .ok_or_else(protected)?;
    let clean = parts.join("/");
    if clean.is_empty() || is_protected_file(&clean) {
        return Err(protected());
    }
    match bistre_crypto::fs_confinement::unlink_confined_file(data_dir, Path::new(&clean)) {
        Ok(()) => Ok(true),
        Err(e)
            if matches!(
                e.kind(),
                std::io::ErrorKind::NotFound | std::io::ErrorKind::InvalidInput
            ) =>
        {
            Ok(false)
        }
        Err(e) if e.kind() == std::io::ErrorKind::PermissionDenied => Err(protected()),
        Err(_) => Err(internal_err("storage_delete_file")),
    }
}

/// An update slot (`ota_staging/<version>/`) is stale only once that version is no
/// longer newer than the running one; a staged, newer update is kept for install.
#[cfg(feature = "desktop-host")]
pub(super) fn is_stale_update(rel_path: &str) -> bool {
    let mut parts = rel_path.split('/');
    match (parts.next(), parts.next(), parts.next()) {
        (Some("ota_staging"), Some(version), Some(_)) => {
            !crate::ota::is_semver_newer(version, crate::CORE_VERSION)
        }
        _ => false,
    }
}

#[cfg(not(feature = "desktop-host"))]
pub(super) fn is_stale_update(_rel_path: &str) -> bool {
    false
}

#[cfg(test)]
#[path = "storage_files_tests.rs"]
mod tests;
