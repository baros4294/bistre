//! Agent workspace context injection (`AGENTS.md` / `CLAUDE.md`, skills index, saved memory),
//! multiple workspace roots, web-search endpoint resolution, and harness tools (`skill_load`,
//! `agent_memory`).

use std::path::{Path, PathBuf};

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, ThreadMode, ToolRiskTier, TrustPreset,
};
use bistre_storage::{MemoryAccessScope, StorageHandle};
use serde_json::Value;

use crate::{
    skills,
    tools::{ReadLedger, ToolExecutionOutput, file_digest, tool_glob, tool_grep},
};

const MAX_SAVED_MEMORY_BYTES: usize = 8 * 1024;

/// Loads all configured workspace roots (`agent.workspace_folders`, ensuring `agent.workspace_root`
/// is first when set). Deduplicates by path string.
pub(crate) fn load_workspace_roots(storage: &StorageHandle) -> Vec<PathBuf> {
    let mut roots: Vec<PathBuf> = Vec::new();
    let mut push_unique = |raw: &str| {
        let clean = raw.trim();
        if clean.is_empty() || crate::net::is_windows_unc_path(clean) {
            return;
        }
        let pb = PathBuf::from(clean);
        if !roots.iter().any(|r| r == &pb) {
            roots.push(pb);
        }
    };
    if let Some(primary) = crate::events::ok_or_warn(
        storage.get_kv_meta("agent.workspace_root"),
        "primary workspace root unreadable",
    )
    .flatten()
    {
        push_unique(&primary);
    }
    if let Some(raw_list) = crate::events::ok_or_warn(
        storage.get_kv_meta("agent.workspace_folders"),
        "workspace folders list unreadable",
    )
    .flatten()
    {
        match serde_json::from_str::<Value>(&raw_list) {
            Ok(Value::Array(items)) => {
                for item in items.iter().filter_map(Value::as_str) {
                    push_unique(item);
                }
            }
            Ok(_) => tracing::warn!(
                key = DiagnosticKey::InvalidInput.as_key(),
                "workspace folders kv_meta is not a JSON array"
            ),
            Err(err) => tracing::warn!(
                key = DiagnosticKey::InvalidInput.as_key(),
                %err,
                "workspace folders kv_meta contains invalid JSON"
            ),
        }
    }
    roots
}

/// Resolves the target workspace root and relative path for a workspace file tool when
/// multiple folders are mounted. If `rel_path` starts with `<root_name>/` matching a secondary
/// root's folder name, routes inside that root; otherwise uses the primary root.
pub(crate) fn resolve_workspace_path<'a>(
    roots: &'a [PathBuf],
    raw_path: &'a str,
) -> Option<(&'a Path, &'a str)> {
    let primary = roots.first()?;
    let trimmed = raw_path.trim().trim_start_matches("./");
    if roots.len() > 1
        && let Some((head, tail)) = trimmed.split_once(['/', '\\'])
        && !tail.is_empty()
    {
        for root in roots.iter().skip(1) {
            if root
                .file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|name| name == head)
            {
                return Some((root.as_path(), tail));
            }
        }
    }
    Some((primary.as_path(), raw_path))
}

/// Resolves the active web-search setting from `kv_meta["agent.web_search"]`.
/// Returns `None` when web search is explicitly turned off (`""`), or `Some(endpoint)`
/// (`"auto"`, `"searxng:<url>"`, `"duckduckgo"`, or a custom `http(s)` URL).
pub(crate) fn resolve_web_search_endpoint(storage: &StorageHandle) -> BistreResult<Option<String>> {
    let Some(raw) = storage.get_kv_meta("agent.web_search")? else {
        return Ok(None);
    };
    let clean = raw.trim();
    Ok((!clean.is_empty()).then(|| clean.to_owned()))
}

