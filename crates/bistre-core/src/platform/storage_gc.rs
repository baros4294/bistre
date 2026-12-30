//! Paginated snapshot storage garbage collection and zero-TOCTOU bounded file reading.

use bistre_protocol::ThinDeserialize;
use std::borrow::Cow;
use std::collections::HashSet;
use std::io::Read as _;
use std::path::Path;
use std::time::{Duration, SystemTime};

use bistre_protocol::{BistreResult, StorageFileCategory};
use bistre_storage::StorageHandle;
use serde_json::value::RawValue;

use super::storage_files::{
    categorize_rel_path, has_ext_ci, is_protected_file, is_stale_update, walk_confined_files,
};
use crate::attachments::parse_node_attachments;
use crate::tool_spill::{err_internal, err_invalid, err_not_found};

/// Bounded per-batch filesystem GC page size and total safety cap.
const GC_BATCH_SIZE: usize = 256;
const MAX_GC_FILES_VISITED: usize = 65_536;
/// Minimum modification-time age before unreferenced attachments or temp/partial files are
/// eligible for garbage collection.
pub(crate) const GC_MTIME_GRACE_WINDOW: Duration = Duration::from_mins(10);

/// Builds the live referenced-path set from a single consistent SQLite snapshot covering
/// `attachments`, `nodes`, `steering_queue`, and `background_tasks`.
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

#[derive(ThinDeserialize)]
struct SteeringAttachmentRefWire<'a> {
    #[thin_serde(default, borrow, rename = "blob_rel_path")]
    blob_rel: Option<&'a RawValue>,
    #[thin_serde(default, borrow, rename = "storage_rel_path")]
    storage_rel: Option<&'a RawValue>,
    #[thin_serde(default, borrow, rename = "local_path")]
    local: Option<&'a RawValue>,
}

#[derive(ThinDeserialize)]
struct SteeringAttachmentsObjectWire<'a> {
    #[thin_serde(default, borrow)]
    attachments: Option<&'a RawValue>,
}

fn raw_str<'a>(raw: Option<&'a RawValue>) -> Option<Cow<'a, str>> {
    let s = raw?.get();
    match serde_json::from_str::<&'a str>(s) {
        Ok(borrowed) => Some(Cow::Borrowed(borrowed)),
        Err(_) if s.starts_with('"') => match serde_json::from_str::<String>(s) {
            Ok(owned) => Some(Cow::Owned(owned)),
            Err(_) => None,
        },
        Err(_) => None,
    }
}

fn collect_steering_attachment_refs(raw: &str, out: &mut HashSet<String>) {
    let trimmed = raw.trim_start();
    let items: Vec<&RawValue> = if trimmed.starts_with('[') {
        let Ok(list) = serde_json::from_str(trimmed) else {
            return;
        };
        list
    } else if trimmed.starts_with('{') {
        let Ok(obj) = serde_json::from_str::<SteeringAttachmentsObjectWire<'_>>(trimmed) else {
            return;
        };
        let Some(att_raw) = obj.attachments else {
            return;
        };
        let Ok(list) = serde_json::from_str(att_raw.get()) else {
            return;
        };
        list
    } else {
        return;
    };
    for item_raw in items {
        let Ok(item) = serde_json::from_str::<SteeringAttachmentRefWire<'_>>(item_raw.get()) else {
            continue;
        };
        for path in [
            raw_str(item.blob_rel),
            raw_str(item.storage_rel),
            raw_str(item.local),
        ]
        .into_iter()
        .flatten()
        {
            let clean = path.trim();
            if !clean.is_empty() {
                out.insert(clean.replace('\\', "/"));
            }
        }
    }
}

fn is_older_than_grace(meta: &std::fs::Metadata, now: SystemTime, min_age: Duration) -> bool {
    let Ok(modified) = meta.modified() else {
        return false;
    };
    let Ok(age) = now.duration_since(modified) else {
        return false;
    };
    age >= min_age
}

fn collect_gc_candidates_paginated(
    data_dir: &Path,
    live_refs: &HashSet<String>,
    now: SystemTime,
    min_age: Duration,
) -> Vec<(String, u64)> {
    let mut doomed = Vec::new();
    walk_confined_files(data_dir, 4, MAX_GC_FILES_VISITED, |rel_str, meta| {
        if is_protected_file(&rel_str) || live_refs.contains(&rel_str) {
            return;
        }
        let is_temp = rel_str.contains("/.tmp-")
            || has_ext_ci(&rel_str, "tmp")
            || has_ext_ci(&rel_str, "partial");
        let needs_grace =
            categorize_rel_path(&rel_str) == StorageFileCategory::Attachments || is_temp;
        let eligible = if needs_grace {
            is_older_than_grace(meta, now, min_age)
        } else {
            is_stale_update(&rel_str)
        };
        if eligible {
            doomed.push((rel_str, meta.len()));
        }
    });
    doomed
}

