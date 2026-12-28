//! Confined filesystem operations for `fs_tools`: directory listing, multi-hunk edit application,
//! and checkpointed write/move/delete mutations.

use std::path::{Path, PathBuf};

use bistre_crypto::fs_confinement::{is_path_reparse_or_symlink, unlink_confined_file};
use bistre_protocol::{BistreError, BistreResult, ToolRiskTier};
use bistre_storage::StorageHandle;
use cap_std::fs::Dir;

use super::{ABSENT_FILE_DIGEST, EditHunkArg, create_parent, open_root, output, save_checkpoint};
use crate::tools::secret_paths::{
    atomic_write_in_workspace, ensure_target_absent, rename_with_rollback,
    verify_no_reparse_ancestors, verify_workspace_target_writable,
};
use crate::tools::{
    ToolExecutionOutput, apply_replacement_with_mode, bytes_blake3, compute_unified_diff,
    is_forbidden_secret_path,
};

const MAX_LIST_ENTRIES: usize = 500;

/// Lists one folder inside `workspace_root` (used by `read` on a directory).
pub(crate) fn list_dir_at(workspace_root: &Path, rel: &str) -> BistreResult<ToolExecutionOutput> {
    let dir = open_root(workspace_root)?;
    let clean = rel.trim().trim_start_matches("./");
    if !clean.is_empty() && is_forbidden_secret_path(clean) {
        return Err(crate::tool_spill::err_tier("tier3_secret_path_blocked"));
    }
    list(workspace_root, &dir, clean)
}

fn list(root: &Path, dir: &Dir, rel: &str) -> BistreResult<ToolExecutionOutput> {
    let is_root = rel.is_empty() || rel == ".";
    let canon_root = verify_no_reparse_ancestors(root, if is_root { "" } else { rel })?;
    let entries = if is_root {
        dir.entries()
    } else {
        dir.read_dir(rel)
    }
    .map_err(|_| crate::tool_spill::err_not_found("folder_not_found"))?;
    let mut rows = Vec::new();
    let mut more = 0_usize;
    for entry in entries {
        let Ok(entry) = entry else {
            tracing::debug!("list_dir_at skipped an unreadable entry");
            continue;
        };
        let name = entry.file_name().to_string_lossy().into_owned();
        let child = if is_root {
            name.clone()
        } else {
            format!("{}/{name}", rel.trim_end_matches(['/', '\\']))
        };
        if is_forbidden_secret_path(&child) {
            continue;
        }
        if rows.len() >= MAX_LIST_ENTRIES {
            more = more.saturating_add(1);
            continue;
        }
        let kind = entry
            .file_type()
            .map_err(|_| crate::tool_spill::err_internal("entry_type"))?;
        let is_reparse = !matches!(
            is_path_reparse_or_symlink(&canon_root.join(&child)),
            Ok(false)
        );
        rows.push(
            if is_reparse || kind.is_symlink() || (!kind.is_dir() && !kind.is_file()) {
                format!("{name}\t(link)")
            } else if kind.is_dir() {
                format!("{name}/")
            } else {
                let size = entry
                    .metadata()
                    .map(|m| m.len())
                    .map_err(|_| crate::tool_spill::err_internal("entry_metadata"))?;
                format!("{name}\t{size} bytes")
            },
        );
    }
    rows.sort_unstable();
    let shown = rows.len();
    let mut text = rows.join("\n");
    if more > 0 {
        text.extend(["\n[", &more.to_string(), " more entries not shown]"]);
    }
    let label = if rel.is_empty() { "." } else { rel };
    let mut out = output(
        "read",
        ToolRiskTier::Tier0ReadOnly,
        format!("listed {label} ({shown} entries)"),
        None,
        None,
    );
    out.output_text = crate::tools::untrusted::wrap_untrusted(&format!("read:{label}"), &text);
    Ok(out)
}

