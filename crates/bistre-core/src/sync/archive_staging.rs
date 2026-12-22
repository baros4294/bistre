//! Staged attachment extraction, SHA-256 verification, atomic commit, and rollback helpers
//! for two-phase sync archive restores.

use std::collections::HashMap;
use std::io::Cursor;
use std::path::{Path, PathBuf};

use bistre_protocol::{
    BistreResult, atomic_write_bytes_private, ensure_private_dir, restrict_file_permissions,
    sanitize_attachment_rel_path, sync_parent_dir,
};

use super::archive::{
    MAX_SINGLE_ATTACHMENT_BYTES, MAX_TOTAL_UNPACK_BYTES, confined_attachment_path, io_err,
    read_bounded_zip_entry, sync_err,
};

/// Tracks one committed live attachment and its optional pre-overwrite backup for rollback.
pub(super) struct CommittedAttachment {
    dest: PathBuf,
    backup: Option<PathBuf>,
}

/// Extracts all attachment entries into a private staging directory and verifies every blob
/// present in `expected_digests` (`attachments.sha256`) before live commit.
pub(super) fn stage_and_verify_attachments(
    zip: &mut zip::ZipArchive<Cursor<&[u8]>>,
    data_dir: &Path,
    stage_dir: &Path,
    expected_digests: &HashMap<String, String>,
    total_bytes: &mut u64,
) -> BistreResult<Vec<(String, PathBuf)>> {
    let mut staged = Vec::new();
    for idx in 0..zip.len() {
        let entry = zip.by_index(idx).map_err(|_| sync_err("sync_zip_entry"))?;
        let name = entry
            .name()
            .map_err(|_| sync_err("sync_zip_entry"))?
            .into_owned();
        let Some(clean_rel) = sanitize_attachment_rel_path(&name) else {
            continue;
        };
        let _dest = confined_attachment_path(data_dir, &clean_rel)?;
        let cap = MAX_TOTAL_UNPACK_BYTES
            .saturating_sub(*total_bytes)
            .min(MAX_SINGLE_ATTACHMENT_BYTES as u64);
        let buf = read_bounded_zip_entry(entry, cap, "sync_att_read", "sync_archive_too_large")?;
        *total_bytes = total_bytes.saturating_add(u64::try_from(buf.len()).unwrap_or(u64::MAX));
        let staged_file = stage_dir.join("new").join(&clean_rel);
        atomic_write_bytes_private(&staged_file, &buf).map_err(|_| io_err("sync_att_stage"))?;
        if let Some(expected) = expected_digests.get(&clean_rel) {
            let (actual, _) =
                bistre_crypto::sha256_file(&staged_file).map_err(|_| io_err("sync_att_hash"))?;
            if !actual.eq_ignore_ascii_case(expected) {
                return Err(sync_err("sync_att_sha256_mismatch"));
            }
        }
        staged.push((clean_rel, staged_file));
    }
    Ok(staged)
}

/// Atomically moves all staged attachments into `data_dir`, backing up overwritten files and
/// rolling back all committed attachments if any file fails to publish.
pub(super) fn commit_staged_attachments(
    data_dir: &Path,
    stage_dir: &Path,
    staged: &[(String, PathBuf)],
) -> BistreResult<Vec<CommittedAttachment>> {
    let mut committed = Vec::with_capacity(staged.len());
    for (clean_rel, staged_file) in staged {
        match commit_one_attachment(data_dir, stage_dir, clean_rel, staged_file) {
            Ok(entry) => committed.push(entry),
            Err(err) => {
                rollback_attachments(&committed);
                return Err(err);
            }
        }
    }
    Ok(committed)
}

fn ensure_parent_dir(path: &Path, detail: &'static str) -> BistreResult<()> {
    if let Some(parent) = path.parent() {
        ensure_private_dir(parent).map_err(|_| io_err(detail))?;
    }
    Ok(())
}

fn commit_one_attachment(
    data_dir: &Path,
    stage_dir: &Path,
    clean_rel: &str,
    staged_file: &Path,
) -> BistreResult<CommittedAttachment> {
    let dest = confined_attachment_path(data_dir, clean_rel)?;
    let backup = if std::fs::symlink_metadata(&dest).is_ok() {
        let bak_path = stage_dir.join("rollback").join(clean_rel);
        ensure_parent_dir(&bak_path, "sync_att_bak_dir")?;
        std::fs::copy(&dest, &bak_path).map_err(|_| io_err("sync_att_bak_copy"))?;
        restrict_file_permissions(&bak_path).map_err(|_| io_err("sync_att_bak_perms"))?;
        Some(bak_path)
    } else {
        None
    };
    ensure_parent_dir(&dest, "sync_att_dir")?;
    std::fs::rename(staged_file, &dest).map_err(|_| io_err("sync_att_write"))?;
    sync_parent_dir(&dest).map_err(|_| io_err("sync_att_sync"))?;
    Ok(CommittedAttachment { dest, backup })
}

/// Restores overwritten attachments and deletes newly-created ones in reverse commit order.
pub(super) fn rollback_attachments(committed: &[CommittedAttachment]) {
    for entry in committed.iter().rev() {
        match &entry.backup {
            Some(bak) => {
                if let Err(err) = std::fs::rename(bak, &entry.dest) {
                    tracing::error!(error = %err, "failed to roll back overwritten attachment");
                } else if let Err(err) = sync_parent_dir(&entry.dest) {
                    tracing::debug!(error = %err, "attachment rollback dir fsync failed");
                }
            }
            None => {
                if let Err(err) = std::fs::remove_file(&entry.dest)
                    && err.kind() != std::io::ErrorKind::NotFound
                {
                    tracing::error!(error = %err, "failed to remove new attachment during rollback");
                }
            }
        }
    }
}
