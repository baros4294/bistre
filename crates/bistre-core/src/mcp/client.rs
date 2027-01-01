//! MCP client entrypoints: Streamable HTTP (`2026-07-28` stateless + Multi Round-Trip Requests
//! with `2025-11-25` session fallback) and stdio dispatch, vault auth/env wiring, and deterministic
//! prompt-cache-stable tool ordering.

use bistre_protocol::ThinDeserialize;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use bistre_crypto::LocalSecretVault;
use bistre_protocol::BistreResult;
use serde::Serialize;
use serde_json::{Map, Value};

use super::http_session::{McpAuth, McpSession};
pub use super::http_transport::McpHttpTransport;
use super::http_transport::{McpHeaderSpec, mcp_headers, validate_remote_mcp_url};
use super::mcp_support::{CancellationToken, mcp_err};
use super::mcp_wire::{
    JsonRpcRequest, JsonRpcResponse, ListenParams, MrtrToolCallParams, TaskIdParams,
    ToolCallParams, WithModernMeta, format_rpc_error,
};
use crate::mcp_era::{
    HttpEra, MAX_MRTR_ROUNDS, ToolsPaginator, http_era_key, parse_input_required,
};

/// Hard cap on per-tool MCP output payloads (`256 KiB`, ADR-0006).
pub const MAX_MCP_TOOL_RESULT_BYTES: usize = 256 * 1024;
/// Primary MCP 2026 stateless protocol revision (verified against published July 28, 2026 MCP spec).
pub const MCP_PROTOCOL_2026: &str = "2026-07-28";
/// Fallback legacy MCP protocol revision.
pub const MCP_PROTOCOL_2025: &str = "2025-11-25";
/// Network read cap for one MCP HTTP response (`4 x` the rendered tool-result cap).
pub const MAX_MCP_HTTP_RESPONSE_BYTES: usize = 4 * MAX_MCP_TOOL_RESULT_BYTES;
/// Per-request / per-SSE-chunk idle timeout for MCP HTTP requests.
pub const MCP_CALL_TIMEOUT: Duration = Duration::from_mins(1);
/// Longest MCP server token kept, in bytes.
pub const MAX_MCP_TOKEN_BYTES: usize = 8 * 1024;

/// The vault key of a server's Bearer token.
pub(crate) fn bearer_vault_key(server_id: &str) -> String {
    format!("mcp_bearer:{server_id}")
}

fn validate_mcp_url(url: &str) -> BistreResult<&str> {
    let trimmed = url.trim();
    drop(validate_remote_mcp_url(trimmed, true)?);
    Ok(trimmed)
}

/// Persisted MCP server profile (`stdio` or Streamable `http`).
#[derive(Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
pub struct McpServerConfig {
    pub id: String,
    pub name: String,
    pub transport: String,
    pub command: String,
    pub args: Vec<String>,
    pub url: String,
    pub enabled: bool,
    /// Legacy inline environment overlay; new writes seal values into `LocalSecretVault`.
    #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
    pub env: std::collections::BTreeMap<String, String>,
    /// Environment variable key names resolved from `LocalSecretVault` (`mcp_env:{id}:{key}`).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub env_secret_keys: Vec<String>,
    /// HTTP authorization mode (`"bearer"` or `"oauth"`); empty defaults to `"bearer"`.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub auth_mode: String,
}

impl std::fmt::Debug for McpServerConfig {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let env_keys: Vec<&str> = self.env.keys().map(String::as_str).collect();
        f.debug_struct("McpServerConfig")
            .field("id", &self.id)
            .field("name", &self.name)
            .field("transport", &self.transport)
            .field("command", &self.command)
            .field("args_len", &self.args.len())
            .field("url", &self.url)
            .field("enabled", &self.enabled)
            .field("env_keys", &env_keys)
            .field("env_secret_keys", &self.env_secret_keys)
            .field("auth_mode", &self.auth_mode)
            .finish()
    }
}

