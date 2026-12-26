//! End-to-end agentic tool-calling loop, approval pausing, MCP schema deferral,
//! and output blob spilling (Spec 04 & Spec 06).

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use bistre_protocol::{
    BistreResult, EngineEvent, NodeRecord, ProviderDialect, ThreadMode, ToolRiskTier, TrustPreset,
};
use bistre_storage::StorageHandle;
use serde_json::{Value, json};
use tokio::sync::broadcast;

pub(crate) use crate::agent_approvals::{
    ApprovalKey, ApprovalMemory, PendingApprovalMap, ThreadAutoApprovals, deliver_tool_approval,
    pre_tool_hook_verdict, run_post_tool_hooks, wait_for_decision,
};
use crate::mcp::{McpDiscoveredTool, McpServerConfig};
use crate::replay_policy::StoredToolCall;
pub(crate) use crate::tool_batch::execute_tool_batch;
use crate::tool_spill::{err_invalid, err_not_found};
use crate::tools::{ReadLedger, ToolExecutionOutput, tool_web_fetch};
use crate::{context_breakdown::schema_name, engine_runs::StreamServices};

/// Spill threshold for persisted tool outputs (`32 KiB`).
pub(crate) const TOOL_OUTPUT_SPILL_BYTES: usize = 32 * 1024;

/// Maximum direct MCP tool schemas exposed before deferring the rest behind `mcp_schema`/`mcp_call`.
pub(crate) const MAX_DIRECT_MCP_TOOLS: usize = 6;
/// Consecutive tool failures that trip the loop safety breaker.
pub(crate) const MAX_CONSECUTIVE_TOOL_FAILURES: u32 = 4;

/// Per-tool user permission policy stored in `kv_meta["agent.tool_permissions"]`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ToolPermission {
    Allow,
    Ask,
    Off,
}

impl ToolPermission {
    fn parse(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "allow" | "auto" | "on" => Self::Allow,
            "off" | "deny" | "disabled" => Self::Off,
            _ => Self::Ask,
        }
    }
}

/// Active tools available for the current run step, ready for wire serialization and dispatch.
#[derive(Debug, Clone, Default)]
pub struct ActiveToolCatalog {
    /// Sorted canonical tool schemas `{ name, description, parameters }`.
    pub canonical_schemas: Vec<Value>,
    /// Lookup from exposed wire tool name -> `(McpServerConfig, remote_tool_name)`.
    pub mcp_dispatch: HashMap<String, (McpServerConfig, String)>,
    /// Deferred MCP schemas (exposed on demand via `mcp_schema` when > 6 MCP tools exist).
    pub deferred_mcp_schemas: HashMap<String, Value>,
    /// Cached MCP tools whose effective permission is `Off` (captured in the same SQLite pass).
    pub disabled_mcp_tools: Vec<(McpServerConfig, String)>,
    /// Resolved primary workspace root path if a workspace is bound.
    pub workspace_root: Option<PathBuf>,
    /// All bound workspace roots (primary first, followed by secondary folders).
    pub workspace_roots: Vec<PathBuf>,
    /// Source workspace roots for `.bistre/hooks.json` evaluation and approval lookup.
    /// Empty uses `workspace_roots`; worktree-backed subagents preserve parent roots here.
    pub hook_roots: Vec<PathBuf>,
    /// Per-tool user policy map (`tool_name -> ToolPermission`).
    pub permissions: HashMap<String, ToolPermission>,
    /// Effective trust preset.
    pub trust_preset: TrustPreset,
    /// Resolved web search endpoint (`None` when web search is disabled).
    pub web_search_endpoint: Option<String>,
    /// The permission map could not be read: only Tier-0 reads may run.
    pub policy_unreadable: bool,
    /// Read-only Plan mode: only Tier-0 reads may run, whatever tool the model calls
    /// Hiding write tools alone is insufficient; enforce read-only Plan mode at execution time (including shell and MCP calls).
    pub read_only: bool,
    /// When `true`, `canonical_schemas` is frozen for the run epoch and mid-run dynamic tool
    /// offers emit trailing availability notices instead of mutating the prefix tool array.
    pub manifest_frozen: bool,
    /// Short-lived, unforgeable per-turn capability token verified at the tool execution boundary.
    pub capability_token: Option<bistre_protocol::CapabilityToken>,
}

