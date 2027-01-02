//! Archive import attachment-path confinement checks (`D3-05`).
//!
//! Ensures imported chat archives cannot smuggle `..` traversal, absolute/UNC/drive paths,
//! or symlink escapes through `provider_meta_json.attachments[].blob_rel_path`.

use bistre_protocol::ThinDeserialize;
use std::borrow::Cow;
use std::collections::HashSet;
use std::path::{Path, PathBuf};

use bistre_crypto::fs_confinement::{is_path_reparse_or_symlink, rename_noreplace};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use serde_json::value::RawValue;

use crate::mini_zip::MiniZipArchive;
use crate::net::is_windows_unc_path;
use crate::path_policy::is_windows_reserved_device_name;

#[derive(ThinDeserialize)]
struct MetaAttachmentsOnly<'a> {
    #[thin_serde(default, borrow)]
    attachments: Option<&'a RawValue>,
}

#[derive(ThinDeserialize)]
struct AttachmentMetaRef<'a> {
    #[thin_serde(borrow)]
    blob_rel_path: Cow<'a, str>,
}

/// Validates that every attachment metadata entry in `raw_meta` stays strictly inside
/// `<data_dir>/attachments/<single-segment>` with zero traversal, UNC/drive prefixes, or
/// symlinks (`D3-05`), and inserts each normalized `blob_rel_path` into `referenced`.
pub fn validate_collect_files_meta<S: std::hash::BuildHasher>(
    data_dir: Option<&Path>,
    raw_meta: Option<&str>,
    referenced: &mut HashSet<String, S>,
) -> BistreResult<()> {
    let Some(text) = raw_meta else {
        return Ok(());
    };
    let Ok(parsed) = serde_json::from_str::<MetaAttachmentsOnly<'_>>(text) else {
        return Ok(());
    };
    let Some(raw_atts) = parsed.attachments else {
        return Ok(());
    };
    let Ok(atts) = serde_json::from_str::<Vec<&RawValue>>(raw_atts.get()) else {
        return Ok(());
    };
    for raw_att in atts {
        let Ok(att) = serde_json::from_str::<AttachmentMetaRef<'_>>(raw_att.get()) else {
            return Err(BistreError::with_detail(
                DiagnosticKey::ToolPathDenied,
                "import_attachment_path_denied",
            ));
        };
        validate_single_file_rel_path(data_dir, &att.blob_rel_path)?;
        referenced.insert(att.blob_rel_path.replace('\\', "/"));
    }
    Ok(())
}

fn validate_single_file_rel_path(data_dir: Option<&Path>, raw_rel: &str) -> BistreResult<()> {
    let denied = || {
        BistreError::with_detail(
            DiagnosticKey::ToolPathDenied,
            "import_attachment_path_denied",
        )
    };
    if raw_rel.contains('\0') || is_windows_unc_path(raw_rel) {
        return Err(denied());
    }
    let normalized = raw_rel.replace('\\', "/");
    let Some(file_name) = normalized.strip_prefix("attachments/") else {
        return Err(denied());
    };
    if file_name.is_empty()
        || file_name == "."
        || file_name == ".."
        || file_name.contains('/')
        || file_name.contains("..")
        || file_name.contains(':')
        || is_windows_reserved_device_name(file_name)
    {
        return Err(denied());
    }
    if let Some(dir) = data_dir {
        let att_dir = dir.join("attachments");
        if matches!(is_path_reparse_or_symlink(&att_dir), Ok(true)) {
            return Err(denied());
        }
        let target = att_dir.join(file_name);
        if matches!(is_path_reparse_or_symlink(&target), Ok(true)) {
            return Err(denied());
        }
    }
    Ok(())
}