/// Builds the full search URL for `endpoint` (`"duckduckgo"` or custom `http(s)` URL) with
/// percent-encoded `encoded_query`.
pub(crate) fn build_web_search_url(endpoint: &str, encoded_query: &str) -> BistreResult<String> {
    let clean = endpoint.trim();
    if clean.is_empty() || clean.eq_ignore_ascii_case("duckduckgo") {
        return Ok(format!(
            "https://html.duckduckgo.com/html/?q={encoded_query}"
        ));
    }
    let parsed = reqwest::Url::parse(clean)
        .map_err(|_| crate::tool_spill::err_invalid("invalid_search_endpoint"))?;
    if !matches!(parsed.scheme(), "http" | "https") {
        return Err(crate::tool_spill::err_invalid("invalid_search_endpoint"));
    }
    if clean.contains("{query}") {
        return Ok(clean.replace("{query}", encoded_query));
    }
    let sep = if clean.contains('?') { '&' } else { '?' };
    Ok(format!("{clean}{sep}q={encoded_query}"))
}

fn truncate_utf8(mut text: String, max_bytes: usize) -> String {
    if text.len() <= max_bytes {
        return text;
    }
    let cut = text.floor_char_boundary(max_bytes);
    text.truncate(cut);
    text.push_str("\n[...truncated...]");
    text
}

fn effective_trust_preset_for_thread(storage: &StorageHandle, thread_id: &str) -> TrustPreset {
    let assistant_overrides =
        match crate::assistant_tools::load_thread_assistant_overrides(storage, Some(thread_id)) {
            Ok(ov) => ov,
            Err(err) => {
                crate::events::warn_err(
                    &err,
                    "assistant tool overrides unreadable; skipping workspace context",
                );
                None
            }
        };
    assistant_overrides
        .as_ref()
        .and_then(|ov| ov.trust_preset)
        .or_else(|| match storage.load_settings() {
            Ok(s) => Some(s.trust_preset),
            Err(err) => {
                tracing::warn!(key = err.key.as_key(), "settings unreadable; tools off");
                None
            }
        })
        .unwrap_or(TrustPreset::Off)
}

fn append_prompt_section(prompt: &mut String, section: &str) {
    if section.is_empty() {
        return;
    }
    if !prompt.trim().is_empty() {
        prompt.push_str("\n\n");
    }
    prompt.push_str(section);
}

fn append_harness_prompt(mode: ThreadMode, roots: &[PathBuf], prompt: &mut String) {
    if roots.is_empty() {
        return;
    }
    let harness = crate::harness_prompt::build_harness_prompt(
        mode,
        roots,
        crate::process_util::preferred_shell(),
    );
    append_prompt_section(prompt, &harness);
}

/// Returns `true` when any bound workspace folder contains at least one indexed `SKILL.md`.
pub(crate) fn workspace_has_any_skills(storage: &StorageHandle) -> bool {
    load_workspace_roots(storage)
        .iter()
        .any(|r| !skills::discover_workspace_skills(r).is_empty())
}

/// Appends static layered instructions (user-global + workspace root, even when `TrustPreset::Off`),
/// harness prompt + skills index (when tools are active), and saved memory entries to `prompt`.
pub(crate) fn append_agent_prompt_context(
    storage: &StorageHandle,
    thread_id: &str,
    mode: ThreadMode,
    prompt: &mut String,
) {
    let home = crate::rules::resolve_user_home_dir();
    append_agent_prompt_context_with_home(storage, thread_id, mode, prompt, home.as_deref());
}

/// The folders a chat's tools work in: an assistant's workspace folder override when set,
/// else the folders the app has open.
pub(crate) fn workspace_roots_for_with_override(
    storage: &StorageHandle,
    _thread_id: Option<&str>,
    assistant_workspace_root: Option<&str>,
) -> Vec<PathBuf> {
    if let Some(root) = crate::assistant_tools::sanitize_workspace_root(assistant_workspace_root) {
        return vec![root];
    }
    load_workspace_roots(storage)
}