impl ActiveToolCatalog {
    /// Workspace roots to evaluate `.bistre/hooks.json` against (preserving source roots for worktrees).
    #[must_use]
    pub fn effective_hook_roots(&self) -> &[PathBuf] {
        if self.hook_roots.is_empty() {
            &self.workspace_roots
        } else {
            &self.hook_roots
        }
    }

    /// Deterministic canonical JSON string used for `ReplayContext::tools_hash` and token counting.
    pub fn canonical_json(&self) -> String {
        if self.canonical_schemas.is_empty() {
            String::new()
        } else {
            Value::Array(self.canonical_schemas.clone()).to_string()
        }
    }

    /// Tokens the sent tool schemas add to a request, counted schema by schema (the context
    /// breakdown's tool rows add up to exactly this).
    pub fn schema_tokens(&self, model: Option<&str>) -> u64 {
        #[cfg(test)]
        crate::engine::engine_runs_step_tests::note_schema_tokens_scan();
        self.canonical_schemas.iter().fold(0_u64, |acc, s| {
            acc.saturating_add(crate::context_breakdown::tool_schema_tokens(s, model))
        })
    }

    /// Formats `canonical_schemas` into the exact wire shape expected by `dialect`.
    pub fn wire_tools_for_dialect(&self, dialect: ProviderDialect) -> Vec<Value> {
        let anthropic_native_defer =
            dialect == ProviderDialect::Anthropic && !self.deferred_mcp_schemas.is_empty();
        let mut out: Vec<Value> = self
            .canonical_schemas
            .iter()
            .filter_map(|t| {
                let name = t.get("name")?.as_str()?;
                if anthropic_native_defer
                    && matches!(name, "mcp_search" | "mcp_schema" | "mcp_call")
                {
                    return None;
                }
                let desc = t.get("description").and_then(Value::as_str).unwrap_or_default();
                let params = t
                    .get("parameters")
                    .cloned()
                    .unwrap_or_else(|| json!({"type": "object", "properties": {}}));
                Some(match dialect {
                    ProviderDialect::OpenAi | ProviderDialect::GoogleGemini => {
                        json!({"type": "function", "name": name, "description": desc, "parameters": params})
                    }
                    ProviderDialect::Anthropic => {
                        json!({"name": name, "description": desc, "input_schema": params})
                    }
                    ProviderDialect::CustomOpenAi => json!({
                        "type": "function",
                        "function": {"name": name, "description": desc, "parameters": params}
                    }),
                    ProviderDialect::Unknown => return None,
                })
            })
            .collect();
        if anthropic_native_defer {
            out.extend(crate::context::mcp_defer::anthropic_deferred_mcp_tools(
                &self.deferred_mcp_schemas,
            ));
        }
        out
    }
}

/// The permission a tool answers to: the file tools share the Find files and Edit files
/// settings, so turning one off covers every tool that does the same thing.
pub(crate) fn permission_key(tool_name: &str) -> &str {
    match tool_name {
        "fs_list" => "glob",
        "write" | "fs_write" | "fs_multi_edit" | "fs_move" | "fs_delete" => "edit",
        "mcp_call" => "mcp",
        other => other,
    }
}

/// Combines optional permissions by returning the strictest setting:
/// `Off` > `Ask` > `None` (unspecified default) > `Allow`.
pub(crate) fn strictest_permission(
    a: Option<ToolPermission>,
    b: Option<ToolPermission>,
) -> Option<ToolPermission> {
    match (a, b) {
        (Some(ToolPermission::Off), _) | (_, Some(ToolPermission::Off)) => {
            Some(ToolPermission::Off)
        }
        (Some(ToolPermission::Ask), _) | (_, Some(ToolPermission::Ask)) => {
            Some(ToolPermission::Ask)
        }
        (None, _) | (_, None) => None,
        (Some(ToolPermission::Allow), Some(ToolPermission::Allow)) => Some(ToolPermission::Allow),
    }
}

