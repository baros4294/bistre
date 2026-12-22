//! Workspace file tools beyond `read`/`edit` (Spec 04): `fs_list`, `fs_write`, `fs_multi_edit`,
//! `fs_move`, and `fs_delete`. Every path goes through a `cap_std` `Dir` opened on the workspace
//! root, so no tool reaches outside it. Every change saves a rewind checkpoint before it touches
//! the disk, and a whole-file overwrite needs a fresh read of that file first.

use std::borrow::Cow;
use std::path::{Path, PathBuf};
use std::time::Instant;

use bistre_crypto::fs_confinement::{is_path_reparse_or_symlink, unlink_confined_file};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, ToolRiskTier};
use bistre_storage::StorageHandle;
use cap_std::ambient_authority;
use cap_std::fs::Dir;
use serde_json::{Value, json};

use crate::tools::secret_paths::{
    atomic_write_in_workspace, ensure_target_absent, read_workspace_file_confined,
    rename_with_rollback, verify_no_reparse_ancestors, verify_workspace_target_writable,
};
use crate::tools::{
    MAX_READ_FILE_BYTES, ReadLedger, ToolExecutionOutput, apply_replacement, bytes_blake3,
    compute_unified_diff, is_forbidden_secret_path,
};

/// Checkpoint digest for "no file was here": rewinding such a checkpoint removes the file.
pub(crate) const ABSENT_FILE_DIGEST: &str = "absent";
const MAX_LIST_ENTRIES: usize = 500;
const MAX_WRITE_BYTES: usize = 2 * 1024 * 1024;
const MAX_MULTI_EDITS: usize = 32;

/// Tool names this module runs.
pub(crate) const FS_TOOL_NAMES: [&str; 5] = [
    "fs_delete",
    "fs_list",
    "fs_move",
    "fs_multi_edit",
    "fs_write",
];

/// Exposes `write` when writes are enabled (replaces `fs_write` in the hot catalog while keeping
/// `fs_write`, `fs_multi_edit`, `fs_list`, `fs_move`, and `fs_delete` dispatch handlers).
pub(crate) fn schemas(include_write_tools: bool) -> Vec<Value> {
    if !include_write_tools {
        return Vec::new();
    }
    vec![json!({
        "name": "write",
        "description": "Create or overwrite a workspace file (creates parent folders, saves rewind checkpoint).",
        "parameters": {
            "type": "object",
            "properties": {
                "path": { "type": "string" },
                "content": { "type": "string" }
            },
            "required": ["path", "content"]
        }
    })]
}

/// Optional `fs_move` and `fs_delete` schemas for environments without shell or explicit opt-in.
pub(crate) fn extra_manage_schemas() -> Vec<Value> {
    vec![
        json!({
            "name": "fs_delete",
            "description": "Delete one workspace file (saves rewind checkpoint).",
            "parameters": {
                "type": "object",
                "properties": { "path": { "type": "string" } },
                "required": ["path"]
            }
        }),
        json!({
            "name": "fs_move",
            "description": "Move or rename one workspace file without overwriting.",
            "parameters": {
                "type": "object",
                "properties": {
                    "from": { "type": "string" },
                    "to": { "type": "string" }
                },
                "required": ["from", "to"]
            }
        }),
    ]
}

/// Lists one folder inside `workspace_root` (used by both `read` on a directory and `fs_list`).
pub(crate) fn list_dir_at(workspace_root: &Path, rel: &str) -> BistreResult<ToolExecutionOutput> {
    let dir = open_root(workspace_root)?;
    let clean = rel.trim().trim_start_matches("./");
    if !clean.is_empty() && is_forbidden_secret_path(clean) {
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolTierBlocked,
            "tier3_secret_path_blocked",
        ));
    }
    list(workspace_root, &dir, clean)
}

fn req_arg<'a>(args: &'a Value, key: &str) -> BistreResult<&'a str> {
    args.get(key)
        .and_then(Value::as_str)
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InvalidInput, "missing_argument"))
}

