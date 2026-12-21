//! Static-prefix MCP tool dispatch (`mcp_schema` + `mcp_call`) so deferred MCP tools remain
//! callable without mutating `ActiveToolCatalog::canonical_schemas` mid-thread (`3B-P0-1`, `D2-2`).

use std::collections::HashMap;
use std::time::Instant;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, ToolRiskTier};
use serde_json::{Value, json};

use crate::agent_tools::{ActiveToolCatalog, ToolPermission};
use crate::engine_runs::StreamServices;
use crate::mcp::{McpCallRequest, McpServerConfig};
use crate::tools::ToolExecutionOutput;

/// Permission key for a whole MCP server in `agent.tool_permissions`.
pub(crate) fn mcp_server_permission_key(server_id: &str) -> String {
    format!("mcp_server:{server_id}")
}

/// Permission key for a single MCP tool in `agent.tool_permissions`.
pub(crate) fn mcp_tool_permission_key(server_id: &str, remote_tool_name: &str) -> String {
    format!("mcp_tool:{server_id}:{remote_tool_name}")
}

/// Resolves an MCP tool's effective permission in three deterministic tiers:
/// 1. Exact tool override (`mcp_tool:<server_id>:<tool_name>` or legacy exposed wire name)
/// 2. Server-level override (`mcp_server:<server_id>`)
/// 3. Global `mcp` default
pub(crate) fn resolve_mcp_tool_permission(
    permissions: &HashMap<String, ToolPermission>,
    server_id: &str,
    remote_tool_name: &str,
    exposed_name: &str,
) -> Option<ToolPermission> {
    permissions
        .get(&mcp_tool_permission_key(server_id, remote_tool_name))
        .or_else(|| permissions.get(exposed_name))
        .or_else(|| permissions.get(&mcp_server_permission_key(server_id)))
        .or_else(|| permissions.get("mcp"))
        .copied()
}

/// Builds the static `mcp_schema` and `mcp_call` schemas emitted whenever any MCP tools are
/// deferred past `MAX_DIRECT_MCP_TOOLS` (`3B-P0-1`).
pub(crate) fn deferred_mcp_meta_schemas(deferred: &HashMap<String, Value>) -> Vec<Value> {
    if deferred.is_empty() {
        return Vec::new();
    }
    let mut names: Vec<&str> = deferred.keys().map(String::as_str).collect();
    names.sort_unstable();
    let listed = names.join(", ");
    vec![
        json!({
            "name": "mcp_schema",
            "description": format!(
                "Inspect the full parameter schema for deferred MCP tools before calling them. Available deferred tools: {listed}"
            ),
            "parameters": {
                "type": "object",
                "properties": {
                    "tool_name": { "type": "string", "description": "Deferred MCP wire name (e.g. mcp__server__tool) or remote tool name when paired with server_id." },
                    "server_id": { "type": "string", "description": "Optional MCP server ID when inspecting by (server_id, tool_name)." }
                },
                "required": ["tool_name"]
            }
        }),
        json!({
            "name": "mcp_call",
            "description": format!(
                "Call any enabled MCP tool (including deferred tools) without changing the active tool schema prefix. Pass either {{\"tool\": \"mcp__...\", \"arguments\": {{...}}}} or {{\"server_id\": \"...\", \"tool_name\": \"...\", \"arguments\": {{...}}}}. Deferred tools: {listed}"
            ),
            "parameters": {
                "type": "object",
                "properties": {
                    "tool": { "type": "string", "description": "Exposed MCP wire tool name (e.g. mcp__server__tool)." },
                    "server_id": { "type": "string", "description": "MCP server ID when calling by (server_id, tool_name)." },
                    "tool_name": { "type": "string", "description": "Remote MCP tool name when paired with server_id." },
                    "arguments": { "type": "object", "description": "JSON object of arguments for the target MCP tool." }
                }
            }
        }),
    ]
}

/// Inspects a deferred (or direct) MCP tool's sanitized schema by exposed wire name or
/// `(server_id, tool_name)`.
pub(crate) fn dispatch_mcp_schema(
    catalog: &ActiveToolCatalog,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let server_id = args
        .get("server_id")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let wanted = args
        .get("tool_name")
        .or_else(|| args.get("tool"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| BistreError::new(DiagnosticKey::InvalidInput))?;
    let resolved_name = if let Some(sid) = server_id {
        find_exposed_by_server_and_tool(catalog, sid, wanted).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::StorageNotFound, "unknown_mcp_tool")
        })?
    } else {
        wanted
    };
    let schema = catalog
        .deferred_mcp_schemas
        .get(resolved_name)
        .or_else(|| {
            catalog
                .canonical_schemas
                .iter()
                .find(|s| s.get("name").and_then(Value::as_str) == Some(resolved_name))
        })
        .ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::StorageNotFound, "unknown_mcp_tool")
        })?;
    Ok(ToolExecutionOutput {
        tool_name: "mcp_schema".to_owned(),
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        ok: true,
        summary: format!("Loaded schema for {resolved_name}"),
        output_text: serde_json::to_string_pretty(schema).unwrap_or_else(|_| schema.to_string()),
        diff_text: None,
        checkpoint_id: None,
        duration_ms: 0,
        media_attachments: Vec::new(),
    })
}