/// Resolves the strictest effective permission across every capability required by `tool_name`.
/// Compound tools (`speculative_edit`) require `speculative_edit`, `edit`, and `shell`
/// (whenever `verify` commands are present or cannot be parsed cleanly).
pub(crate) fn resolve_compound_permission<S: std::hash::BuildHasher>(
    permissions: &HashMap<String, ToolPermission, S>,
    tool_name: &str,
    parsed_args: &Value,
) -> Option<ToolPermission> {
    if tool_name == "speculative_edit" {
        let mut perm = strictest_permission(
            permissions.get("speculative_edit").copied(),
            permissions.get("edit").copied(),
        );
        let needs_shell = match parsed_args.get("verify") {
            Some(Value::Array(checks)) => !checks.is_empty(),
            _ => true,
        };
        if needs_shell {
            perm = strictest_permission(perm, permissions.get("shell").copied());
        }
        return perm;
    }
    permissions.get(permission_key(tool_name)).copied()
}

/// Moving or deleting a file always asks (or uses this chat's grant), even when Edit files is
/// set to Allow; only the Unchained sandbox preset runs it unasked.
/// Fails closed if `speculative_edit` `operations` cannot be parsed cleanly.
pub(crate) fn always_asks(tool_name: &str, parsed_args: &Value) -> bool {
    if matches!(tool_name, "fs_move" | "fs_delete") {
        return true;
    }
    if tool_name == "speculative_edit" {
        return match parsed_args.get("operations").and_then(Value::as_array) {
            Some(ops) if !ops.is_empty() => ops
                .iter()
                .any(|op| matches!(op.get("op").and_then(Value::as_str), Some("delete") | None)),
            _ => true,
        };
    }
    false
}

fn insert_tool_permission(out: &mut HashMap<String, ToolPermission>, key: &str, raw: &str) {
    let perm = ToolPermission::parse(raw);
    out.insert(key.to_owned(), perm);
    let canonical = match key {
        "read_file" => "read",
        "edit_file" => "edit",
        "run_shell" => "shell",
        _ => return,
    };
    out.insert(canonical.to_owned(), perm);
}

/// Loads the per-tool permission map. A storage error or a value that is not a JSON object is
/// an error: the caller then blocks every tool except Tier-0 reads, so a tool the user
/// turned off never silently comes back.
pub(crate) fn load_tool_permissions(
    storage: &StorageHandle,
) -> BistreResult<HashMap<String, ToolPermission>> {
    let mut out = HashMap::new();
    let Some(raw) = storage
        .get_kv_meta("agent.tool_permissions")?
        .filter(|s| !s.trim().is_empty())
    else {
        return Ok(out);
    };
    let Ok(Value::Object(map)) = serde_json::from_str::<Value>(&raw) else {
        return Err(crate::tool_spill::err_approval(
            "tool_permissions_unreadable",
        ));
    };
    for (k, v) in &map {
        if let Some(s) = v.as_str() {
            insert_tool_permission(&mut out, k, s);
        }
    }
    Ok(out)
}

/// Tool-call arguments as a JSON object; an empty string means no arguments.
pub(crate) fn parse_tool_arguments(raw: &str) -> Option<Value> {
    if raw.trim().is_empty() {
        return Some(json!({}));
    }
    crate::ok_opt(serde_json::from_str::<Value>(raw)).filter(Value::is_object)
}

pub(crate) fn load_enabled_mcp_servers(storage: &StorageHandle) -> Vec<McpServerConfig> {
    let Ok(Some(raw)) = storage.get_kv_meta("agent.mcp_servers") else {
        return Vec::new();
    };
    let Ok(servers) = serde_json::from_str::<Vec<McpServerConfig>>(&raw) else {
        return Vec::new();
    };
    servers.into_iter().filter(|s| s.enabled).collect()
}

pub(crate) fn load_cached_mcp_tools(
    storage: &StorageHandle,
    server_id: &str,
) -> Vec<McpDiscoveredTool> {
    let Ok(Some(raw)) = storage.get_kv_meta(&format!("mcp.tools_cache:{server_id}")) else {
        return Vec::new();
    };
    serde_json::from_str::<Vec<McpDiscoveredTool>>(&raw).unwrap_or_else(|err| {
        tracing::warn!(%err, server_id, "malformed cached mcp tools json");
        Vec::new()
    })
}

