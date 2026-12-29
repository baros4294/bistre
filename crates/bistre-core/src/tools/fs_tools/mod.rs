//! Workspace file tools beyond single-hunk `read`/`edit` (Spec 04): `write`, multi-hunk `edit`,
//! `fs_move`, and `fs_delete`. Every path goes through a `cap_std` `Dir` opened on the workspace
//! root, so no tool reaches outside it. Every change saves a rewind checkpoint before it touches
//! the disk, and a whole-file overwrite needs a fresh read of that file first.

mod ops;

use std::{
    path::{Path, PathBuf},
    sync::LazyLock,
    time::Instant,
};

use bistre_protocol::{BistreResult, DiagnosticKey, ToolRiskTier};
use bistre_storage::StorageHandle;
use cap_std::ambient_authority;
use cap_std::fs::Dir;
use serde_json::Value;

use crate::agent_tools::WireFunctionDef;
use crate::tools::secret_paths::read_workspace_file_confined;
use crate::tools::{
    MAX_READ_FILE_BYTES, ReadLedger, ToolExecutionOutput, bytes_blake3, is_forbidden_secret_path,
};

pub(crate) use ops::list_dir_at;

/// Checkpoint digest for "no file was here": rewinding such a checkpoint removes the file.
pub(crate) const ABSENT_FILE_DIGEST: &str = "absent";
const MAX_WRITE_BYTES: usize = 2 * 1024 * 1024;
const MAX_MULTI_EDITS: usize = 32;

/// Extra `fs_*` manage tool names this module runs.
pub(crate) const FS_TOOL_NAMES: [&str; 2] = ["fs_delete", "fs_move"];

static WRITE_SCHEMA: LazyLock<WireFunctionDef> = LazyLock::new(|| {
    crate::tools::parse_tool_def(
        "write",
        "Create or overwrite a workspace file (creates parent folders, saves rewind checkpoint).",
        r#"{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"}},"required":["path","content"]}"#,
    )
});

static EXTRA_MANAGE_SCHEMAS: LazyLock<Vec<WireFunctionDef>> = LazyLock::new(|| {
    vec![
        crate::tools::parse_tool_def(
            "fs_delete",
            "Delete one workspace file (saves rewind checkpoint).",
            r#"{"type":"object","properties":{"path":{"type":"string"}},"required":["path"]}"#,
        ),
        crate::tools::parse_tool_def(
            "fs_move",
            "Move or rename one workspace file without overwriting.",
            r#"{"type":"object","properties":{"from":{"type":"string"},"to":{"type":"string"}},"required":["from","to"]}"#,
        ),
    ]
});

pub(super) struct EditHunkArg<'a> {
    pub(super) target: &'a str,
    pub(super) replacement: &'a str,
}

fn req_str_arg<'a>(
    obj: &'a serde_json::Map<String, Value>,
    key: &str,
    detail: &'static str,
) -> BistreResult<&'a str> {
    match obj.get(key) {
        Some(Value::String(s)) => Ok(s.as_str()),
        _ => Err(crate::tool_spill::err_invalid(detail)),
    }
}

fn req_array_arg<'a>(
    obj: &'a serde_json::Map<String, Value>,
    key: &str,
    detail: &'static str,
) -> BistreResult<&'a [Value]> {
    match obj.get(key) {
        Some(Value::Array(arr)) => Ok(arr.as_slice()),
        _ => Err(crate::tool_spill::err_invalid(detail)),
    }
}

/// Exposes `write` when writes are enabled.
pub(crate) fn schemas(include_write_tools: bool) -> Vec<WireFunctionDef> {
    if !include_write_tools {
        return Vec::new();
    }
    vec![WRITE_SCHEMA.clone()]
}

/// Optional `fs_move` and `fs_delete` schemas for environments without shell or explicit opt-in.
pub(crate) fn extra_manage_schemas() -> Vec<WireFunctionDef> {
    EXTRA_MANAGE_SCHEMAS.clone()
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
    let started = Instant::now();
    let mut out = match tool_name {
        "write" => run_write(storage, read_ledger, roots, ids, args)?,
        "edit" => run_multi_edit(storage, read_ledger, roots, ids, args)?,
        "fs_move" => run_move(storage, read_ledger, roots, ids, args)?,
        "fs_delete" => run_delete(storage, read_ledger, roots, ids, args)?,
        _ => return Err(crate::tool_spill::err_invalid("unknown_tool")),
    };
    out.duration_ms = i64::try_from(started.elapsed().as_millis()).unwrap_or(i64::MAX);
    Ok(out)
}

