//! Static-prefix MCP tool dispatch (`mcp_schema` + `mcp_call`) so deferred MCP tools remain
//! callable without mutating `ActiveToolCatalog::canonical_schemas` mid-thread (`3B-P0-1`, `D2-2`).

use std::collections::HashMap;
use std::sync::LazyLock;
use std::time::Instant;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, ToolRiskTier};
use serde_json::{Map, Value};

use crate::agent_tools::{ActiveToolCatalog, ToolPermission, WireFunctionDef, WireSchema};
use crate::context_breakdown::{McpServerUsage, McpToolUsage};
use crate::engine_runs::StreamServices;
use crate::invalid_input;
use crate::mcp::{McpCallRequest, McpServerConfig};
use crate::tool_spill::err_not_found;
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

static MCP_SCHEMA_PARAMS: LazyLock<WireSchema> = LazyLock::new(|| {
    crate::tools::parse_wire_schema(
        r#"{"type":"object","properties":{"tool_name":{"type":"string","description":"Deferred MCP wire name (e.g. mcp__server__tool) or remote tool name when paired with server_id."},"server_id":{"type":"string","description":"Optional MCP server ID when inspecting by (server_id, tool_name)."}},"required":["tool_name"]}"#,
    )
});

static MCP_CALL_SCHEMA: LazyLock<WireFunctionDef> = LazyLock::new(|| {
    crate::tools::parse_tool_def(
        "mcp_call",
        r#"Call any enabled MCP tool (including deferred tools discovered via mcp_search or mcp_schema) without changing the active tool schema prefix. Pass either {"tool": "mcp__...", "arguments": {...}} or {"server_id": "...", "tool_name": "...", "arguments": {...}}."#,
        r#"{"type":"object","properties":{"tool":{"type":"string","description":"Exposed MCP wire tool name (e.g. mcp__server__tool)."},"server_id":{"type":"string","description":"MCP server ID when calling by (server_id, tool_name)."},"tool_name":{"type":"string","description":"Remote MCP tool name when paired with server_id."},"arguments":{"type":"object","description":"JSON object of arguments for the target MCP tool."}}}"#,
    )
});

/// Builds the static `mcp_search`, `mcp_schema`, and `mcp_call` definitions emitted whenever any
/// MCP tools are deferred past `MAX_DIRECT_MCP_TOOLS`. Deferred tool names are listed once in
/// `mcp_schema` (never duplicated in `mcp_call`).
pub(crate) fn deferred_mcp_meta_schemas(
    deferred: &HashMap<String, WireFunctionDef>,
) -> Vec<WireFunctionDef> {
    if deferred.is_empty() {
        return Vec::new();
    }
    let mut names: Vec<&str> = deferred.keys().map(String::as_str).collect();
    names.sort_unstable();
    let listed = names.join(", ");
    vec![
        crate::context::mcp_defer::mcp_search_schema(),
        WireFunctionDef::new(
            "mcp_schema",
            format!(
                "Inspect the full parameter schema for deferred MCP tools before calling them. Available deferred tools: {listed}"
            ),
            MCP_SCHEMA_PARAMS.clone(),
        ),
        MCP_CALL_SCHEMA.clone(),
    ]
}

fn trimmed_arg<'a>(args: &'a Value, key: &str) -> Option<&'a str> {
    args.get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

fn unknown_mcp_tool() -> BistreError {
    err_not_found("unknown_mcp_tool")
}