#[cfg(test)]
pub(crate) use crate::mcp::agent_dispatch::resolve_mcp_tool_permission;

/// Adds the tools a turn offers from its own chat: `history_search`/`history_open` after a
/// summary, `goal_complete` while the chat has an open goal.
/// When `catalog.manifest_frozen` is `true`, never mutates `canonical_schemas` and returns
/// trailing availability notices instead so prompt caches and `tools_hash` stay invariant.
pub(crate) fn offer_turn_tools(
    catalog: &mut ActiveToolCatalog,
    storage: &StorageHandle,
    thread_id: &str,
    mode: ThreadMode,
    history: &[NodeRecord],
) -> Vec<String> {
    if !catalog.manifest_frozen {
        crate::history_recall::offer(catalog, history);
        crate::goal::offer(catalog, storage, thread_id, mode);
        return Vec::new();
    }
    crate::agent::prefix::offer_turn_tools_frozen(catalog, storage, thread_id, mode, history)
}

pub(crate) use crate::agent::prefix::offer_dynamic_turn_tools_impl as offer_dynamic_turn_tools;

fn apply_assistant_overrides(
    storage: &StorageHandle,
    thread_id: Option<&str>,
    permissions: &mut HashMap<String, ToolPermission>,
    policy_unreadable: &mut bool,
) -> Option<crate::assistant_tools::AssistantToolOverrides> {
    let overrides = crate::assistant_tools::load_thread_assistant_overrides(storage, thread_id)
        .unwrap_or_else(|err| {
            crate::events::warn_err(
                &err,
                "assistant tool overrides unreadable; only read-only tools run",
            );
            *policy_unreadable = true;
            None
        });
    if let Some(ov) = overrides.as_ref() {
        for (k, v) in &ov.tool_permissions {
            insert_tool_permission(permissions, k, v);
        }
    }
    overrides
}

/// Builds the active tool catalog for a run step from settings, workspace binding,
/// `agent.tool_permissions`, and enabled MCP servers (with automatic `mcp_schema` deferral past 6).
pub(crate) fn resolve_active_tool_catalog(
    storage: &StorageHandle,
    thread_id: Option<&str>,
    thread_mode: ThreadMode,
) -> BistreResult<ActiveToolCatalog> {
    let settings = storage.load_settings()?;
    let (mut permissions, mut policy_unreadable) = match load_tool_permissions(storage) {
        Ok(map) => (map, false),
        Err(err) => {
            crate::events::warn_err(
                &err,
                "tool permissions unreadable; only read-only tools run",
            );
            (HashMap::new(), true)
        }
    };
    let assistant_overrides =
        apply_assistant_overrides(storage, thread_id, &mut permissions, &mut policy_unreadable);
    let ov = assistant_overrides.as_ref();
    let effective_trust_preset = ov
        .and_then(|o| o.trust_preset)
        .unwrap_or(settings.trust_preset);
    if effective_trust_preset == TrustPreset::Off {
        return Ok(ActiveToolCatalog {
            trust_preset: TrustPreset::Off,
            permissions,
            policy_unreadable,
            ..ActiveToolCatalog::default()
        });
    }

    let workspace_roots = crate::agent_context::workspace_roots_for_with_override(
        storage,
        thread_id,
        ov.and_then(|o| o.workspace_root.as_deref()),
    );
    let workspace_root = workspace_roots.first().cloned();
    let web_search_endpoint = match ov.and_then(|o| o.web_search_endpoint.as_deref()) {
        Some(raw) => (!raw.trim().is_empty()).then(|| raw.trim().to_owned()),
        None => crate::agent_context::resolve_web_search_endpoint(storage)?,
    };

    let mut schemas = crate::utility_tools::collect_builtin_schemas(
        storage,
        thread_mode,
        workspace_root.is_some(),
        web_search_endpoint.is_some(),
        policy_unreadable,
        &permissions,
    );

    let mcp = crate::mcp::agent_dispatch::collect_mcp_catalog_entries(
        storage,
        &permissions,
        &mut schemas,
    );

    if workspace_root.is_some() && permissions.get("blob_grep") != Some(&ToolPermission::Off) {
        schemas.push(crate::tool_spill::blob_grep_schema());
    }
    bistre_protocol::sort_by_thin(&mut schemas, &mut |a, b| schema_name(a).cmp(schema_name(b)));

    Ok(ActiveToolCatalog {
        canonical_schemas: schemas,
        mcp_dispatch: mcp.dispatch,
        deferred_mcp_schemas: mcp.deferred,
        disabled_mcp_tools: mcp.disabled,
        workspace_root,
        workspace_roots,
        permissions,
        trust_preset: effective_trust_preset,
        web_search_endpoint,
        policy_unreadable,
        read_only: thread_mode == ThreadMode::Plan,
        ..ActiveToolCatalog::default()
    })
}