/// Discovered MCP tool descriptor (the MCP `Tool` fields Bistre uses).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
pub struct McpDiscoveredTool {
    pub server_id: String,
    pub name: String,
    pub description: String,
    pub input_schema: Value,
    /// The list's `ttlMs`: how long after listing it stays fresh (none: until listed again).
    #[serde(default)]
    pub cache_ttl_ms: Option<u64>,
    /// The list's `cacheScope` was `private`: it holds only for the token it was listed with.
    #[serde(default)]
    pub cache_private: bool,
}

/// Discovery report including negotiated MCP revision and any quarantined noisy stdout lines.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, ThinDeserialize)]
pub struct McpDiscoveryReport {
    pub negotiated_protocol: String,
    pub tools: Vec<McpDiscoveredTool>,
    pub quarantined_stdout_lines: Vec<String>,
}

/// Normalizes and deterministically sorts MCP tools so LLM prompt-cache prefixes never churn.
#[cfg(test)]
pub(super) fn canonicalize_tools(
    server_id: &str,
    raw_tools: &[Value],
    cache: crate::mcp_era::ListCache,
) -> Vec<McpDiscoveredTool> {
    crate::mcp_era::canonicalize_tools_bounded(server_id, raw_tools, cache)
}

/// Closes the legacy session `era` holds for `server` with bodiless `DELETE` (best effort).
pub async fn close_http_session(
    transport: &McpHttpTransport,
    server: &McpServerConfig,
    bearer_token: Option<&str>,
    era: HttpEra,
) {
    let Ok(url) = validate_mcp_url(&server.url) else {
        return;
    };
    let mut session = McpSession::new(
        transport,
        &server.id,
        http_era_key(server),
        url,
        McpAuth::Static(bearer_token),
        CancellationToken::new(),
    );
    session.resume(era, None);
    session.close().await;
}

/// Unified MCP discovery entrypoint dispatching `stdio` vs Streamable `http`.
pub async fn discover_mcp_server(
    transport: &McpHttpTransport,
    server: &McpServerConfig,
    bearer_token: Option<&str>,
) -> BistreResult<McpDiscoveryReport> {
    if server.transport.eq_ignore_ascii_case("stdio") {
        #[cfg(feature = "desktop-host")]
        {
            return crate::mcp_stdio::discover_stdio_mcp_server(server).await;
        }
        #[cfg(not(feature = "desktop-host"))]
        {
            return Err(mcp_err("mcp_stdio_unavailable"));
        }
    }
    discover_http_mcp_server_with_auth(transport, server, bearer_token).await
}

/// Vault-backed MCP discovery resolving sealed stdio `env` secrets and OAuth 2.1 / Bearer tokens.
pub(crate) async fn discover_mcp_server_with_vault(
    transport: &McpHttpTransport,
    server: &McpServerConfig,
    vault: &Arc<LocalSecretVault>,
) -> BistreResult<McpDiscoveryReport> {
    if server.transport.eq_ignore_ascii_case("stdio") {
        #[cfg(feature = "desktop-host")]
        {
            let env = super::mcp_vault::resolve_stdio_env_off_worker(server, vault).await?;
            return crate::mcp_stdio::discover_stdio_mcp_server_with_env(server, &env).await;
        }
        #[cfg(not(feature = "desktop-host"))]
        {
            return Err(mcp_err("mcp_stdio_unavailable"));
        }
    }
    discover_http_mcp_server_inner(transport, server, McpAuth::Vault { vault, server }).await
}

/// Streamable HTTP MCP discovery with optional fail-closed Vault Bearer auth.
pub async fn discover_http_mcp_server_with_auth(
    transport: &McpHttpTransport,
    server: &McpServerConfig,
    bearer_token: Option<&str>,
) -> BistreResult<McpDiscoveryReport> {
    discover_http_mcp_server_inner(transport, server, McpAuth::Static(bearer_token)).await
}

async fn discover_http_mcp_server_inner(
    transport: &McpHttpTransport,
    server: &McpServerConfig,
    auth: McpAuth<'_>,
) -> BistreResult<McpDiscoveryReport> {
    let url = validate_mcp_url(&server.url)?;
    let key = http_era_key(server);
    let mut session = McpSession::new(
        transport,
        &server.id,
        key,
        url,
        auth,
        CancellationToken::new(),
    );
    if let Some(old_era) = session.open_and_install().await? {
        session.close_superseded_era(old_era).await;
    }
    let mut pager = ToolsPaginator::default();
    while let Some((page, params)) = pager.next_page() {
        let listed = session
            .rpc(2 + page, "tools/list", None, &session.params(params))
            .await;
        pager.push(&session.settle(listed).await?)?;
    }
    Ok(McpDiscoveryReport {
        negotiated_protocol: session.protocol_version,
        tools: pager.finish(&server.id),
        quarantined_stdout_lines: Vec::new(),
    })
}