fn run_write(
    storage: &StorageHandle,
    read_ledger: &ReadLedger,
    roots: &[PathBuf],
    ids: (&str, Option<&str>, Option<&str>),
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let obj = args
        .as_object()
        .ok_or_else(|| crate::tool_spill::err_invalid("missing_argument"))?;
    let path = req_str_arg(obj, "path", "missing_argument")?;
    let content = req_str_arg(obj, "content", "missing_argument")?;
    if content.len() > MAX_WRITE_BYTES {
        return Err(crate::tool_spill::err_invalid("write_too_large"));
    }
    let (root, rel) = resolve(roots, path)?;
    let dir = open_root(&root)?;
    let before = match read_workspace_file_confined(&root, &rel, MAX_READ_FILE_BYTES, "missing") {
        Ok(bytes) => {
            let text = String::from_utf8(bytes)
                .map_err(|_| crate::tool_spill::err_invalid("invalid_utf8"))?;
            if !read_ledger.has_read(ids.0, path) {
                return Err(crate::tool_spill::err_stale_read("read_before_overwrite"));
            }
            let digest = bytes_blake3(text.as_bytes());
            read_ledger.check_fresh(ids.0, path, &digest)?;
            Some((text, digest))
        }
        Err(err) if err.key == DiagnosticKey::StorageNotFound => None,
        Err(err) => return Err(err),
    };
    let (after, after_digest) = ops::write_with_checkpoint(
        storage, roots, &root, &dir, ids, "write", &rel, before, content,
    )?;
    read_ledger.record(ids.0, path, &after_digest);
    Ok(after)
}

fn run_multi_edit(
    storage: &StorageHandle,
    read_ledger: &ReadLedger,
    roots: &[PathBuf],
    ids: (&str, Option<&str>, Option<&str>),
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let obj = args
        .as_object()
        .ok_or_else(|| crate::tool_spill::err_invalid("edit_shape"))?;
    let path = req_str_arg(obj, "path", "edit_shape")?;
    let raw_edits = req_array_arg(obj, "edits", "edit_shape")?;
    let mut edits = Vec::with_capacity(raw_edits.len().min(MAX_MULTI_EDITS));
    for item in raw_edits {
        let entry = item
            .as_object()
            .ok_or_else(|| crate::tool_spill::err_invalid("edit_shape"))?;
        edits.push(EditHunkArg {
            target: req_str_arg(entry, "target", "edit_shape")?,
            replacement: req_str_arg(entry, "replacement", "edit_shape")?,
        });
    }
    if edits.is_empty() || edits.len() > MAX_MULTI_EDITS {
        return Err(crate::tool_spill::err_invalid("edits_count"));
    }
    let (root, rel) = resolve(roots, path)?;
    let dir = open_root(&root)?;
    let (bytes, digest) =
        read_confined_fresh(read_ledger, ids.0, path, &root, &rel, "edit_not_found")?;
    let before =
        String::from_utf8(bytes).map_err(|_| crate::tool_spill::err_invalid("invalid_utf8"))?;
    let content = ops::apply_edits(&before, &edits)?;
    let (after, after_digest) = ops::write_with_checkpoint(
        storage,
        roots,
        &root,
        &dir,
        ids,
        "edit",
        &rel,
        Some((before, digest)),
        &content,
    )?;
    read_ledger.record(ids.0, path, &after_digest);
    Ok(after)
}

fn run_move(
    storage: &StorageHandle,
    read_ledger: &ReadLedger,
    roots: &[PathBuf],
    ids: (&str, Option<&str>, Option<&str>),
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let obj = args
        .as_object()
        .ok_or_else(|| crate::tool_spill::err_invalid("missing_argument"))?;
    let raw_from = req_str_arg(obj, "from", "missing_argument")?;
    let raw_to = req_str_arg(obj, "to", "missing_argument")?;
    let (root, from) = resolve(roots, raw_from)?;
    let (to_root, to) = resolve(roots, raw_to)?;
    if root != to_root || from.is_empty() || to.is_empty() {
        return Err(crate::tool_spill::err_invalid("move_paths"));
    }
    let dir = open_root(&root)?;
    require_regular_file(&dir, &from, "move_not_a_file", "move_not_a_file")?;
    let (bytes, digest) = read_confined_fresh(
        read_ledger,
        ids.0,
        raw_from,
        &root,
        &from,
        "move_not_a_file",
    )?;
    let out = ops::move_file(storage, roots, &root, &dir, ids, &from, &to, bytes, digest)?;
    read_ledger.invalidate_path(raw_from);
    read_ledger.invalidate_path(raw_to);
    Ok(out)
}