/// Stages only `referenced` `attachments/*` entries from `zip` into `stage_dir`, enforcing
/// symlink rejection, per-file/cumulative byte caps, `blake3` integrity on every matching entry,
/// deduplication by `file_name`, and owner-only private file permissions.
pub fn stage_referenced_zip_attachments<S: std::hash::BuildHasher>(
    zip: &mut MiniZipArchive<std::fs::File>,
    referenced: &HashSet<String, S>,
    stage_dir: &Path,
    initial_bytes: u64,
    max_entry_bytes: u64,
    max_total_bytes: u64,
) -> BistreResult<Vec<(PathBuf, String)>> {
    let invalid = |d: &str| BistreError::with_detail(DiagnosticKey::InvalidInput, d);
    let mut staged = Vec::new();
    let mut seen = HashSet::new();
    let mut total_bytes = initial_bytes;
    let max_entry = usize::try_from(max_entry_bytes.saturating_add(1)).unwrap_or(usize::MAX);
    for i in 0..zip.len() {
        let meta = zip.entry_meta(i).ok_or_else(|| invalid("zip_unreadable"))?;
        if meta.is_symlink() {
            return Err(invalid("zip_symlink_blocked"));
        }
        let Some(enclosed) = meta.enclosed_name() else {
            continue;
        };
        let name = enclosed.to_string_lossy().replace('\\', "/");
        if !referenced.contains(&name) {
            continue;
        }
        let Some(file_name) = name.strip_prefix("attachments/") else {
            continue;
        };
        let Some((hash, _)) = file_name.split_once('.') else {
            return Err(invalid("zip_file_changed"));
        };
        if meta.uncompressed_size() > max_entry_bytes {
            return Err(invalid("attachment_too_large"));
        }
        let bytes = zip
            .read_entry_bounded(i, max_entry)
            .map_err(|_| invalid("zip_unreadable"))?;
        let read_len = u64::try_from(bytes.len()).unwrap_or(u64::MAX);
        if read_len > max_entry_bytes {
            return Err(invalid("attachment_too_large"));
        }
        total_bytes = total_bytes.saturating_add(read_len);
        if total_bytes > max_total_bytes {
            return Err(invalid("import_too_large"));
        }
        if blake3::hash(&bytes).to_hex().as_str() != hash {
            return Err(invalid("zip_file_changed"));
        }
        if !seen.insert(file_name.to_owned()) {
            continue;
        }
        let staged_path = stage_dir.join(file_name);
        bistre_protocol::atomic_write_bytes_private(&staged_path, &bytes)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "zip_stage"))?;
        staged.push((staged_path, file_name.to_owned()));
    }
    Ok(staged)
}

/// Promotes staged content-addressed attachments into `<data_dir>/attachments/` before SQLite
/// commit so committed threads can never reference missing blobs.
///
/// Returns the destination paths newly created by this call so the caller can unlink them if the
/// subsequent SQLite commit fails, without removing pre-existing content-addressed blobs.
pub fn promote_staged_attachments(
    data_dir: &Path,
    staged: Vec<(PathBuf, String)>,
) -> BistreResult<Vec<PathBuf>> {
    if staged.is_empty() {
        return Ok(Vec::new());
    }
    let att_dir = data_dir.join("attachments");
    if matches!(is_path_reparse_or_symlink(&att_dir), Ok(true)) {
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolPathDenied,
            "import_attachment_path_denied",
        ));
    }
    bistre_protocol::ensure_private_dir(&att_dir)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "zip_promote"))?;
    if matches!(is_path_reparse_or_symlink(&att_dir), Ok(true)) {
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolPathDenied,
            "import_attachment_path_denied",
        ));
    }
    let mut newly_promoted = Vec::new();
    for (staged_path, file_name) in staged {
        let dest = att_dir.join(&file_name);
        match rename_noreplace(&staged_path, &dest) {
            Ok(()) => newly_promoted.push(dest),
            Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(_) => {
                rollback_promoted_blobs(&newly_promoted);
                return Err(BistreError::with_detail(
                    DiagnosticKey::InternalError,
                    "zip_promote",
                ));
            }
        }
    }
    Ok(newly_promoted)
}

/// Unlinks blobs newly promoted during a chat archive import when a subsequent step fails.
pub fn rollback_promoted_blobs(paths: &[PathBuf]) {
    for path in paths {
        if let Err(err) = std::fs::remove_file(path)
            && err.kind() != std::io::ErrorKind::NotFound
        {
            tracing::debug!("zip promoted blob rollback skipped: {}", err.kind());
        }
    }
}