/// Inspects a deferred (or direct) MCP tool's sanitized schema by exposed wire name or
/// `(server_id, tool_name)`.
pub(crate) fn dispatch_mcp_schema(
    catalog: &ActiveToolCatalog,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let wanted = trimmed_arg(args, "tool_name")
        .or_else(|| trimmed_arg(args, "tool"))
        .ok_or_else(|| BistreError::new(DiagnosticKey::InvalidInput))?;
    let name = match trimmed_arg(args, "server_id") {
        Some(sid) => {
            find_exposed_by_server_and_tool(catalog, sid, wanted).ok_or_else(unknown_mcp_tool)?
        }
        None => wanted,
    };
    let schema = catalog
        .deferred_mcp_schemas
        .get(name)
        .or_else(|| {
            catalog
                .canonical_schemas
                .iter()
                .find(|s| crate::context_breakdown::schema_name(s) == name)
        })
        .ok_or_else(unknown_mcp_tool)?;
    let server_name = catalog
        .mcp_dispatch
        .get(name)
        .map_or("mcp", |(srv, _)| srv.name.as_str());
    let compact = serde_json::to_string(schema)
        .map_err(|_| crate::tool_spill::err_internal("mcp_schema_encode"))?;
    Ok(ToolExecutionOutput::readonly(
        "mcp_schema",
        format!("Loaded schema for {name}"),
        crate::mcp_era::wrap_mcp_result(server_name, name, &compact),
    )
    .already_framed())
}

/// Resolves the effective user permission for a tool call, applying the three-tier MCP
/// resolver (`tool` -> `server` -> global `mcp`) for both direct MCP calls and deferred
/// `mcp_call` invocations before approval checks run.
pub(crate) fn resolve_call_permission(
    catalog: &ActiveToolCatalog,
    tool_name: &str,
    parsed_args: &Value,
) -> Option<ToolPermission> {
    if let Some((srv, remote)) = catalog.mcp_dispatch.get(tool_name) {
        return resolve_mcp_tool_permission(&catalog.permissions, &srv.id, remote, tool_name);
    }
    if tool_name != "mcp_call" {
        return crate::agent_tools::resolve_compound_permission(
            &catalog.permissions,
            tool_name,
            parsed_args,
        );
    }
    if let Ok((exposed, srv, remote)) = resolve_mcp_call_target(catalog, parsed_args) {
        return resolve_mcp_tool_permission(&catalog.permissions, &srv.id, remote, exposed);
    }
    if let (Some(sid), Some(tname)) = (
        trimmed_arg(parsed_args, "server_id"),
        trimmed_arg(parsed_args, "tool_name"),
    ) {
        let exposed = crate::mcp::sanitize::exposed_mcp_tool_name(sid, tname);
        return resolve_mcp_tool_permission(&catalog.permissions, sid, tname, &exposed);
    }
    trimmed_arg(parsed_args, "tool")
        .and_then(|t| catalog.permissions.get(t))
        .or_else(|| catalog.permissions.get("mcp"))
        .copied()
}

/// Resolves the effective tool name and explicit permission for policy/approval/hook checks,
/// unwrapping `mcp_call` to its inner exposed MCP wire tool name when resolvable.
pub(crate) fn effective_policy_tool<'a>(
    catalog: &'a ActiveToolCatalog,
    raw_name: &'a str,
    args: &Value,
) -> (&'a str, Option<ToolPermission>) {
    let tool_name = if raw_name == "mcp_call" {
        resolve_mcp_call_target(catalog, args).map_or_else(
            |err| {
                crate::events::debug_err(
                    &err,
                    "failed to resolve mcp_call target for policy check",
                );
                raw_name
            },
            |(exposed, _, _)| exposed,
        )
    } else {
        raw_name
    };
    (tool_name, resolve_call_permission(catalog, raw_name, args))
}

/// Dispatches `mcp_call` against any enabled direct or deferred MCP tool without altering
/// `catalog.canonical_schemas` (`3B-P0-1`).
pub(crate) async fn dispatch_mcp_call(
    services: &StreamServices,
    catalog: &ActiveToolCatalog,
    args: &Value,
    cancel: &crate::mcp::mcp_cancel::CancellationToken,
) -> BistreResult<ToolExecutionOutput> {
    let (exposed, srv, remote) = resolve_mcp_call_target(catalog, args)?;
    if resolve_mcp_tool_permission(&catalog.permissions, &srv.id, remote, exposed)
        == Some(ToolPermission::Off)
    {
        return Err(crate::tool_spill::err_tier("mcp_tool_disabled"));
    }
    let inner_args = match args.get("arguments") {
        None | Some(Value::Null) => Value::Object(Map::new()),
        Some(v @ Value::Object(_)) => v.clone(),
        Some(_) => return Err(invalid_input("mcp_call_arguments_must_be_object")),
    };
    invoke_mcp_tool(services, exposed, srv, remote, &inner_args, cancel).await
}