/// Removes unreferenced attachment blobs and stale temporary/staged files across paginated
/// batches without halting at `MAX_LISTED_FILES` or deleting SQLite/steering references.
pub(crate) fn clean_unused_storage_files(
    data_dir: &Path,
    storage: &StorageHandle,
) -> BistreResult<u64> {
    clean_unused_storage_files_at(data_dir, storage, SystemTime::now(), GC_MTIME_GRACE_WINDOW)
}

pub(crate) fn clean_unused_storage_files_at(
    data_dir: &Path,
    storage: &StorageHandle,
    now: SystemTime,
    min_age: Duration,
) -> BistreResult<u64> {
    let live_refs = collect_live_storage_ref_set(data_dir, storage)?;
    let doomed = collect_gc_candidates_paginated(data_dir, &live_refs, now, min_age);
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

/// Opens `path` once, verifies it is a non-symlink regular file `<= max_bytes` on the live
/// descriptor, and returns `(File, byte_len)` (zero TOCTOU).
pub(crate) fn open_regular_bounded_file(
    path: &Path,
    max_bytes: u64,
) -> BistreResult<(std::fs::File, u64)> {
    let file =
        bistre_crypto::fs_confinement::open_file_nofollow(path, false).map_err(|err| match err
            .kind()
        {
            std::io::ErrorKind::NotFound => err_not_found("attachment_missing"),
            std::io::ErrorKind::PermissionDenied => err_invalid("attachment_not_file"),
            _ => err_internal("attachment_read"),
        })?;
    let meta = file
        .metadata()
        .map_err(|_| err_internal("attachment_read"))?;
    if !meta.is_file() {
        return Err(err_invalid("attachment_not_file"));
    }
    if meta.len() > max_bytes {
        return Err(err_invalid("attachment_too_large"));
    }
    Ok((file, meta.len()))
}

/// Opens `path` once, validates file type/size on the live descriptor, and streams at most
/// `max_bytes` into memory using a fixed 64 KiB buffer (zero TOCTOU).
pub(crate) fn read_file_bounded_once(path: &Path, max_bytes: u64) -> BistreResult<Vec<u8>> {
    let (file, len) = open_regular_bounded_file(path, max_bytes)?;
    let cap_hint = usize::try_from(len.min(64 * 1024)).unwrap_or(64 * 1024);
    let mut out = Vec::with_capacity(cap_hint);
    let mut buf = vec![0_u8; 64 * 1024];
    let mut limited = file.take(max_bytes.saturating_add(1));
    loop {
        let n = limited
            .read(&mut buf)
            .map_err(|_| err_internal("attachment_read"))?;
        if n == 0 {
            break;
        }
        out.extend_from_slice(buf.get(..n).unwrap_or(&[]));
        if u64::try_from(out.len()).unwrap_or(u64::MAX) > max_bytes {
            return Err(err_invalid("attachment_too_large"));
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use std::collections::HashSet;

    use super::collect_steering_attachment_refs;

    #[test]
    fn collect_steering_refs_handles_arrays_wrappers_and_malformed_inputs() {
        let mut out = HashSet::new();
        collect_steering_attachment_refs(
            r#"[{"blob_rel_path":" attachments\\a.png ","storage_rel_path":"b\\c.txt","local_path":"   ","unknown":{"k":1}},null,42]"#,
            &mut out,
        );
        assert!(out.contains("attachments/a.png"));
        assert!(out.contains("b/c.txt"));
        assert_eq!(out.len(), 2);

        let mut wrapped = HashSet::new();
        collect_steering_attachment_refs(
            r#"{"other":[1,2],"attachments":[{"blob_rel_path":123,"local_path":" tmp\\d.bin "}]}"#,
            &mut wrapped,
        );
        assert_eq!(wrapped, HashSet::from(["tmp/d.bin".to_owned()]));

        let mut ignored = HashSet::new();
        for bad in [
            "not json",
            "null",
            "{}",
            r#"{"attachments":"wrong"}"#,
            r#"{"attachments":null}"#,
        ] {
            collect_steering_attachment_refs(bad, &mut ignored);
        }
        assert!(ignored.is_empty());
    }
}