/// [`dispatch_single_tool`]; a `shell` call also streams its output to the timeline while it
/// runs, through a bounded channel the forwarder drains until the command ends. On Android,
/// `shell` routes through the opt-in Termux bridge (`HostActionBroker::execute_termux_shell`)
/// when `settings.termux_bridge_enabled` is true, failing closed otherwise.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit run context for the one tool-dispatch entry point."
)]
pub(crate) async fn dispatch_with_progress(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    catalog: &ActiveToolCatalog,
    helper: &crate::agent::spawn_subagent::HelperContext<'_, '_>,
    events_tx: &broadcast::Sender<EngineEvent>,
    thread_id: &str,
    run_id: &str,
    node_id: Option<&str>,
    call: &StoredToolCall,
    risk: ToolRiskTier,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let (policy_tool, _) =
        crate::mcp::agent_dispatch::effective_policy_tool(catalog, &call.name, args);
    let _verified = services.broker.verify_tool_capability(
        catalog,
        thread_id,
        run_id,
        policy_tool,
        risk,
        args,
        services.now_unix_ms(),
    )?;
    let result = if let Some(transport) = &services.tool_transport {
        transport
            .execute_tool(call, args, risk, helper.cancel_flag)
            .await
    } else {
        match call.name.as_str() {
            "computer_use" => {
                services
                    .host_actions
                    .execute(events_tx, helper.cancel_flag, thread_id, run_id, args)
                    .await
            }
            "spawn_subagent" => {
                Box::pin(crate::agent::spawn_subagent::dispatch_spawn_subagent(
                    storage, services, catalog, helper, events_tx, thread_id, run_id, args,
                ))
                .await
            }
            "todo" => {
                crate::tools::todo_tools::execute_todo_tool(storage, thread_id, node_id, args)
            }
            "task_control" => {
                crate::reactive_wakeup::dispatch_task_control(&services.bg_tasks, thread_id, args)
                    .await
            }
            crate::goal::GOAL_COMPLETE => {
                let out = crate::goal::dispatch(storage, thread_id, args)?;
                if let Ok(goal) = crate::goal::load(storage, thread_id) {
                    crate::goal::emit_goal_updated(events_tx, thread_id, goal.as_ref());
                }
                Ok(out)
            }
            "shell" => {
                super::shell_launch::dispatch_shell_tool(
                    storage, services, catalog, helper, events_tx, thread_id, run_id, node_id,
                    call, risk, args,
                )
                .await
            }
            _ => {
                let (cancel, _guard) =
                    crate::mcp::mcp_cancel::CancellationToken::from_cancel_flag(helper.cancel_flag);
                dispatch_single_tool(
                    storage, services, catalog, thread_id, run_id, node_id, &call.name, args, None,
                    &cancel,
                )
                .await
            }
        }
    };
    if let Some(rec) = &services.replay_recorder {
        let private_requests = crate::privacy_policy::load_private_requests_fail_closed(storage);
        let cancelled = helper.cancel_flag.load(std::sync::atomic::Ordering::SeqCst);
        crate::run_machine::wire_replay::record_tool_outcome(
            rec,
            call,
            args,
            risk,
            &result,
            cancelled,
            private_requests,
        );
    }
    result
}