/// Opens a `2026-07-28` `subscriptions/listen` stream asking only for `toolsListChanged`.
pub(crate) async fn open_listen_stream(
    transport: &McpHttpTransport,
    server: &McpServerConfig,
    bearer_token: Option<&str>,
    last_event_id: Option<&str>,
) -> BistreResult<bistre_platform::http_clients::HttpResponse> {
    let url = validate_mcp_url(&server.url)?;
    let spec = McpHeaderSpec {
        method: "subscriptions/listen",
        tool_name: None,
        session_id: None,
        protocol_version: MCP_PROTOCOL_2026,
        has_json_body: true,
        last_event_id,
    };
    let headers = mcp_headers(url, bearer_token, &spec)?;
    let body = JsonRpcRequest::new(
        crate::mcp_listen::LISTEN_REQUEST_ID,
        "subscriptions/listen",
        WithModernMeta::new(ListenParams::tools_list_changed()),
    );
    transport.open_stream(url, headers, &body).await
}

/// A JSON-RPC response as a result: an `error` member carries code and sanitized reason.
pub fn json_rpc_result(val: Value) -> BistreResult<Value> {
    let Some(err) = val.get("error") else {
        return Ok(val);
    };
    let code = err.get("code").and_then(Value::as_i64).unwrap_or(-32000);
    let msg = err.get("message").and_then(Value::as_str);
    Err(format_rpc_error(code, msg))
}

/// Parameters for one MCP `tools/call` invocation.
pub(crate) struct McpCallRequest<'a> {
    pub(crate) tool_name: &'a str,
    pub(crate) arguments: &'a Value,
    pub(crate) data_dir: Option<&'a Path>,
    pub(crate) cancel: CancellationToken,
}

/// Unified MCP tool-call entrypoint dispatching `stdio` vs Streamable `http`.
#[cfg(test)]
pub(crate) async fn call_mcp_tool_rich(
    transport: &McpHttpTransport,
    server: &McpServerConfig,
    bearer_token: Option<&str>,
    tool_name: &str,
    arguments: &Value,
    data_dir: Option<&Path>,
) -> BistreResult<crate::mcp::McpToolCallOutput> {
    if server.transport.eq_ignore_ascii_case("stdio") {
        #[cfg(feature = "desktop-host")]
        {
            return crate::mcp_stdio::call_stdio_mcp_tool(server, tool_name, arguments, data_dir)
                .await;
        }
        #[cfg(not(feature = "desktop-host"))]
        {
            return Err(mcp_err("mcp_stdio_unavailable"));
        }
    }
    let req = McpCallRequest {
        tool_name,
        arguments,
        data_dir,
        cancel: CancellationToken::new(),
    };
    call_http_mcp_tool_with_mrtr(
        transport,
        server,
        bearer_token,
        &req,
        default_mrtr_responder,
    )
    .await
}

/// Vault-backed MCP tool-call entrypoint resolving sealed stdio `env` and OAuth 2.1 / Bearer auth.
pub(crate) async fn call_mcp_tool_rich_with_vault(
    transport: &McpHttpTransport,
    server: &McpServerConfig,
    vault: &Arc<LocalSecretVault>,
    req: &McpCallRequest<'_>,
) -> BistreResult<crate::mcp::McpToolCallOutput> {
    if server.transport.eq_ignore_ascii_case("stdio") {
        #[cfg(feature = "desktop-host")]
        {
            let env = super::mcp_vault::resolve_stdio_env_off_worker(server, vault).await?;
            return crate::mcp_stdio::call_stdio_mcp_tool_with_env(
                server,
                &env,
                req.tool_name,
                req.arguments,
                req.data_dir,
                &req.cancel,
            )
            .await;
        }
        #[cfg(not(feature = "desktop-host"))]
        {
            return Err(mcp_err("mcp_stdio_unavailable"));
        }
    }
    call_http_mcp_tool_inner(
        transport,
        server,
        McpAuth::Vault { vault, server },
        req,
        default_mrtr_responder,
    )
    .await
}