/// The folders a chat's tools work in: an assistant's workspace folder override when set,
/// else the folders the app has open.
pub(crate) fn workspace_roots_for(
    storage: &StorageHandle,
    thread_id: Option<&str>,
) -> Vec<PathBuf> {
    let assistant_root =
        match crate::assistant_tools::load_thread_assistant_overrides(storage, thread_id) {
            Ok(Some(ov)) => ov.workspace_root,
            Ok(None) => None,
            Err(err) => {
                crate::events::warn_err(
                    &err,
                    "assistant tool overrides unreadable; skipping workspace folders",
                );
                return Vec::new();
            }
        };
    workspace_roots_for_with_override(storage, thread_id, assistant_root.as_deref())
}

/// Same as [`append_agent_prompt_context`] with an explicit `home_dir` for deterministic testing.
pub(crate) fn append_agent_prompt_context_with_home(
    storage: &StorageHandle,
    thread_id: &str,
    mode: ThreadMode,
    prompt: &mut String,
    home_dir: Option<&Path>,
) {
    #[cfg(test)]
    crate::engine::engine_runs_step_tests::note_append_agent_prompt_context();
    let tools_on = effective_trust_preset_for_thread(storage, thread_id) != TrustPreset::Off;
    let roots = workspace_roots_for(storage, Some(thread_id));
    if tools_on {
        append_harness_prompt(mode, &roots, prompt);
    }
    let static_instr = crate::rules::build_static_instructions_block(storage, &roots, home_dir);
    append_prompt_section(prompt, &static_instr);

    if tools_on {
        let skills_section = crate::context::skills::build_skills_index_section(
            storage, &roots, thread_id, home_dir,
        );
        append_prompt_section(prompt, &skills_section);
    }

    let project_id = resolve_thread_project(storage, thread_id);
    let access = MemoryAccessScope::new(thread_id, project_id.as_deref());
    if let Some(entries) = crate::events::ok_or_warn(
        storage.list_memory_entries_scoped(None, &access),
        "saved memory entries unavailable for prompt context",
    ) && !entries.is_empty()
    {
        let mem = entries
            .iter()
            .map(|e| format!("- {}: {}", e.key, e.content.trim()))
            .collect::<Vec<_>>()
            .join("\n");
        let bounded = truncate_utf8(format!("[Saved memory]\n{mem}\n"), MAX_SAVED_MEMORY_BYTES);
        append_prompt_section(prompt, &bounded);
    }
}

pub(crate) use crate::agent::prefix::{saved_memory_delta_section, snapshot_saved_memory_entries};

