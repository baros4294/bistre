//! Workspace file tools beyond `read`/`edit` (Spec 04): `fs_list`, `fs_write`, `fs_multi_edit`,
//! `fs_move`, and `fs_delete`. Every path goes through a `cap_std` `Dir` opened on the workspace
//! root, so no tool reaches outside it. Every change saves a rewind checkpoint before it touches
//! the disk, and a whole-file overwrite needs a fresh read of that file first.

use std::{
    borrow::Cow,
    path::{Path, PathBuf},
    sync::LazyLock,
    time::Instant,
};

use bistre_crypto::fs_confinement::{is_path_reparse_or_symlink, unlink_confined_file};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, ToolRiskTier};
use bistre_storage::StorageHandle;
use cap_std::ambient_authority;
use cap_std::fs::Dir;
use serde_json::Value;

use crate::tools::secret_paths::{
    atomic_write_in_workspace, ensure_target_absent, read_workspace_file_confined,
    rename_with_rollback, verify_no_reparse_ancestors, verify_workspace_target_writable,
};
use crate::tools::{
    MAX_READ_FILE_BYTES, ReadLedger, ToolExecutionOutput, apply_replacement_with_mode,
    bytes_blake3, compute_unified_diff, is_forbidden_secret_path,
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

static WRITE_SCHEMA: LazyLock<Value> = LazyLock::new(|| {
    crate::tools::parse_schema(
        r#"{"name":"write","description":"Create or overwrite a workspace file (creates parent folders, saves rewind checkpoint).","parameters":{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"}},"required":["path","content"]}}"#,
    )
});

static EXTRA_MANAGE_SCHEMAS: LazyLock<Vec<Value>> = LazyLock::new(|| {
    [
        r#"{"name":"fs_delete","description":"Delete one workspace file (saves rewind checkpoint).","parameters":{"type":"object","properties":{"path":{"type":"string"}},"required":["path"]}}"#,
        r#"{"name":"fs_move","description":"Move or rename one workspace file without overwriting.","parameters":{"type":"object","properties":{"from":{"type":"string"},"to":{"type":"string"}},"required":["from","to"]}}"#,
    ]
    .into_iter()
    .map(crate::tools::parse_schema)
    .collect()
});

/// Exposes `write` when writes are enabled (replaces `fs_write` in the hot catalog while keeping
/// `fs_write`, `fs_multi_edit`, `fs_list`, `fs_move`, and `fs_delete` dispatch handlers).
pub(crate) fn schemas(include_write_tools: bool) -> Vec<Value> {
    if !include_write_tools {
        return Vec::new();
    }
    vec![WRITE_SCHEMA.clone()]
}

/// Optional `fs_move` and `fs_delete` schemas for environments without shell or explicit opt-in.
pub(crate) fn extra_manage_schemas() -> Vec<Value> {
    EXTRA_MANAGE_SCHEMAS.clone()
}

/// Lists one folder inside `workspace_root` (used by both `read` on a directory and `fs_list`).
pub(crate) fn list_dir_at(workspace_root: &Path, rel: &str) -> BistreResult<ToolExecutionOutput> {
    let dir = open_root(workspace_root)?;
    let clean = rel.trim().trim_start_matches("./");
    if !clean.is_empty() && is_forbidden_secret_path(clean) {
        return Err(crate::tool_spill::err_tier("tier3_secret_path_blocked"));
    }
    list(workspace_root, &dir, clean)
}

fn req_arg<'a>(args: &'a Value, key: &str) -> BistreResult<&'a str> {
    args.get(key)
        .and_then(Value::as_str)
        .ok_or_else(|| crate::tool_spill::err_invalid("missing_argument"))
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
    let (before, content): (Option<(String, String)>, Cow<'_, str>) =
        if tool_name == "fs_multi_edit" {
            let edits = args
                .get("edits")
                .and_then(Value::as_array)
                .filter(|e| !e.is_empty() && e.len() <= MAX_MULTI_EDITS)
                .ok_or_else(|| crate::tool_spill::err_invalid("edits_count"))?;
            let (bytes, digest) =
                read_confined_fresh(read_ledger, ids.0, raw, &root, &rel, "edit_not_found")?;
            let before = String::from_utf8(bytes)
                .map_err(|_| crate::tool_spill::err_invalid("invalid_utf8"))?;
            let text = apply_edits(&before, edits)?;
            (Some((before, digest)), Cow::Owned(text))
        } else {
            let content = req_arg(args, "content")?;
            if content.len() > MAX_WRITE_BYTES {
                return Err(crate::tool_spill::err_invalid("write_too_large"));
            }
            let before =
                match read_workspace_file_confined(&root, &rel, MAX_READ_FILE_BYTES, "missing") {
                    Ok(bytes) => {
                        let text = String::from_utf8(bytes)
                            .map_err(|_| crate::tool_spill::err_invalid("invalid_utf8"))?;
                        if !read_ledger.has_read(ids.0, raw) {
                            return Err(crate::tool_spill::err_stale_read("read_before_overwrite"));
                        }
                        let digest = bytes_blake3(text.as_bytes());
                        read_ledger.check_fresh(ids.0, raw, &digest)?;
                        Some((text, digest))
                    }
                    Err(err) if err.key == DiagnosticKey::StorageNotFound => None,
                    Err(err) => return Err(err),
                };
            (before, Cow::Borrowed(content))
        };
    let (after, after_digest) = write_with_checkpoint(
        storage, roots, &root, &dir, ids, tool_name, &rel, before, &content,
    )?;
    read_ledger.record(ids.0, raw, &after_digest);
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
                return Err(crate::tool_spill::err_invalid("move_paths"));
            }
            let dir = open_root(&root)?;
            require_regular_file(&dir, &from, "move_not_a_file", "move_not_a_file")?;
            let (bytes, digest) = read_confined_fresh(
                read_ledger,
                thread_id,
                raw_from,
                &root,
                &from,
                "move_not_a_file",
            )?;
            move_file(storage, roots, &root, &dir, ids, &from, &to, bytes, digest)?
        }
        "fs_delete" => {
            let raw = req_arg(args, "path")?;
            let (root, rel) = resolve(roots, raw)?;
            let dir = open_root(&root)?;
            require_regular_file(&dir, &rel, "delete_not_found", "delete_not_a_file")?;
            let (bytes, digest) =
                read_confined_fresh(read_ledger, thread_id, raw, &root, &rel, "file_read")?;
            delete_file(storage, roots, &root, ids, &rel, bytes, digest)?
        }
        _ => {
            return Err(crate::tool_spill::err_invalid("unknown_tool"));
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

fn output(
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
        "fs_list",
        ToolRiskTier::Tier0ReadOnly,
        format!("listed {label} ({shown} entries)"),
        None,
        None,
    );
    out.output_text = crate::tools::untrusted::wrap_untrusted(&format!("fs_list:{label}"), &text);
    Ok(out)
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

/// Applies every edit in order to an in-memory copy; any failed edit fails them all.
fn apply_edits(before: &str, edits: &[Value]) -> BistreResult<String> {
    let mut text = before.to_owned();
    for (index, edit) in edits.iter().enumerate() {
        let target = edit.get("target").and_then(Value::as_str);
        let replacement = edit.get("replacement").and_then(Value::as_str);
        let (Some(target), Some(replacement)) = (target, replacement) else {
            return Err(crate::tool_spill::err_invalid("edit_shape"));
        };
        text = apply_replacement_with_mode(&text, target, replacement, false).map_err(|err| {
            let detail = err.detail_code.unwrap_or_default();
            BistreError::with_detail(err.key, format!("edit={index};{detail}"))
        })?;
    }
    Ok(text)
}

fn save_checkpoint(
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

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit workspace root, dir handle, thread/run ids, and before/after payloads for atomic checkpointed write."
)]
fn write_with_checkpoint(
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
fn move_file(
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

fn delete_file(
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

#[cfg(test)]
#[path = "fs_tools_tests.rs"]
mod tests;
