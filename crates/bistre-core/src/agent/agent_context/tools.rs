//! Cached schemas for `skill_load` and `agent_memory`, memory tool execution, and
//! multi-root workspace file tool dispatch.

#[cfg(feature = "desktop-host")]
use std::path::{Path, PathBuf};
use std::sync::LazyLock;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, MemoryScopeKind, ToolRiskTier};
use bistre_storage::{MemoryAccessScope, StorageHandle};
use serde_json::Value;

#[cfg(feature = "desktop-host")]
use super::resolve_workspace_path;
use crate::agent_tools::WireFunctionDef;
use crate::tools::ToolExecutionOutput;
#[cfg(feature = "desktop-host")]
use crate::tools::{ReadLedger, file_digest, tool_glob, tool_grep};

#[cfg(feature = "desktop-host")]
static SKILL_LOAD_SCHEMA: LazyLock<WireFunctionDef> = LazyLock::new(|| {
    crate::tools::parse_tool_def(
        "skill_load",
        "Load the full instructions of an indexed SKILL.md by opaque slug (preferred) or confined path.",
        r#"{"type":"object","properties":{"slug":{"type":"string","description":"Opaque skill slug from the skills index (e.g. ws0:review, app:helper, user:audit)."},"path":{"type":"string","description":"Optional confined path or opaque slug."}}}"#,
    )
});

static AGENT_MEMORY_SCHEMA: LazyLock<WireFunctionDef> = LazyLock::new(|| {
    crate::tools::parse_tool_def(
        "agent_memory",
        "List, search, save, or delete persistent memory notes across thread, workspace, or global scope.",
        r#"{"type":"object","properties":{"action":{"type":"string","enum":["list","search","save","delete"]},"query":{"type":"string","description":"Full-text search query for action='search'."},"scope":{"type":"string","enum":["thread","workspace","global"],"description":"Memory scope (default: global)."},"key":{"type":"string"},"content":{"type":"string"},"id":{"type":"string"},"pinned":{"type":"boolean"},"rejected_approach":{"type":"boolean","description":"Tag this memory entry as a rejected approach so future turns avoid repeating it."}},"required":["action"]}"#,
    )
});

/// Tool definition for the `skill_load` built-in tool.
#[cfg(feature = "desktop-host")]
pub(crate) fn skill_load_schema() -> WireFunctionDef {
    SKILL_LOAD_SCHEMA.clone()
}

/// Tool definition for the `agent_memory` built-in tool.
pub(crate) fn agent_memory_schema() -> WireFunctionDef {
    AGENT_MEMORY_SCHEMA.clone()
}

fn ok_tool_output(
    tool_name: &str,
    risk_tier: ToolRiskTier,
    summary: String,
    output_text: String,
) -> ToolExecutionOutput {
    ToolExecutionOutput::simple(tool_name, risk_tier, true, summary, output_text)
}

fn opt_trimmed<'a>(args: &'a Value, key: &str) -> Option<&'a str> {
    args.get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

fn req_trimmed<'a>(args: &'a Value, key: &str) -> BistreResult<&'a str> {
    opt_trimmed(args, key).ok_or_else(|| BistreError::new(DiagnosticKey::InvalidInput))
}

fn format_memory_entries(
    items: &[bistre_protocol::MemoryEntryRecord],
    empty_msg: &str,
    verb: &str,
) -> ToolExecutionOutput {
    let output_text = if items.is_empty() {
        empty_msg.to_owned()
    } else {
        let body = items
            .iter()
            .map(|m| format!("[{}] ({}) {}: {}", m.id, m.scope, m.key, m.content))
            .collect::<Vec<_>>()
            .join("\n");
        crate::tools::untrusted::wrap_untrusted("saved_memory", &body)
    };
    ok_tool_output(
        "agent_memory",
        ToolRiskTier::Tier0ReadOnly,
        format!("{verb} {} memory entries", items.len()),
        output_text,
    )
}

pub(crate) fn resolve_thread_workspace(storage: &StorageHandle, thread_id: &str) -> Option<String> {
    crate::events::ok_or_warn(
        storage.get_thread(thread_id),
        "thread workspace unavailable for memory scope",
    )
    .flatten()
    .map(|t| t.workspace_id)
}

