//! Paginated snapshot storage garbage collection (`A-125`) and zero-TOCTOU bounded file reading (`A-124`).

use std::collections::HashSet;
use std::io::Read as _;
use std::path::Path;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use bistre_storage::StorageHandle;

use super::storage_files::{categorize_rel_path, is_protected_file, is_stale_update};
use crate::attachments::parse_node_attachments;

/// Bounded per-batch filesystem GC page size and total safety cap (`A-125`).
const GC_BATCH_SIZE: usize = 256;
const MAX_GC_FILES_VISITED: usize = 65_536;

/// Builds the live referenced-path set from a single consistent SQLite snapshot covering
/// `attachments`, `nodes`, `steering_queue`, and `background_tasks` (`A-125`).
fn collect_live_storage_ref_set(
    data_dir: &Path,
    storage: &StorageHandle,
) -> BistreResult<HashSet<String>> {
    let snap = storage.collect_live_storage_refs()?;
    let mut live = HashSet::new();
    for rel in snap.attachment_rel_paths {
        live.insert(rel.replace('\\', "/"));
    }
    for meta in &snap.node_meta_jsons {
        for att in parse_node_attachments(Some(meta.as_str())) {
            live.insert(att.blob_rel_path.replace('\\', "/"));
        }
    }
    for raw in &snap.steering_attachments_jsons {
        collect_steering_attachment_refs(raw, &mut live);
    }
    for raw_path in snap.background_overflow_paths {
        let p = Path::new(&raw_path);
        if let Ok(rel) = p.strip_prefix(data_dir) {
            live.insert(rel.to_string_lossy().replace('\\', "/"));
        } else {
            live.insert(raw_path.replace('\\', "/"));
        }
    }
    Ok(live)
}

fn collect_steering_attachment_refs(raw: &str, out: &mut HashSet<String>) {
    let Ok(val) = serde_json::from_str::<serde_json::Value>(raw) else {
        return;
    };
    let Some(items) = val.as_array() else {
        return;
    };
    for item in items {
        for key in ["blob_rel_path", "storage_rel_path", "local_path"] {
            if let Some(p) = item.get(key).and_then(serde_json::Value::as_str)
                && !p.trim().is_empty()
            {
                out.insert(p.trim().replace('\\', "/"));
            }
        }
    }
}

fn collect_gc_candidates_paginated(
    data_dir: &Path,
    live_refs: &HashSet<String>,
) -> Vec<(String, u64)> {
    let mut stack: Vec<(std::path::PathBuf, u8)> = vec![(data_dir.to_path_buf(), 0)];
    let mut visited = 0_usize;
    let mut doomed = Vec::new();
    while let Some((dir, depth)) = stack.pop() {
        if depth > 4 || visited >= MAX_GC_FILES_VISITED {
            continue;
        }
        let Ok(read_dir) = std::fs::read_dir(&dir) else {
            continue;
        };
        for item in read_dir.flatten() {
            if visited >= MAX_GC_FILES_VISITED {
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
            let Ok(rel) = path.strip_prefix(data_dir) else {
                continue;
            };
            let rel_str = rel.to_string_lossy().replace('\\', "/");
            if is_protected_file(&rel_str) || live_refs.contains(&rel_str) {
                continue;
            }
            let is_temp = rel_str.contains("/.tmp-")
                || Path::new(&rel_str).extension().is_some_and(|ext| {
                    ext.eq_ignore_ascii_case("tmp") || ext.eq_ignore_ascii_case("partial")
                });
            if categorize_rel_path(&rel_str) == "attachments"
                || is_temp
                || is_stale_update(&rel_str)
            {
                doomed.push((rel_str, meta.len()));
            }
        }
    }
    doomed
}

/// Removes unreferenced attachment blobs and stale temporary/staged files across paginated
/// batches without halting at `MAX_LISTED_FILES` or deleting SQLite/steering references (`A-125`).
pub(crate) fn clean_unused_storage_files(
    data_dir: &Path,
    storage: &StorageHandle,
) -> BistreResult<u64> {
    let live_refs = collect_live_storage_ref_set(data_dir, storage)?;
    let doomed = collect_gc_candidates_paginated(data_dir, &live_refs);
    let mut freed = 0_u64;
    for batch in doomed.chunks(GC_BATCH_SIZE) {
        for (rel_path, size_bytes) in batch {
            if bistre_crypto::fs_confinement::unlink_confined_file(data_dir, Path::new(rel_path))
                .is_ok()
            {
                freed = freed.saturating_add(*size_bytes);
            }
        }
    }
    storage.reclaim_storage()?;
    Ok(freed)
}

fn invalid_file_err(code: &'static str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, code)
}

fn read_file_err() -> BistreError {
    BistreError::with_detail(DiagnosticKey::InternalError, "attachment_read")
}

/// Opens `path` once, verifies it is a non-symlink regular file `<= max_bytes` on the live
/// descriptor, and returns `(File, byte_len)` (`A-124`, zero TOCTOU).
pub(crate) fn open_regular_bounded_file(
    path: &Path,
    max_bytes: u64,
) -> BistreResult<(std::fs::File, u64)> {
    let file =
        bistre_crypto::fs_confinement::open_file_nofollow(path, false).map_err(|err| match err
            .kind()
        {
            std::io::ErrorKind::NotFound => {
                BistreError::with_detail(DiagnosticKey::StorageNotFound, "attachment_missing")
            }
            std::io::ErrorKind::PermissionDenied => invalid_file_err("attachment_not_file"),
            _ => read_file_err(),
        })?;
    let meta = file.metadata().map_err(|_| read_file_err())?;
    if !meta.is_file() {
        return Err(invalid_file_err("attachment_not_file"));
    }
    if meta.len() > max_bytes {
        return Err(invalid_file_err("attachment_too_large"));
    }
    Ok((file, meta.len()))
}

/// Opens `path` once, validates file type/size on the live descriptor, and streams at most
/// `max_bytes` into memory using a fixed 64 KiB buffer (`A-124`, zero TOCTOU).
pub(crate) fn read_file_bounded_once(path: &Path, max_bytes: u64) -> BistreResult<Vec<u8>> {
    let (file, len) = open_regular_bounded_file(path, max_bytes)?;
    let cap_hint = usize::try_from(len.min(64 * 1024)).unwrap_or(64 * 1024);
    let mut out = Vec::with_capacity(cap_hint);
    let mut buf = vec![0_u8; 64 * 1024];
    let mut limited = file.take(max_bytes.saturating_add(1));
    loop {
        let n = limited.read(&mut buf).map_err(|_| read_file_err())?;
        if n == 0 {
            break;
        }
        out.extend_from_slice(buf.get(..n).unwrap_or(&[]));
        if u64::try_from(out.len()).unwrap_or(u64::MAX) > max_bytes {
            return Err(invalid_file_err("attachment_too_large"));
        }
    }
    Ok(out)
}