fn run_write_or_edit(
    storage: &StorageHandle,
    read_ledger: &ReadLedger,
    roots: &[PathBuf],
    ids: (&str, Option<&str>, Option<&str>),
    tool_name: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let raw = req_arg(args, "path")?;
    let (root, rel) = resolve(roots, raw)?;
    let dir = open_root(&root)?;
    let (before, content): (Option<String>, Cow<'_, str>) = if tool_name == "fs_multi_edit" {
        let edits = args
            .get("edits")
            .and_then(Value::as_array)
            .filter(|e| !e.is_empty() && e.len() <= MAX_MULTI_EDITS)
            .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InvalidInput, "edits_count"))?;
        fresh(read_ledger, ids.0, raw, &root, &dir, &rel)?;
        let before = read_existing(&root, &rel)?.ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::StorageNotFound, "edit_not_found")
        })?;
        let text = apply_edits(&before, edits)?;
        (Some(before), Cow::Owned(text))
    } else {
        let content = req_arg(args, "content")?;
        if content.len() > MAX_WRITE_BYTES {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "write_too_large",
            ));
        }
        let before = read_existing(&root, &rel)?;
        if before.is_some() {
            if !read_ledger.has_read(ids.0, raw) {
                return Err(BistreError::with_detail(
                    DiagnosticKey::ToolStaleRead,
                    "read_before_overwrite",
                ));
            }
            fresh(read_ledger, ids.0, raw, &root, &dir, &rel)?;
        }
        (before, Cow::Borrowed(content))
    };
    let after = write_with_checkpoint(
        storage,
        &root,
        &dir,
        ids,
        tool_name,
        &rel,
        before.as_deref(),
        &content,
    )?;
    read_ledger.record(ids.0, raw, &bytes_blake3(content.as_bytes()));
    Ok(after)
}

/// Runs one `fs_*` tool against the workspace root its path names.
pub(crate) fn run(
    storage: &StorageHandle,
    read_ledger: &ReadLedger,
    roots: &[PathBuf],
    ids: (&str, Option<&str>, Option<&str>),
    tool_name: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let thread_id = ids.0;
    let started = Instant::now();
    let mut out = match tool_name {
        "fs_list" => {
            let raw = args.get("path").and_then(Value::as_str).unwrap_or("");
            let (root, rel) = resolve(roots, raw)?;
            list(&root, &open_root(&root)?, &rel)?
        }
        "write" | "fs_write" | "fs_multi_edit" => {
            run_write_or_edit(storage, read_ledger, roots, ids, tool_name, args)?
        }
        "fs_move" => {
            let (raw_from, raw_to) = (req_arg(args, "from")?, req_arg(args, "to")?);
            let (root, from) = resolve(roots, raw_from)?;
            let (to_root, to) = resolve(roots, raw_to)?;
            if root != to_root || from.is_empty() || to.is_empty() {
                return Err(BistreError::with_detail(
                    DiagnosticKey::InvalidInput,
                    "move_paths",
                ));
            }
            let dir = open_root(&root)?;
            fresh(read_ledger, thread_id, raw_from, &root, &dir, &from)?;
            move_file(storage, &root, &dir, ids, &from, &to)?
        }
        "fs_delete" => {
            let raw = req_arg(args, "path")?;
            let (root, rel) = resolve(roots, raw)?;
            let dir = open_root(&root)?;
            fresh(read_ledger, thread_id, raw, &root, &dir, &rel)?;
            delete_file(storage, &root, &dir, ids, &rel)?
        }
        _ => {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "unknown_tool",
            ));
        }
    };
    if matches!(tool_name, "fs_move" | "fs_delete") {
        for key in ["path", "from", "to"] {
            if let Some(raw) = args.get(key).and_then(Value::as_str) {
                read_ledger.invalidate_path(raw);
            }
        }
    }
    out.duration_ms = i64::try_from(started.elapsed().as_millis()).unwrap_or(i64::MAX);
    Ok(out)
}

/// The workspace root a path names and the path inside it; secret files are refused.
fn resolve(roots: &[PathBuf], raw: &str) -> BistreResult<(PathBuf, String)> {
    let (root, rel) = crate::agent_context::resolve_root_and_path(roots, raw)
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::StorageNotFound, "no_workspace"))?;
    let rel = rel.trim().trim_start_matches("./").to_owned();
    if !rel.is_empty() && is_forbidden_secret_path(&rel) {
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolTierBlocked,
            "tier3_secret_path_blocked",
        ));
    }
    Ok((root.to_path_buf(), rel))
}