fn run_delete(
    storage: &StorageHandle,
    read_ledger: &ReadLedger,
    roots: &[PathBuf],
    ids: (&str, Option<&str>, Option<&str>),
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let obj = args
        .as_object()
        .ok_or_else(|| crate::tool_spill::err_invalid("missing_argument"))?;
    let path = req_str_arg(obj, "path", "missing_argument")?;
    let (root, rel) = resolve(roots, path)?;
    let dir = open_root(&root)?;
    require_regular_file(&dir, &rel, "delete_not_found", "delete_not_a_file")?;
    let (bytes, digest) = read_confined_fresh(read_ledger, ids.0, path, &root, &rel, "file_read")?;
    let out = ops::delete_file(storage, roots, &root, ids, &rel, bytes, digest)?;
    read_ledger.invalidate_path(path);
    Ok(out)
}

/// The workspace root a path names and the path inside it; secret files are refused.
fn resolve(roots: &[PathBuf], raw: &str) -> BistreResult<(PathBuf, String)> {
    let (root, rel) = crate::agent_context::resolve_workspace_path(roots, raw)
        .ok_or_else(|| crate::tool_spill::err_not_found("no_workspace"))?;
    let rel = rel.trim().trim_start_matches("./").to_owned();
    if !rel.is_empty() && is_forbidden_secret_path(&rel) {
        return Err(crate::tool_spill::err_tier("tier3_secret_path_blocked"));
    }
    Ok((root.to_path_buf(), rel))
}

pub(crate) fn open_root(root: &Path) -> BistreResult<Dir> {
    Dir::open_ambient_dir(root, ambient_authority())
        .map_err(|_| crate::tool_spill::err_not_found("workspace_open"))
}

pub(crate) fn create_parent(dir: &Dir, rel: &str) -> BistreResult<()> {
    if let Some(parent) = Path::new(rel)
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
    {
        dir.create_dir_all(parent)
            .map_err(|_| crate::tool_spill::err_internal("parent_create"))?;
    }
    Ok(())
}

/// Reads a confined file once, computes its `blake3` digest once, and checks `ReadLedger` freshness.
fn read_confined_fresh(
    ledger: &ReadLedger,
    scope: &str,
    raw: &str,
    root: &Path,
    rel: &str,
    not_found_detail: &'static str,
) -> BistreResult<(Vec<u8>, String)> {
    let bytes = read_workspace_file_confined(root, rel, MAX_READ_FILE_BYTES, not_found_detail)?;
    let digest = bytes_blake3(&bytes);
    ledger.check_fresh(scope, raw, &digest)?;
    Ok((bytes, digest))
}

pub(super) fn output(
    tool_name: &str,
    risk_tier: ToolRiskTier,
    summary: String,
    diff_text: Option<String>,
    checkpoint_id: Option<String>,
) -> ToolExecutionOutput {
    let mut out = ToolExecutionOutput::simple(tool_name, risk_tier, true, summary.clone(), summary);
    out.diff_text = diff_text;
    out.checkpoint_id = checkpoint_id;
    out
}

pub(super) fn save_checkpoint(
    storage: &StorageHandle,
    (thread_id, run_id, node_id): (&str, Option<&str>, Option<&str>),
    (roots, root, rel): (&[PathBuf], &Path, &str),
    before_digest: String,
    after_digest: String,
    bytes: Vec<u8>,
) -> BistreResult<bistre_protocol::WorkspaceCheckpointRecord> {
    let file_path = crate::agent_context::root_qualified_path(roots, root, rel);
    storage.save_workspace_checkpoint(
        thread_id.to_owned(),
        run_id.map(str::to_owned),
        node_id.map(str::to_owned),
        file_path,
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
        .map_err(|_| crate::tool_spill::err_not_found(not_found_detail))?;
    if meta.is_symlink() || !meta.is_file() {
        return Err(crate::tool_spill::err_invalid(not_file_detail));
    }
    Ok(())
}

#[cfg(test)]
#[path = "../fs_tools_tests.rs"]
mod tests;