/// Applies every edit in order to an in-memory copy; any failed edit fails them all.
pub(super) fn apply_edits(before: &str, edits: &[EditHunkArg]) -> BistreResult<String> {
    let mut text = before.to_owned();
    for (index, edit) in edits.iter().enumerate() {
        text = apply_replacement_with_mode(&text, &edit.target, &edit.replacement, false).map_err(
            |err| {
                let detail = err.detail_code.unwrap_or_default();
                BistreError::with_detail(err.key, format!("edit={index};{detail}"))
            },
        )?;
    }
    Ok(text)
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit workspace root, dir handle, thread/run ids, and before/after payloads for atomic checkpointed write."
)]
pub(super) fn write_with_checkpoint(
    storage: &StorageHandle,
    roots: &[PathBuf],
    root: &Path,
    dir: &Dir,
    ids: (&str, Option<&str>, Option<&str>),
    tool_name: &str,
    rel: &str,
    before: Option<(String, String)>,
    after: &str,
) -> BistreResult<(ToolExecutionOutput, String)> {
    verify_workspace_target_writable(root, rel)?;
    let existed = before.is_some();
    let (before_text, before_digest) =
        before.unwrap_or_else(|| (String::new(), ABSENT_FILE_DIGEST.to_owned()));
    let after_digest = bytes_blake3(after.as_bytes());
    let unified = compute_unified_diff(&before_text, after);
    bistre_storage::fail_point_bail!("fs_write_before_checkpoint");
    let cp = save_checkpoint(
        storage,
        ids,
        (roots, root, rel),
        before_digest,
        after_digest.clone(),
        before_text.into_bytes(),
    )?;
    create_parent(dir, rel)?;
    atomic_write_in_workspace(root, dir, rel, after.as_bytes())?;
    let verb = if existed { "wrote" } else { "created" };
    Ok((
        output(
            tool_name,
            ToolRiskTier::Tier1ReversibleEdit,
            format!("{verb} {rel} (checkpoint {})", cp.id),
            Some(unified),
            Some(cp.id),
        ),
        after_digest,
    ))
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit workspace root, dir handle, thread/run ids, paths, and pre-read bytes/digest for checkpointed move."
)]
pub(super) fn move_file(
    storage: &StorageHandle,
    roots: &[PathBuf],
    root: &Path,
    dir: &Dir,
    ids: (&str, Option<&str>, Option<&str>),
    from: &str,
    to: &str,
    bytes: Vec<u8>,
    digest: String,
) -> BistreResult<ToolExecutionOutput> {
    let canon_root = verify_no_reparse_ancestors(root, to)?;
    verify_workspace_target_writable(root, to)?;
    ensure_target_absent(dir, to)?;
    let source_cp = save_checkpoint(
        storage,
        ids,
        (roots, root, from),
        digest.clone(),
        ABSENT_FILE_DIGEST.to_owned(),
        bytes,
    )?;
    save_checkpoint(
        storage,
        ids,
        (roots, root, to),
        ABSENT_FILE_DIGEST.to_owned(),
        digest,
        Vec::new(),
    )?;
    rename_with_rollback(&canon_root, dir, from, to)?;
    Ok(output(
        "fs_move",
        ToolRiskTier::Tier1ReversibleEdit,
        format!("moved {from} to {to} (checkpoint {})", source_cp.id),
        None,
        Some(source_cp.id),
    ))
}

pub(super) fn delete_file(
    storage: &StorageHandle,
    roots: &[PathBuf],
    root: &Path,
    ids: (&str, Option<&str>, Option<&str>),
    rel: &str,
    bytes: Vec<u8>,
    digest: String,
) -> BistreResult<ToolExecutionOutput> {
    let cp = save_checkpoint(
        storage,
        ids,
        (roots, root, rel),
        digest,
        ABSENT_FILE_DIGEST.to_owned(),
        bytes,
    )?;
    unlink_confined_file(root, Path::new(rel))
        .map_err(|_| crate::tool_spill::err_internal("delete_failed"))?;
    Ok(output(
        "fs_delete",
        ToolRiskTier::Tier1ReversibleEdit,
        format!("deleted {rel} (checkpoint {})", cp.id),
        None,
        Some(cp.id),
    ))
}