fn open_root(root: &Path) -> BistreResult<Dir> {
    Dir::open_ambient_dir(root, ambient_authority())
        .map_err(|_| BistreError::with_detail(DiagnosticKey::StorageNotFound, "workspace_open"))
}

/// `Err(ToolStaleRead)` when this run read the file and it changed since.
fn fresh(
    ledger: &ReadLedger,
    scope: &str,
    raw: &str,
    root: &Path,
    dir: &Dir,
    rel: &str,
) -> BistreResult<()> {
    if !dir
        .symlink_metadata(rel)
        .is_ok_and(|m| m.is_file() && !m.is_symlink())
    {
        return Ok(());
    }
    let bytes = read_workspace_file_confined(root, rel, MAX_READ_FILE_BYTES, "file_read")?;
    ledger.check_fresh(scope, raw, &bytes_blake3(&bytes))
}

/// The file's UTF-8 text, `None` when it does not exist; a folder, symlink, hardlink, or binary
/// file is an error.
fn read_existing(root: &Path, rel: &str) -> BistreResult<Option<String>> {
    match read_workspace_file_confined(root, rel, MAX_READ_FILE_BYTES, "missing") {
        Ok(bytes) => String::from_utf8(bytes)
            .map(Some)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_utf8")),
        Err(err) if err.key == DiagnosticKey::StorageNotFound => Ok(None),
        Err(err) => Err(err),
    }
}

fn output(
    tool_name: &str,
    risk_tier: ToolRiskTier,
    summary: String,
    diff_text: Option<String>,
    checkpoint_id: Option<String>,
) -> ToolExecutionOutput {
    ToolExecutionOutput {
        tool_name: tool_name.to_owned(),
        risk_tier,
        ok: true,
        output_text: summary.clone(),
        summary,
        diff_text,
        checkpoint_id,
        duration_ms: 0,
        media_attachments: Vec::new(),
    }
}

fn list(root: &Path, dir: &Dir, rel: &str) -> BistreResult<ToolExecutionOutput> {
    let is_root = rel.is_empty() || rel == ".";
    let canon_root = verify_no_reparse_ancestors(root, if is_root { "" } else { rel })?;
    let entries = if is_root {
        dir.entries()
    } else {
        dir.read_dir(rel)
    }
    .map_err(|_| BistreError::with_detail(DiagnosticKey::StorageNotFound, "folder_not_found"))?;
    let mut rows = Vec::new();
    let mut more = 0_usize;
    for entry in entries {
        let Ok(entry) = entry else {
            tracing::debug!("fs_list skipped an unreadable entry");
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
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "entry_type"))?;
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
                let size = entry.metadata().map(|m| m.len()).map_err(|_| {
                    BistreError::with_detail(DiagnosticKey::InternalError, "entry_metadata")
                })?;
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
        "fs_list",
        ToolRiskTier::Tier0ReadOnly,
        format!("listed {label} ({shown} entries)"),
        None,
        None,
    );
    out.output_text = text;
    Ok(out)
}

fn create_parent(dir: &Dir, rel: &str) -> BistreResult<()> {
    if let Some(parent) = Path::new(rel)
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
    {
        dir.create_dir_all(parent)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "parent_create"))?;
    }
    Ok(())
}

/// Applies every edit in order to an in-memory copy; any failed edit fails them all.
fn apply_edits(before: &str, edits: &[Value]) -> BistreResult<String> {
    let mut text = before.to_owned();
    for (index, edit) in edits.iter().enumerate() {
        let target = edit.get("target").and_then(Value::as_str);
        let replacement = edit.get("replacement").and_then(Value::as_str);
        let (Some(target), Some(replacement)) = (target, replacement) else {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "edit_shape",
            ));
        };
        text = apply_replacement(&text, target, replacement).map_err(|err| {
            let detail = err.detail_code.unwrap_or_default();
            BistreError::with_detail(err.key, format!("edit={index};{detail}"))
        })?;
    }
    Ok(text)
}