fn default_mrtr_responder(requests: &Map<String, Value>) -> Option<Map<String, Value>> {
    if requests.is_empty() {
        return None;
    }
    let mut responses = Map::new();
    for (req_key, req_obj) in requests {
        if req_obj.get("method").and_then(Value::as_str) != Some("ping") {
            return None;
        }
        let mut ping_resp = Map::with_capacity(1);
        ping_resp.insert("result".to_owned(), Value::Object(Map::new()));
        responses.insert(req_key.clone(), Value::Object(ping_resp));
    }
    Some(responses)
}

/// Executes an HTTP MCP `tools/call` supporting stateless `2026-07-28` Multi Round-Trip Requests
/// (`MRTR`) up to [`MAX_MRTR_ROUNDS`] rounds, failing closed on unhandled `input_required`.
#[cfg(test)]
pub(crate) async fn call_http_mcp_tool_with_mrtr<F>(
    transport: &McpHttpTransport,
    server: &McpServerConfig,
    bearer_token: Option<&str>,
    req: &McpCallRequest<'_>,
    responder: F,
) -> BistreResult<crate::mcp::McpToolCallOutput>
where
    F: FnMut(&Map<String, Value>) -> Option<Map<String, Value>>,
{
    call_http_mcp_tool_inner(
        transport,
        server,
        McpAuth::Static(bearer_token),
        req,
        responder,
    )
    .await
}

async fn call_http_mcp_tool_inner<F>(
    transport: &McpHttpTransport,
    server: &McpServerConfig,
    auth: McpAuth<'_>,
    req: &McpCallRequest<'_>,
    mut responder: F,
) -> BistreResult<crate::mcp::McpToolCallOutput>
where
    F: FnMut(&Map<String, Value>) -> Option<Map<String, Value>>,
{
    let url = validate_mcp_url(&server.url)?;
    let key = http_era_key(server);
    let mut session = McpSession::new(transport, &server.id, key, url, auth, req.cancel.clone());
    session.ensure_ready().await?;
    let mut req_id = 3_u64;
    let initial = session.params(ToolCallParams {
        name: req.tool_name,
        arguments: req.arguments,
    });
    let called = session
        .rpc(req_id, "tools/call", Some(req.tool_name), &initial)
        .await;
    let mut resp = session.settle(called).await?;
    for round in 0..=MAX_MRTR_ROUNDS {
        let Some(mrtr) = parse_input_required(&resp) else {
            break;
        };
        if round == MAX_MRTR_ROUNDS {
            return Err(mcp_err("mcp_mrtr_limit"));
        }
        let Some(answers) = responder(&mrtr.input_requests) else {
            break;
        };
        req_id = req_id.saturating_add(1);
        let resumed = MrtrToolCallParams::new(
            session.modern,
            req.tool_name,
            req.arguments,
            &mrtr.request_state,
            &answers,
        );
        let called = session
            .rpc(req_id, "tools/call", Some(req.tool_name), &resumed)
            .await;
        resp = session.settle(called).await?;
    }
    let mut rpc = HttpTaskRpc(&mut session, req_id);
    crate::mcp_tasks::resolve_call_output(&resp, &mut rpc, req.data_dir, &req.cancel).await
}

/// Task polls on the HTTP session that launched the tool call.
struct HttpTaskRpc<'s, 'a>(&'s mut McpSession<'a>, u64);

impl crate::mcp_tasks::TaskRpc for HttpTaskRpc<'_, '_> {
    async fn call(
        &mut self,
        method: &'static str,
        params: TaskIdParams<'_>,
        cancel: &CancellationToken,
    ) -> BistreResult<JsonRpcResponse> {
        self.1 += 1;
        let wrapped = self.0.params(params);
        self.0
            .rpc_with_cancel(self.1, method, None, &wrapped, cancel)
            .await
    }
}

#[cfg(test)]
#[path = "mcp_tests.rs"]
mod tests;