/// JSON schema for the `skill_load` built-in tool.
pub(crate) fn skill_load_schema() -> Value {
    serde_json::from_str(r#"{"name":"skill_load","description":"Load the full instructions of an indexed SKILL.md by opaque slug (preferred) or confined path.","parameters":{"type":"object","properties":{"slug":{"type":"string","description":"Opaque skill slug from the skills index (e.g. ws0:review, app:helper, user:audit)."},"path":{"type":"string","description":"Optional confined path or opaque slug."}}}}"#).unwrap_or(Value::Null)
}

/// JSON schema for the `agent_memory` built-in tool.
pub(crate) fn agent_memory_schema() -> Value {
    serde_json::from_str(r#"{"name":"agent_memory","description":"List, search, save, or delete persistent memory notes across thread, project, or global scope.","parameters":{"type":"object","properties":{"action":{"type":"string","enum":["list","search","save","delete"]},"query":{"type":"string","description":"Full-text search query for action='search'."},"scope":{"type":"string","enum":["thread","project","global"],"description":"Memory scope (default: global)."},"key":{"type":"string"},"content":{"type":"string"},"id":{"type":"string"},"pinned":{"type":"boolean"},"rejected_approach":{"type":"boolean","description":"Tag this memory entry as a rejected approach so future turns avoid repeating it."}},"required":["action"]}}"#).unwrap_or(Value::Null)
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
        items
            .iter()
            .map(|m| format!("[{}] ({}) {}: {}", m.id, m.scope, m.key, m.content))
            .collect::<Vec<_>>()
            .join("\n")
    };
    ok_tool_output(
        "agent_memory",
        ToolRiskTier::Tier0ReadOnly,
        format!("{verb} {} memory entries", items.len()),
        output_text,
    )
}

pub(crate) fn resolve_thread_project(_storage: &StorageHandle, _thread_id: &str) -> Option<String> {
    None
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
    let scope_opt = args
        .get("scope")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| matches!(*s, "thread" | "project" | "global"));
    let project_id = resolve_thread_project(storage, thread_id);
    let access = MemoryAccessScope::new(thread_id, project_id.as_deref());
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
        "save" => {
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
            let scope = scope_opt.unwrap_or("global");
            let scope_id = match scope {
                "thread" => thread_id.to_owned(),
                "project" => access
                    .project_id
                    .map(str::to_owned)
                    .ok_or_else(|| crate::tool_spill::err_invalid("thread_project_not_assigned"))?,
                _ => "default".to_owned(),
            };
            let saved = storage.upsert_memory_entry_scoped(
                &access,
                bistre_protocol::MemoryEntryRecord {
                    id: opt_trimmed(args, "id").unwrap_or_default().to_owned(),
                    scope: scope.to_owned(),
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
                format!("Saved memory `{}` ({scope})", saved.key),
                format!(
                    "Saved memory entry {} ({}, scope={scope}).",
                    saved.id, saved.key
                ),
            ))
        }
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
                run_fs("fs_multi_edit")?
            } else {
                let raw_rel = req_str(args, "path")?;
                let (root, rel) =
                    resolve_workspace_path(roots, raw_rel).unwrap_or((primary, raw_rel));
                crate::tools::run_workspace_edit(
                    storage,
                    read_ledger,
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

/// Reads an optional non-negative integer JSON argument as `usize`, logging overflow.
pub(crate) fn opt_usize(args: &Value, key: &str) -> Option<usize> {
    let raw = args.get(key).and_then(Value::as_u64)?;
    crate::events::ok_or_log(usize::try_from(raw), |err| {
        tracing::debug!(key, %err, "integer argument out of usize range");
    })
}

#[cfg(test)]
mod tests {
    use super::{build_web_search_url, load_workspace_roots};
    use bistre_storage::StorageHandle;
    use std::path::PathBuf;

    #[test]
    fn build_web_search_url_supports_ddg_and_custom_templates()
    -> Result<(), Box<dyn std::error::Error>> {
        let u = build_web_search_url;
        assert_eq!(
            u("duckduckgo", "rust+sqlite")?,
            "https://html.duckduckgo.com/html/?q=rust+sqlite"
        );
        assert_eq!(
            u("https://search.example/api?fmt=json", "rust")?,
            "https://search.example/api?fmt=json&q=rust"
        );
        assert_eq!(
            u("https://search.example/q/{query}/json", "rust")?,
            "https://search.example/q/rust/json"
        );
        assert!(u("file:///etc/passwd", "x").is_err());
        Ok(())
    }

    #[test]
    fn load_workspace_roots_deduplicates_and_handles_bad_json()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
        storage.set_kv_meta("agent.workspace_root".to_owned(), "/ws/primary".to_owned())?;
        storage.set_kv_meta(
            "agent.workspace_folders".to_owned(),
            r#"["/ws/primary", "/ws/secondary", 42]"#.to_owned(),
        )?;
        assert_eq!(
            load_workspace_roots(&storage),
            vec![PathBuf::from("/ws/primary"), PathBuf::from("/ws/secondary")]
        );
        storage.set_kv_meta("agent.workspace_folders".to_owned(), "not-json".to_owned())?;
        assert_eq!(
            load_workspace_roots(&storage),
            vec![PathBuf::from("/ws/primary")]
        );
        Ok(())
    }
}