/// Resolves the effective user permission for a tool call, applying the three-tier MCP
/// resolver (`tool` -> `server` -> global `mcp`) for both direct MCP calls and deferred
/// `mcp_call` invocations before approval checks run.
pub(crate) fn resolve_call_permission(
    catalog: &ActiveToolCatalog,
    tool_name: &str,
    parsed_args: &Value,
) -> Option<ToolPermission> {
    if let Some((srv, remote_name)) = catalog.mcp_dispatch.get(tool_name) {
        return resolve_mcp_tool_permission(&catalog.permissions, &srv.id, remote_name, tool_name);
    }
    if tool_name != "mcp_call" {
        return catalog
            .permissions
            .get(crate::agent_tools::permission_key(tool_name))
            .copied();
    }
    if let Ok((exposed, srv, remote_name)) = resolve_mcp_call_target(catalog, parsed_args) {
        return resolve_mcp_tool_permission(&catalog.permissions, &srv.id, remote_name, exposed);
    }
    let arg_str = |k| {
        parsed_args
            .get(k)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
    };
    if let (Some(sid), Some(tname)) = (arg_str("server_id"), arg_str("tool_name")) {
        let exposed = crate::mcp::sanitize::exposed_mcp_tool_name(sid, tname);
        return resolve_mcp_tool_permission(&catalog.permissions, sid, tname, &exposed);
    }
    arg_str("tool")
        .and_then(|t| catalog.permissions.get(t))
        .or_else(|| catalog.permissions.get("mcp"))
        .copied()
}

/// Resolves the effective tool name and explicit permission for policy/approval/hook checks,
/// unwrapping `mcp_call` to its inner exposed MCP wire tool name when resolvable (`R2-E7`).
pub(crate) fn effective_policy_tool<'a>(
    catalog: &'a ActiveToolCatalog,
    raw_name: &'a str,
    args: &Value,
) -> (&'a str, Option<ToolPermission>) {
    let tool_name = if raw_name == "mcp_call" {
        match resolve_mcp_call_target(catalog, args) {
            Ok((exposed, _, _)) => exposed,
            Err(err) => {
                tracing::debug!(
                    key = err.key.as_key(),
                    "failed to resolve mcp_call target for policy check"
                );
                raw_name
            }
        }
    } else {
        raw_name
    };
    let perm = resolve_call_permission(catalog, raw_name, args);
    (tool_name, perm)
}

/// Dispatches `mcp_call` against any enabled direct or deferred MCP tool without altering
/// `catalog.canonical_schemas` (`3B-P0-1`).
pub(crate) async fn dispatch_mcp_call(
    services: &StreamServices,
    catalog: &ActiveToolCatalog,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let (exposed, srv, remote_name) = resolve_mcp_call_target(catalog, args)?;
    if resolve_mcp_tool_permission(&catalog.permissions, &srv.id, remote_name, exposed)
        == Some(ToolPermission::Off)
    {
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolTierBlocked,
            "mcp_tool_disabled",
        ));
    }
    let inner_args = match args.get("arguments") {
        None | Some(Value::Null) => json!({}),
        Some(v @ Value::Object(_)) => v.clone(),
        Some(_) => {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "mcp_call_arguments_must_be_object",
            ));
        }
    };
    invoke_mcp_tool(services, exposed, srv, remote_name, &inner_args).await
}

/// Executes one resolved MCP tool call using vault-backed stdio env overlays and OAuth 2.1 /
/// Bearer HTTP authorization (`A-001`, `D2-5`).
pub(crate) async fn invoke_mcp_tool(
    services: &StreamServices,
    tool_label: &str,
    srv: &McpServerConfig,
    remote_name: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let started = Instant::now();
    let req = McpCallRequest {
        tool_name: remote_name,
        arguments: args,
        data_dir: Some(&services.data_dir),
    };
    let out =
        crate::mcp::call_mcp_tool_rich_with_vault(&services.mcp_http, srv, &services.vault, &req)
            .await?;
    Ok(ToolExecutionOutput {
        tool_name: tool_label.to_owned(),
        risk_tier: ToolRiskTier::Tier2ExternalSideEffect,
        ok: !out.is_error,
        summary: format!("{} ({})", remote_name, srv.name),
        output_text: crate::mcp_era::wrap_mcp_result(&srv.name, remote_name, &out.text),
        diff_text: None,
        checkpoint_id: None,
        duration_ms: i64::try_from(started.elapsed().as_millis()).unwrap_or(0),
        media_attachments: out.media_attachments,
    })
}