/// Executes one resolved MCP tool call using vault-backed stdio env overlays and OAuth 2.1 /
/// Bearer HTTP authorization (`D2-5`).
pub(crate) async fn invoke_mcp_tool(
    services: &StreamServices,
    tool_label: &str,
    srv: &McpServerConfig,
    remote_name: &str,
    args: &Value,
    cancel: &crate::mcp::mcp_cancel::CancellationToken,
) -> BistreResult<ToolExecutionOutput> {
    let started = Instant::now();
    let req = McpCallRequest {
        tool_name: remote_name,
        arguments: args,
        data_dir: Some(&services.data_dir),
        cancel: cancel.clone(),
    };
    let out =
        crate::mcp::call_mcp_tool_rich_with_vault(&services.mcp_http, srv, &services.vault, &req)
            .await?;
    let mut res = ToolExecutionOutput::simple(
        tool_label,
        ToolRiskTier::Tier2ExternalSideEffect,
        !out.is_error,
        format!("{} ({})", remote_name, srv.name),
        crate::mcp_era::wrap_mcp_result(&srv.name, remote_name, &out.text),
    )
    .already_framed()
    .with_duration(started);
    res.media_attachments = out.media_attachments;
    Ok(res)
}

fn find_exposed_by_server_and_tool<'a>(
    catalog: &'a ActiveToolCatalog,
    server_id: &str,
    remote_tool: &str,
) -> Option<&'a str> {
    catalog
        .mcp_dispatch
        .iter()
        .filter(|(_, (srv, remote))| srv.id == server_id && remote == remote_tool)
        .map(|(exposed, _)| exposed.as_str())
        .min()
}

pub(crate) fn resolve_mcp_call_target<'a>(
    catalog: &'a ActiveToolCatalog,
    args: &Value,
) -> BistreResult<(&'a str, &'a McpServerConfig, &'a str)> {
    let exposed = if let Some(exposed) = trimmed_arg(args, "tool") {
        exposed
    } else if let (Some(sid), Some(tname)) = (
        trimmed_arg(args, "server_id"),
        trimmed_arg(args, "tool_name"),
    ) {
        find_exposed_by_server_and_tool(catalog, sid, tname).ok_or_else(unknown_mcp_tool)?
    } else {
        return Err(invalid_input("mcp_call_target_missing"));
    };
    let (key, (srv, remote)) = catalog
        .mcp_dispatch
        .get_key_value(exposed)
        .ok_or_else(unknown_mcp_tool)?;
    Ok((key.as_str(), srv, remote.as_str()))
}

/// Accumulator for bounded per-server MCP tool usage rows in context breakdowns.
pub(crate) struct McpUsageSink<'a> {
    servers: &'a mut Vec<McpServerUsage>,
    server_index: HashMap<String, usize>,
    truncated: &'a mut bool,
    listed: usize,
    limits: (usize, usize),
}

impl<'a> McpUsageSink<'a> {
    pub(crate) fn new(
        servers: &'a mut Vec<McpServerUsage>,
        truncated: &'a mut bool,
        limits: (usize, usize),
    ) -> Self {
        Self {
            servers,
            server_index: HashMap::new(),
            truncated,
            listed: 0,
            limits,
        }
    }

