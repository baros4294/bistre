//! End-to-end agentic tool-calling loop, approval pausing, MCP schema deferral,
//! and output blob spilling (Spec 04 & Spec 06).

mod dispatch;

use std::collections::HashMap;
use std::path::PathBuf;

use bistre_protocol::{BistreResult, NodeRecord, ProviderDialect, ThreadMode, TrustPreset};
use bistre_storage::StorageHandle;
use serde_json::{Value, json};

pub(crate) use crate::agent_approvals::{
    ApprovalKey, ApprovalMemory, PendingApprovalMap, ThreadAutoApprovals, deliver_tool_approval,
    wait_for_decision,
};
#[cfg(feature = "desktop-host")]
pub(crate) use crate::agent_approvals::{pre_tool_hook_verdict, run_post_tool_hooks};
use crate::context_breakdown::schema_name;
use crate::mcp::{McpDiscoveredTool, McpServerConfig};
#[cfg(test)]
pub(crate) use crate::tool_batch::execute_tool_batch;
pub(crate) use crate::tool_batch::execute_tool_batch_from_parent;
#[cfg(any(test, feature = "desktop-host"))]
pub(crate) use dispatch::dispatch_single_tool;
pub(crate) use dispatch::dispatch_with_progress;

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
    /// Read-only Plan mode: only Tier-0 reads may run, whatever tool the model calls.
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
            match serde_json::to_string(&self.canonical_schemas) {
                Ok(encoded) => encoded,
                Err(err) => {
                    tracing::warn!(%err, "failed to serialize canonical tool schemas");
                    String::new()
                }
            }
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
            out.extend(
                crate::context::mcp_defer::anthropic_deferred_mcp_tools(&self.deferred_mcp_schemas)
                    .into_iter()
                    .filter_map(|tool| crate::ok_opt(serde_json::to_value(tool))),
            );
        }
        out
    }
}

/// The permission a tool answers to: the file tools share the Find files and Edit files
/// settings, so turning one off covers every tool that does the same thing.
pub(crate) fn permission_key(tool_name: &str) -> &str {
    match tool_name {
        "write" | "fs_move" | "fs_delete" => "edit",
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
    out.insert(key.to_owned(), ToolPermission::parse(raw));
}

#[derive(serde::Deserialize)]
#[serde(transparent)]
struct BorrowedStr<'a>(#[serde(borrow)] std::borrow::Cow<'a, str>);

struct ToolPermissionsMap(HashMap<String, ToolPermission>);

impl<'de> serde::Deserialize<'de> for ToolPermissionsMap {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct PermissionsVisitor;
        impl<'de> serde::de::Visitor<'de> for PermissionsVisitor {
            type Value = ToolPermissionsMap;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a JSON object mapping tool names to permission strings")
            }
            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<Self::Value, A::Error> {
                let mut out = HashMap::new();
                while let Some((key, raw_val)) =
                    map.next_entry::<String, &serde_json::value::RawValue>()?
                {
                    let s = raw_val.get().trim();
                    if s.starts_with('"')
                        && let Ok(val) = serde_json::from_str::<BorrowedStr<'_>>(s)
                    {
                        insert_tool_permission(&mut out, &key, val.0.as_ref());
                    }
                }
                Ok(ToolPermissionsMap(out))
            }
        }
        deserializer.deserialize_map(PermissionsVisitor)
    }
}

/// Loads the per-tool permission map. A storage error or a value that is not a JSON object is
/// an error: the caller then blocks every tool except Tier-0 reads, so a tool the user
/// turned off never silently comes back.
pub(crate) fn load_tool_permissions(
    storage: &StorageHandle,
) -> BistreResult<HashMap<String, ToolPermission>> {
    let Some(raw) = storage
        .get_kv_meta("agent.tool_permissions")?
        .filter(|s| !s.trim().is_empty())
    else {
        return Ok(HashMap::new());
    };
    serde_json::from_str::<ToolPermissionsMap>(&raw)
        .map(|parsed| parsed.0)
        .map_err(|_| crate::tool_spill::err_approval("tool_permissions_unreadable"))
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

#[cfg(test)]
#[path = "../agent_tools_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "../approval_flow_tests.rs"]
mod approval_flow_tests;