fn find_exposed_by_server_and_tool<'a>(
    catalog: &'a ActiveToolCatalog,
    server_id: &str,
    remote_tool: &str,
) -> Option<&'a str> {
    let mut matches: Vec<&str> = catalog
        .mcp_dispatch
        .iter()
        .filter(|(_, (srv, remote))| srv.id == server_id && remote == remote_tool)
        .map(|(exposed, _)| exposed.as_str())
        .collect();
    matches.sort_unstable();
    matches.first().copied()
}

pub(crate) fn resolve_mcp_call_target<'a>(
    catalog: &'a ActiveToolCatalog,
    args: &Value,
) -> BistreResult<(&'a str, &'a McpServerConfig, &'a str)> {
    if let Some(exposed) = args
        .get("tool")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        let (key, (srv, remote)) =
            catalog.mcp_dispatch.get_key_value(exposed).ok_or_else(|| {
                BistreError::with_detail(DiagnosticKey::StorageNotFound, "unknown_mcp_tool")
            })?;
        return Ok((key.as_str(), srv, remote.as_str()));
    }
    let server_id = args
        .get("server_id")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let tool_name = args
        .get("tool_name")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    if let (Some(sid), Some(tname)) = (server_id, tool_name) {
        let exposed = find_exposed_by_server_and_tool(catalog, sid, tname).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::StorageNotFound, "unknown_mcp_tool")
        })?;
        let (key, (srv, remote)) =
            catalog.mcp_dispatch.get_key_value(exposed).ok_or_else(|| {
                BistreError::with_detail(DiagnosticKey::StorageNotFound, "unknown_mcp_tool")
            })?;
        return Ok((key.as_str(), srv, remote.as_str()));
    }
    Err(BistreError::with_detail(
        DiagnosticKey::InvalidInput,
        "mcp_call_target_missing",
    ))
}

/// Accumulator for bounded per-server MCP tool usage rows in context breakdowns.
pub(crate) struct McpUsageSink<'a> {
    pub(crate) servers: &'a mut Vec<crate::context_breakdown::McpServerUsage>,
    pub(crate) truncated: &'a mut bool,
    pub(crate) listed: usize,
    pub(crate) max_servers: usize,
    pub(crate) max_tools: usize,
}

impl McpUsageSink<'_> {
    /// Inserts one MCP tool row into `servers` (respecting `max_servers` / `max_tools`).
    pub(crate) fn push(
        &mut self,
        srv: &McpServerConfig,
        tool: crate::context_breakdown::McpToolUsage,
    ) -> bool {
        if self.listed >= self.max_tools {
            *self.truncated = true;
            return false;
        }
        let server = if let Some(s) = self.servers.iter_mut().find(|s| s.server_id == srv.id) {
            s
        } else {
            if self.servers.len() >= self.max_servers {
                *self.truncated = true;
                return false;
            }
            self.servers.push(crate::context_breakdown::McpServerUsage {
                server_id: srv.id.clone(),
                label: srv.name.clone(),
                tools: Vec::new(),
            });
            let Some(last) = self.servers.last_mut() else {
                return false;
            };
            last
        };
        server.tools.push(tool);
        self.listed += 1;
        true
    }
}

/// Appends cached MCP tools whose effective permission is `Off` with zero tokens so the
/// composer context panel can display and re-enable them without adding prompt tokens.
pub(crate) fn append_disabled_mcp_tools(
    storage: &bistre_storage::StorageHandle,
    catalog: &ActiveToolCatalog,
    sink: &mut McpUsageSink<'_>,
) {
    if catalog.trust_preset == bistre_protocol::TrustPreset::Off {
        return;
    }
    for srv in crate::agent_tools::load_enabled_mcp_servers(storage) {
        let mut tools = crate::agent_tools::load_cached_mcp_tools(storage, &srv.id);
        tools.sort_by(|a, b| a.name.cmp(&b.name));
        for def in tools {
            let exposed = crate::mcp::sanitize::exposed_mcp_tool_name(&srv.id, &def.name);
            if catalog.mcp_dispatch.contains_key(&exposed) {
                continue;
            }
            if !sink.push(
                &srv,
                crate::context_breakdown::McpToolUsage {
                    name: def.name,
                    tokens: 0,
                    deferred: false,
                    disabled: true,
                },
            ) {
                return;
            }
        }
    }
}