#[expect(
    clippy::too_many_lines,
    reason = "Single flat tool-name router dispatching mcp_schema, MCP tools, web tools, and workspace tools."
)]
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit run context plus the optional shell progress channel (P21)."
)]
pub(crate) async fn dispatch_single_tool(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    catalog: &ActiveToolCatalog,
    thread_id: &str,
    run_id: &str,
    node_id: Option<&str>,
    tool_name: &str,
    args: &Value,
    progress: Option<tokio::sync::mpsc::Sender<Vec<u8>>>,
    cancel: &crate::mcp::mcp_cancel::CancellationToken,
) -> BistreResult<ToolExecutionOutput> {
    use crate::{agent_context as ac, tool_spill};
    let (policy_tool, _) =
        crate::mcp::agent_dispatch::effective_policy_tool(catalog, tool_name, args);
    let risk = if tool_name == "mcp_schema" {
        ToolRiskTier::Tier0ReadOnly
    } else {
        crate::tools::classify_tool_risk(tool_name, args)
    };
    let verified = services.broker.verify_tool_capability(
        catalog,
        thread_id,
        run_id,
        policy_tool,
        risk,
        args,
        services.now_unix_ms(),
    )?;
    if let Some((srv, remote)) = catalog.mcp_dispatch.get(tool_name) {
        return crate::mcp::agent_dispatch::invoke_mcp_tool(
            services, tool_name, srv, remote, args, cancel,
        )
        .await;
    }

    match tool_name {
        "mcp_search" => crate::context::mcp_defer::dispatch_mcp_search(catalog, args),
        "mcp_schema" => crate::mcp::agent_dispatch::dispatch_mcp_schema(catalog, args),
        "mcp_call" => {
            crate::mcp::agent_dispatch::dispatch_mcp_call(services, catalog, args, cancel).await
        }
        "web_fetch" => {
            tool_web_fetch(
                &services.web,
                req_str_arg(args, "url", "missing_url")?,
                &verified.claims().network_hosts,
            )
            .await
        }
        "web_search" => {
            let q = req_str_arg(args, "query", "missing_query")?;
            let max = ac::opt_usize(args, "max_results").unwrap_or(5);
            let ep = catalog
                .web_search_endpoint
                .as_deref()
                .ok_or_else(|| err_invalid("web_search_off"))?;
            crate::web_tools::tool_web_search_with_endpoint(
                &services.web,
                q,
                max,
                ep,
                &verified.claims().network_hosts,
            )
            .await
        }
        "skill_load" => crate::tools::skills::dispatch_skill_load(
            storage,
            &verified.claims().workspace_roots,
            Some(thread_id),
            args,
        ),
        "blob_grep" => {
            let (blob, pat) = (
                ac::req_str(args, "blob_id")?.to_owned(),
                ac::req_str(args, "pattern")?.to_owned(),
            );
            let (max, dir, tid) = (
                ac::opt_usize(args, "max_matches"),
                services.data_dir.clone(),
                thread_id.to_owned(),
            );
            crate::off_worker::blocking(move || {
                tool_spill::grep_thread_blob(&dir, &tid, &blob, &pat, max)
            })
            .await
        }
        "agent_memory" => ac::run_agent_memory(storage, thread_id, args),
        "diff" | "ask_user" | "exit_plan_mode" => {
            crate::utility_tools::dispatch(tool_name, args, catalog.read_only)
        }
        "history_search" | "history_open" => {
            crate::history_recall::dispatch(storage, thread_id, tool_name, args)
        }
        crate::context_prune::CONTEXT_PRUNE => {
            crate::context_prune::dispatch(storage, thread_id, args)
        }
        crate::goal::GOAL_COMPLETE => crate::goal::dispatch(storage, thread_id, args),
        "task_control" => {
            crate::reactive_wakeup::dispatch_task_control(&services.bg_tasks, thread_id, args).await
        }
        "speculative_edit" => {
            crate::tools::speculative_edit::run_speculative_edit(
                storage,
                &services.read_ledger,
                &verified.claims().workspace_roots,
                (thread_id, Some(run_id), node_id),
                args,
                cancel,
            )
            .await
        }
        "read" | "edit" | "write" | "grep" | "glob" | "shell" | "fs_list" | "fs_write"
        | "fs_multi_edit" | "fs_move" | "fs_delete" => {
            if tool_name == "read"
                && let Some(blob) = args
                    .get("path")
                    .and_then(Value::as_str)
                    .and_then(|p| p.trim().strip_prefix("blob:"))
                    .map(str::to_owned)
            {
                let (s, e) = (
                    ac::opt_usize(args, "start_line"),
                    ac::opt_usize(args, "end_line"),
                );
                let (dir, tid) = (services.data_dir.clone(), thread_id.to_owned());
                return crate::off_worker::blocking(move || {
                    tool_spill::read_thread_blob(&dir, &tid, &blob, s, e)
                })
                .await;
            }
            dispatch_workspace_builtin(
                storage,
                services,
                &verified.claims().workspace_roots,
                (thread_id, Some(run_id), node_id),
                (tool_name, args),
                progress,
            )
            .await
        }
        _ => Err(err_invalid("unknown_tool")),
    }
}