    /// Inserts one MCP tool row into `servers` (respecting `limits`).
    pub(crate) fn push(
        &mut self,
        srv: &McpServerConfig,
        name: String,
        tokens: u64,
        deferred: bool,
        disabled: bool,
    ) -> bool {
        if self.listed >= self.limits.1 {
            *self.truncated = true;
            return false;
        }
        let idx = match self.server_index.get(&srv.id).copied() {
            Some(idx) => idx,
            None if self.servers.len() >= self.limits.0 => {
                *self.truncated = true;
                return false;
            }
            None => {
                let idx = self.servers.len();
                let usage = McpServerUsage {
                    server_id: srv.id.clone(),
                    label: srv.name.clone(),
                    tools: Vec::new(),
                };
                self.servers.push(usage);
                self.server_index.insert(srv.id.clone(), idx);
                idx
            }
        };
        let Some(entry) = self.servers.get_mut(idx) else {
            return false;
        };
        entry.tools.push(McpToolUsage {
            name,
            tokens,
            deferred,
            disabled,
        });
        self.listed += 1;
        true
    }
}

/// Partitioned MCP catalog state built in a single SQLite pass (`D2-2`).
pub(crate) struct McpCatalogParts {
    pub(crate) dispatch: HashMap<String, (McpServerConfig, String)>,
    pub(crate) deferred: HashMap<String, WireFunctionDef>,
    pub(crate) disabled: Vec<(McpServerConfig, String)>,
}

/// Loads enabled MCP servers and cached tools in a single SQLite pass, appending direct schemas
/// (plus deferred meta schemas past `MAX_DIRECT_MCP_TOOLS`) to `schemas` and returning dispatch,
/// deferred, and disabled tool metadata.
pub(crate) fn collect_mcp_catalog_entries(
    storage: &bistre_storage::StorageHandle,
    permissions: &HashMap<String, ToolPermission>,
    schemas: &mut Vec<WireFunctionDef>,
) -> McpCatalogParts {
    let (mut enabled, mut disabled) = (Vec::new(), Vec::new());
    for srv in crate::agent_tools::load_enabled_mcp_servers(storage) {
        let mut tools = crate::agent_tools::load_cached_mcp_tools(storage, &srv.id);
        bistre_protocol::sort_by_thin(&mut tools, &mut crate::mcp::mcp_era::cmp_mcp_tool_by_name);
        for def in tools {
            let exposed = crate::mcp::sanitize::exposed_mcp_tool_name(&srv.id, &def.name);
            let perm = resolve_mcp_tool_permission(permissions, &srv.id, &def.name, &exposed);
            if perm == Some(ToolPermission::Off) {
                disabled.push((srv.clone(), def.name));
            } else {
                enabled.push((exposed, srv.clone(), def));
            }
        }
    }
    bistre_protocol::sort_by_thin(&mut enabled, &mut |a, b| a.0.cmp(&b.0));
    let (mut dispatch, mut deferred) = (HashMap::new(), HashMap::new());
    let limit = crate::agent_tools::MAX_DIRECT_MCP_TOOLS;
    let defer_excess = enabled.len() > limit;
    for (idx, (exposed, srv, def)) in enabled.into_iter().enumerate() {
        dispatch.insert(exposed.clone(), (srv, def.name.clone()));
        let sanitized = crate::mcp::sanitize::sanitize_mcp_input_schema(Some(def.input_schema));
        let schema = WireFunctionDef::new(
            exposed.as_str(),
            def.description,
            WireSchema::from_value(&sanitized),
        );
        if defer_excess && idx >= limit {
            deferred.insert(exposed, schema);
        } else {
            schemas.push(schema);
        }
    }
    schemas.extend(deferred_mcp_meta_schemas(&deferred));
    McpCatalogParts {
        dispatch,
        deferred,
        disabled,
    }
}

/// Appends cached MCP tools whose effective permission is `Off` with zero tokens so the
/// composer context panel can display and re-enable them without adding prompt tokens.
pub(crate) fn append_disabled_mcp_tools(catalog: &ActiveToolCatalog, sink: &mut McpUsageSink<'_>) {
    if catalog.trust_preset == bistre_protocol::TrustPreset::Off {
        return;
    }
    for (srv, name) in &catalog.disabled_mcp_tools {
        if !sink.push(srv, name.clone(), 0, false, true) {
            return;
        }
    }
}
