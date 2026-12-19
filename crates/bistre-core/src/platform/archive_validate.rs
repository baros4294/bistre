//! Archive import attachment-path confinement checks (`D3-05`).
//!
//! Ensures imported chat archives cannot smuggle `..` traversal, absolute/UNC/drive paths,
//! or symlink escapes through `provider_meta_json.attachments[].blob_rel_path`.

use std::path::Path;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

use crate::net::is_windows_unc_path;

/// Validates that every attachment metadata entry in `raw_meta` stays strictly inside
/// `<data_dir>/attachments/<single-segment>` with zero traversal, UNC/drive prefixes, or symlinks (`D3-05`).
pub(crate) fn validate_imported_attachments_meta(
    data_dir: Option<&Path>,
    raw_meta: Option<&str>,
) -> BistreResult<()> {
    let Some(text) = raw_meta else {
        return Ok(());
    };
    let Ok(val) = serde_json::from_str::<serde_json::Value>(text) else {
        return Ok(());
    };
    let Some(atts) = val.get("attachments").and_then(serde_json::Value::as_array) else {
        return Ok(());
    };
    for att in atts {
        let Some(rel) = att.get("blob_rel_path").and_then(serde_json::Value::as_str) else {
            return Err(BistreError::with_detail(
                DiagnosticKey::ToolPathDenied,
                "import_attachment_path_denied",
            ));
        };
        validate_single_attachment_rel_path(data_dir, rel)?;
    }
    Ok(())
}

fn validate_single_attachment_rel_path(data_dir: Option<&Path>, raw_rel: &str) -> BistreResult<()> {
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
    {
        return Err(denied());
    }
    if let Some(dir) = data_dir {
        let att_dir = dir.join("attachments");
        if let Ok(meta) = std::fs::symlink_metadata(&att_dir)
            && meta.file_type().is_symlink()
        {
            return Err(denied());
        }
        let target = att_dir.join(file_name);
        if let Ok(meta) = std::fs::symlink_metadata(&target)
            && meta.file_type().is_symlink()
        {
            return Err(denied());
        }
    }
    Ok(())
}