fn req_str_arg<'a>(args: &'a Value, key: &str, code: &'static str) -> BistreResult<&'a str> {
    args.get(key)
        .and_then(Value::as_str)
        .ok_or_else(|| err_invalid(code))
}

/// Extracts `command` and `timeout_secs` (default `60`) for shell execution.
pub(crate) fn parse_shell_args(args: &Value) -> BistreResult<(&str, u64)> {
    let cmd = req_str_arg(args, "command", "missing_command")?;
    let timeout = args
        .get("timeout_secs")
        .and_then(Value::as_u64)
        .unwrap_or(60);
    Ok((cmd, timeout))
}

/// Runs a workspace file tool on the blocking pool with owned handles.
pub(crate) async fn run_workspace_file_tool_blocking(
    storage: &Arc<StorageHandle>,
    read_ledger: &Arc<ReadLedger>,
    roots: Vec<PathBuf>,
    (thread_id, run_id, node_id): (&str, Option<&str>, Option<&str>),
    (tool_name, args, data_dir): (&str, &Value, Option<&Path>),
) -> BistreResult<ToolExecutionOutput> {
    let (storage, read_ledger) = (Arc::clone(storage), Arc::clone(read_ledger));
    let thread = thread_id.to_owned();
    let run = run_id.map(str::to_owned);
    let node = node_id.map(str::to_owned);
    let name = tool_name.to_owned();
    let args = args.clone();
    let data_dir = data_dir.map(Path::to_path_buf);
    crate::off_worker::blocking(move || {
        let ctx = crate::agent_context::WorkspaceToolRun {
            storage: &storage,
            read_ledger: &read_ledger,
            roots: &roots,
            thread_id: &thread,
            run_id: run.as_deref(),
            node_id: node.as_deref(),
            data_dir: data_dir.as_deref(),
        };
        crate::agent_context::run_workspace_file_tool(&ctx, &name, &args)
    })
    .await
}

/// Workspace tools. `shell` is async already; the file tools (`read`, `edit`, `grep`, `glob`)
/// walk and read the disk synchronously, so they run on the blocking pool and a large
/// repository never stalls the async workers.
async fn dispatch_workspace_builtin(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    verified_roots: &[PathBuf],
    ids: (&str, Option<&str>, Option<&str>),
    (tool_name, args): (&str, &Value),
    progress: Option<tokio::sync::mpsc::Sender<Vec<u8>>>,
) -> BistreResult<ToolExecutionOutput> {
    let root_path = verified_roots
        .first()
        .map(PathBuf::as_path)
        .ok_or_else(|| err_not_found("no_workspace"))?;
    if tool_name == "shell" {
        let (cmd, timeout) = parse_shell_args(args)?;
        return crate::tools::tool_shell_with_progress(root_path, cmd, timeout, progress).await;
    }
    let roots = verified_roots.to_vec();
    run_workspace_file_tool_blocking(
        storage,
        &services.read_ledger,
        roots,
        ids,
        (tool_name, args, Some(&services.data_dir)),
    )
    .await
}

#[cfg(test)]
#[path = "agent_tools_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "approval_flow_tests.rs"]
mod approval_flow_tests;