fn parse_memory_scope(args: &Value) -> BistreResult<Option<MemoryScopeKind>> {
    let Some(raw) = args.get("scope").filter(|v| !v.is_null()) else {
        return Ok(None);
    };
    match raw.as_str().map(str::trim) {
        Some("thread") => Ok(Some(MemoryScopeKind::Thread)),
        Some("workspace") => Ok(Some(MemoryScopeKind::Workspace)),
        Some("global") => Ok(Some(MemoryScopeKind::Global)),
        _ => Err(crate::tool_spill::err_invalid("invalid_memory_scope")),
    }
}

fn save_agent_memory(
    storage: &StorageHandle,
    thread_id: &str,
    access: &MemoryAccessScope<'_>,
    scope_kind: Option<MemoryScopeKind>,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let key = req_trimmed(args, "key")?;
    let raw_content = req_trimmed(args, "content")?;
    let rejected = args
        .get("rejected_approach")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let content = if rejected && !raw_content.starts_with("[rejected_approach]") {
        format!("[rejected_approach] {raw_content}")
    } else {
        raw_content.to_owned()
    };
    let scope = scope_kind.unwrap_or(MemoryScopeKind::Global);
    let scope_id = match scope {
        MemoryScopeKind::Thread => thread_id.to_owned(),
        MemoryScopeKind::Workspace => access
            .workspace_id
            .map(str::to_owned)
            .ok_or_else(|| crate::tool_spill::err_invalid("thread_workspace_not_assigned"))?,
        MemoryScopeKind::Global => "default".to_owned(),
    };
    let scope_str = scope.as_str();
    let saved = storage.upsert_memory_entry_scoped(
        access,
        bistre_protocol::MemoryEntryRecord {
            id: opt_trimmed(args, "id").unwrap_or_default().to_owned(),
            scope: scope_str.to_owned(),
            scope_id,
            key: key.to_owned(),
            content,
            source_thread_id: Some(thread_id.to_owned()),
            pinned: args.get("pinned").and_then(Value::as_bool).unwrap_or(false),
            updated_at_ms: 0,
        },
    )?;
    Ok(ok_tool_output(
        "agent_memory",
        ToolRiskTier::Tier1ReversibleEdit,
        format!("Saved memory `{}` ({scope_str})", saved.key),
        format!(
            "Saved memory entry {} ({}, scope={scope_str}).",
            saved.id, saved.key
        ),
    ))
}

/// Executes `agent_memory` (`list`, `search`, `save`, or `delete`) against SQLite `memory_entries`.
pub(crate) fn run_agent_memory(
    storage: &StorageHandle,
    thread_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let action = args
        .get("action")
        .and_then(Value::as_str)
        .unwrap_or("list")
        .trim();
    let scope_kind = parse_memory_scope(args)?;
    let scope_opt = scope_kind.map(MemoryScopeKind::as_str);
    let workspace_id = resolve_thread_workspace(storage, thread_id);
    let access = MemoryAccessScope::new(thread_id, workspace_id.as_deref());
    match action {
        "list" => Ok(format_memory_entries(
            &storage.list_memory_entries_scoped(scope_opt, &access)?,
            "(no saved memory entries)",
            "Listed",
        )),
        "search" => {
            let q = req_trimmed(args, "query")?;
            let items = storage.search_memory_entries_scoped(q, scope_opt, &access, 12)?;
            Ok(format_memory_entries(
                &items,
                "(no matching memory entries)",
                "Matched",
            ))
        }
        "save" => save_agent_memory(storage, thread_id, &access, scope_kind, args),
        "delete" => {
            let id = req_trimmed(args, "id")?;
            storage.delete_memory_entry_scoped(id.to_owned(), &access)?;
            Ok(ok_tool_output(
                "agent_memory",
                ToolRiskTier::Tier1ReversibleEdit,
                format!("Deleted memory `{id}`"),
                format!("Deleted memory entry {id}."),
            ))
        }
        _ => Err(crate::tool_spill::err_invalid("invalid_memory_action")),
    }
}