fn save_checkpoint(
    storage: &StorageHandle,
    (thread_id, run_id, node_id): (&str, Option<&str>, Option<&str>),
    rel: &str,
    before_digest: String,
    after_digest: String,
    bytes: Vec<u8>,
) -> BistreResult<bistre_protocol::WorkspaceCheckpointRecord> {
    storage.save_workspace_checkpoint(
        thread_id.to_owned(),
        run_id.map(str::to_owned),
        node_id.map(str::to_owned),
        rel.to_owned(),
        before_digest,
        after_digest,
        bytes,
    )
}

fn require_regular_file(
    dir: &Dir,
    rel: &str,
    not_found_detail: &str,
    not_file_detail: &str,
) -> BistreResult<()> {
    let meta = dir
        .symlink_metadata(rel)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::StorageNotFound, not_found_detail))?;
    if meta.is_symlink() || !meta.is_file() {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            not_file_detail,
        ));
    }
    Ok(())
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit workspace root, dir handle, thread/run ids, and before/after payloads for atomic checkpointed write."
)]
fn write_with_checkpoint(
    storage: &StorageHandle,
    root: &Path,
    dir: &Dir,
    ids: (&str, Option<&str>, Option<&str>),
    tool_name: &str,
    rel: &str,
    before: Option<&str>,
    after: &str,
) -> BistreResult<ToolExecutionOutput> {
    verify_workspace_target_writable(root, rel)?;
    let (before_digest, before_text) = before.map_or_else(
        || (ABSENT_FILE_DIGEST.to_owned(), ""),
        |text| (bytes_blake3(text.as_bytes()), text),
    );
    create_parent(dir, rel)?;
    atomic_write_in_workspace(root, dir, rel, after.as_bytes())?;
    bistre_storage::fail_point_bail!("fs_write_before_checkpoint");
    let cp = save_checkpoint(
        storage,
        ids,
        rel,
        before_digest,
        bytes_blake3(after.as_bytes()),
        before_text.as_bytes().to_vec(),
    )?;
    let verb = if before.is_some() { "wrote" } else { "created" };
    Ok(output(
        tool_name,
        ToolRiskTier::Tier1ReversibleEdit,
        format!("{verb} {rel} (checkpoint {})", cp.id),
        Some(compute_unified_diff(before_text, after)),
        Some(cp.id),
    ))
}

fn move_file(
    storage: &StorageHandle,
    root: &Path,
    dir: &Dir,
    ids: (&str, Option<&str>, Option<&str>),
    from: &str,
    to: &str,
) -> BistreResult<ToolExecutionOutput> {
    require_regular_file(dir, from, "move_not_a_file", "move_not_a_file")?;
    let bytes = read_workspace_file_confined(root, from, MAX_READ_FILE_BYTES, "move_not_a_file")?;
    let canon_root = verify_no_reparse_ancestors(root, to)?;
    verify_workspace_target_writable(root, to)?;
    ensure_target_absent(dir, to)?;
    let digest = bytes_blake3(&bytes);
    let source_cp = save_checkpoint(
        storage,
        ids,
        from,
        digest.clone(),
        ABSENT_FILE_DIGEST.to_owned(),
        bytes,
    )?;
    save_checkpoint(
        storage,
        ids,
        to,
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

fn delete_file(
    storage: &StorageHandle,
    root: &Path,
    dir: &Dir,
    ids: (&str, Option<&str>, Option<&str>),
    rel: &str,
) -> BistreResult<ToolExecutionOutput> {
    require_regular_file(dir, rel, "delete_not_found", "delete_not_a_file")?;
    let bytes = read_workspace_file_confined(root, rel, MAX_READ_FILE_BYTES, "file_read")?;
    let cp = save_checkpoint(
        storage,
        ids,
        rel,
        bytes_blake3(&bytes),
        ABSENT_FILE_DIGEST.to_owned(),
        bytes,
    )?;
    unlink_confined_file(root, Path::new(rel))
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "delete_failed"))?;
    Ok(output(
        "fs_delete",
        ToolRiskTier::Tier1ReversibleEdit,
        format!("deleted {rel} (checkpoint {})", cp.id),
        None,
        Some(cp.id),
    ))
}

#[cfg(test)]
#[path = "fs_tools_tests.rs"]
mod tests;