/// Execution context for one workspace file tool invocation.
#[cfg(feature = "desktop-host")]
pub(crate) struct WorkspaceToolRun<'a> {
    pub(crate) storage: &'a StorageHandle,
    pub(crate) read_ledger: &'a ReadLedger,
    pub(crate) roots: &'a [PathBuf],
    pub(crate) thread_id: &'a str,
    pub(crate) run_id: Option<&'a str>,
    pub(crate) node_id: Option<&'a str>,
    pub(crate) data_dir: Option<&'a Path>,
}

pub(crate) fn req_str<'a>(args: &'a Value, key: &str) -> BistreResult<&'a str> {
    args.get(key)
        .and_then(Value::as_str)
        .ok_or_else(|| BistreError::new(DiagnosticKey::InvalidInput))
}

/// Executes workspace file tools (`read`, `edit`, `grep`, `glob`) across one or more mounted
/// workspace roots (`agent.workspace_folders`), preserving `cap-std` confinement per root.
#[cfg(feature = "desktop-host")]
pub(crate) fn run_workspace_file_tool(
    ctx: &WorkspaceToolRun<'_>,
    tool_name: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let (storage, read_ledger, roots) = (ctx.storage, ctx.read_ledger, ctx.roots);
    let (thread_id, run_id, node_id) = (ctx.thread_id, ctx.run_id, ctx.node_id);
    let (ids, data_dir) = ((thread_id, run_id, node_id), ctx.data_dir);
    let primary = roots
        .first()
        .ok_or_else(|| crate::tool_spill::err_not_found("no_workspace"))?;
    let run_fs = |n| crate::fs_tools::run(storage, read_ledger, roots, ids, n, args);
    let mut out = match tool_name {
        "read" => {
            let raw_rel = req_str(args, "path")?;
            let (root, rel) = resolve_workspace_path(roots, raw_rel).unwrap_or((primary, raw_rel));
            let (start, end) = (opt_usize(args, "start_line"), opt_usize(args, "end_line"));
            let out = crate::tools::tool_read_with_media(root, rel, start, end, data_dir)?;
            if out.media_attachments.is_empty()
                && let Ok(digest) = file_digest(root, rel)
            {
                read_ledger.record(thread_id, raw_rel, &digest);
            }
            out
        }
        "edit" => {
            if args.get("edits").is_some_and(Value::is_array) {
                run_fs("edit")?
            } else {
                let raw_rel = req_str(args, "path")?;
                let (root, rel) =
                    resolve_workspace_path(roots, raw_rel).unwrap_or((primary, raw_rel));
                crate::tools::run_workspace_edit(
                    storage,
                    read_ledger,
                    roots,
                    root,
                    thread_id,
                    run_id,
                    node_id,
                    raw_rel,
                    rel,
                    args,
                )?
            }
        }
        "write" => run_fs("write")?,
        "grep" => {
            let pattern = req_str(args, "pattern")?;
            if let Some(sub) = args.get("subpath").and_then(Value::as_str) {
                let (root, rel) = resolve_workspace_path(roots, sub).unwrap_or((primary, sub));
                tool_grep(root, pattern, Some(rel))?
            } else {
                tool_grep(primary, pattern, None)?
            }
        }
        "glob" => {
            let pattern = req_str(args, "pattern")?;
            let (root, pat) = resolve_workspace_path(roots, pattern).unwrap_or((primary, pattern));
            tool_glob(root, pat)?
        }
        name if crate::fs_tools::FS_TOOL_NAMES.contains(&name) => run_fs(name)?,
        _ => {
            return Err(crate::tool_spill::err_invalid("unknown_tool"));
        }
    };
    crate::rules::append_lazy_rules_for_tool(storage, roots, thread_id, tool_name, args, &mut out);
    Ok(out)
}

#[cfg(not(feature = "desktop-host"))]
pub(crate) fn run_workspace_file_tool_unsupported() -> BistreResult<ToolExecutionOutput> {
    Err(crate::tool_spill::err_invalid(
        "workspace_tools_unsupported",
    ))
}

/// Reads an optional non-negative integer JSON argument as `usize`, logging overflow.
pub(crate) fn opt_usize(args: &Value, key: &str) -> Option<usize> {
    let raw = args.get(key).and_then(Value::as_u64)?;
    crate::events::ok_or_log(usize::try_from(raw), |err| {
        tracing::debug!(key, %err, "integer argument out of usize range");
    })
}
