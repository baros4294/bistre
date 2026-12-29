//! MCP protocol era handling shared by the stdio and Streamable HTTP clients (MCP
//! `2026-07-28` versioning): `server/discover` probe verdict, `resultType` and Multi Round-Trip
//! Requests (`MRTR`), bounded tool discovery, and re-exports of the per-server HTTP era store.

#[cfg(feature = "desktop-host")]
use std::collections::BTreeMap;
use std::ops::RangeInclusive;
use std::time::Duration;

use bistre_protocol::finish::{OptStr, OptU64};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use serde::Deserialize;
use serde_json::value::RawValue;
use serde_json::{Map, Value};

use crate::mcp::MCP_PROTOCOL_2026;
#[cfg(feature = "desktop-host")]
use crate::mcp::McpServerConfig;
use crate::mcp::mcp_support::mcp_err;
#[cfg(feature = "desktop-host")]
use crate::mcp::mcp_wire::hash_len_prefixed;
use crate::mcp::mcp_wire::{JsonRpcResponse, ToolsListParams};

#[cfg(test)]
pub(crate) use crate::mcp::http_era_store::MAX_HTTP_ERAS;
pub(crate) use crate::mcp::http_era_store::{
    HttpEra, auth_epoch, bump_auth_epoch, cached_http_era, cached_http_era_with_generation,
    forget_http_era_if_generation, forget_http_eras_except, forget_http_eras_for_server,
    http_era_key, http_init_lock, install_http_era, update_http_era_if_generation,
};
pub(crate) use crate::mcp::mcp_support::wrap_mcp_result;

/// How long `server/discover` waits before failing fast; on stdio, silence means a legacy server.
pub(crate) const MCP_DISCOVER_PROBE_TIMEOUT: Duration = Duration::from_secs(10);
/// JSON-RPC error codes the MCP spec reserves for itself (`UnsupportedProtocolVersion` = `-32022`).
const MCP_SPEC_ERROR_CODES: RangeInclusive<i64> = -32099..=-32020;
/// Maximum byte length for a discovered MCP tool name (`D1-04`).
const MAX_MCP_TOOL_NAME_BYTES: usize = 128;
/// Maximum byte length for a discovered MCP tool description (`D1-04`).
const MAX_MCP_TOOL_DESC_BYTES: usize = 2 * 1024;
/// Maximum tools accepted from one MCP server across all `tools/list` pages.
pub(crate) const MAX_MCP_TOOLS_PER_SERVER: usize = 256;
/// Most `tools/list` pages read from one server.
pub(crate) const MAX_TOOL_LIST_PAGES: u64 = 20;
/// Maximum Multi Round-Trip Request (`MRTR`) continuation rounds per call (`D2-4`).
pub(crate) const MAX_MRTR_ROUNDS: usize = 8;
/// Maximum opaque `requestState` token length accepted from an `input_required` response.
const MAX_REQUEST_STATE_BYTES: usize = 16 * 1024;
/// Maximum `inputRequests` map entries accepted from a single `MRTR` round.
const MAX_MRTR_INPUT_REQUESTS: usize = 32;

/// Bounds a discovered MCP tool's name, description, and sanitized JSON schema (`D1-04`, `D2-2`).
pub(crate) fn sanitize_mcp_tool_metadata(
    raw_name: &str,
    raw_desc: Option<String>,
    raw_schema: Option<Value>,
) -> Option<(String, String, Value)> {
    let mut name = raw_name.trim().to_owned();
    if name.is_empty() {
        return None;
    }
    if name.len() > MAX_MCP_TOOL_NAME_BYTES {
        name.truncate(name.floor_char_boundary(MAX_MCP_TOOL_NAME_BYTES));
    }
    let mut desc: String = raw_desc
        .unwrap_or_default()
        .chars()
        .filter(|c| !c.is_control() || *c == '\n' || *c == '\t')
        .collect();
    if desc.len() > MAX_MCP_TOOL_DESC_BYTES {
        desc.truncate(desc.floor_char_boundary(MAX_MCP_TOOL_DESC_BYTES));
        desc.push_str("...");
    }
    let schema = crate::mcp::sanitize::sanitize_mcp_input_schema(raw_schema);
    Some((name, desc, schema))
}

/// Normalizes, sanitizes, bounds (`MAX_MCP_TOOLS_PER_SERVER`), and deterministically sorts raw
/// MCP tool entries (`D1-04`, `D2-2`).
pub(crate) fn canonicalize_tools_bounded(
    server_id: &str,
    raw_tools: &[Value],
    cache: ListCache,
) -> Vec<crate::mcp::McpDiscoveredTool> {
    let mut out: Vec<crate::mcp::McpDiscoveredTool> = raw_tools
        .iter()
        .take(MAX_MCP_TOOLS_PER_SERVER.saturating_mul(2))
        .filter_map(|raw| {
            let obj = raw.as_object()?;
            let raw_name = obj.get("name")?.as_str()?;
            let raw_desc = match obj.get("description") {
                None | Some(Value::Null) => None,
                Some(Value::String(s)) => Some(s.clone()),
                Some(_) => return None,
            };
            let raw_schema = obj.get("inputSchema").filter(|v| !v.is_null()).cloned();
            let (name, description, input_schema) =
                sanitize_mcp_tool_metadata(raw_name, raw_desc, raw_schema)?;
            Some(crate::mcp::McpDiscoveredTool {
                server_id: server_id.to_owned(),
                cache_ttl_ms: cache.ttl_ms,
                cache_private: cache.private,
                name,
                description,
                input_schema,
            })
        })
        .collect();
    bistre_protocol::sort_by_thin(&mut out, &mut cmp_mcp_tool_by_name);
    out.dedup_by(|a, b| a.name == b.name);
    out.truncate(MAX_MCP_TOOLS_PER_SERVER);
    out
}

pub(crate) fn cmp_mcp_tool_by_name(
    a: &crate::mcp::McpDiscoveredTool,
    b: &crate::mcp::McpDiscoveredTool,
) -> std::cmp::Ordering {
    a.name.cmp(&b.name)
}

/// Stable session fingerprint for a stdio MCP server config using a BLAKE3 digest of the sorted
/// resolved `env` map (never plaintext env secrets).
#[cfg(feature = "desktop-host")]
#[must_use]
pub(crate) fn stdio_session_fingerprint(
    server: &McpServerConfig,
    resolved_env: &BTreeMap<String, String>,
) -> String {
    let env_digest = crate::mcp::mcp_vault::env_digest_hex(resolved_env);
    let mut hasher = blake3::Hasher::new();
    hasher.update(b"bistre.mcp.stdio.session.v1\0");
    hash_len_prefixed(&mut hasher, server.command.as_bytes());
    hasher.update(
        &u64::try_from(server.args.len())
            .unwrap_or(u64::MAX)
            .to_le_bytes(),
    );
    for arg in &server.args {
        hash_len_prefixed(&mut hasher, arg.as_bytes());
    }
    hash_len_prefixed(&mut hasher, env_digest.as_bytes());
    hasher.finalize().to_hex().to_string()
}

#[derive(Default, Deserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct InitResultWire<'a> {
    #[serde(rename = "protocolVersion")]
    protocol_version: OptStr<'a>,
}

/// Extracts the negotiated `protocolVersion` from an `initialize` JSON-RPC response.
pub(super) fn parse_init_version(resp: &JsonRpcResponse) -> BistreResult<String> {
    let raw = complete_result(resp)?;
    let parsed = serde_json::from_str::<InitResultWire<'_>>(raw.get())
        .map_err(|_| mcp_err("mcp_initialize_no_version"))?;
    parsed
        .protocol_version
        .as_deref()
        .filter(|v| !v.is_empty())
        .map(str::to_owned)
        .ok_or_else(|| mcp_err("mcp_initialize_no_version"))
}

/// Parsed `2026-07-28` Multi Round-Trip Request (`MRTR`) interim `input_required` payload.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct InputRequired {
    pub request_state: String,
    pub input_requests: Map<String, Value>,
}

#[derive(Default, Deserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct InputRequiredWire<'a> {
    #[serde(rename = "resultType")]
    result_type: OptStr<'a>,
    #[serde(rename = "requestState")]
    request_state: OptStr<'a>,
    #[serde(rename = "inputRequests")]
    input_requests: Option<Map<String, Value>>,
}

/// Extracts a valid `MRTR` `input_required` response when `requestState` and bounded non-empty
/// `inputRequests` are present (`D2-4`).
pub(crate) fn parse_input_required(resp: &JsonRpcResponse) -> Option<InputRequired> {
    let raw = resp.result.as_deref()?;
    let wire = match serde_json::from_str::<InputRequiredWire<'_>>(raw.get()) {
        Ok(parsed) => parsed,
        Err(err) => {
            tracing::debug!(%err, "mcp response is not an MRTR input_required envelope");
            return None;
        }
    };
    if wire.result_type.as_deref() != Some("input_required") {
        return None;
    }
    let request_state = wire
        .request_state
        .as_deref()
        .filter(|s| !s.is_empty() && s.len() <= MAX_REQUEST_STATE_BYTES)?
        .to_owned();
    let input_requests = wire
        .input_requests
        .filter(|m| !m.is_empty() && m.len() <= MAX_MRTR_INPUT_REQUESTS)?;
    Some(InputRequired {
        request_state,
        input_requests,
    })
}

/// Which handshake a server needs, decided once per server process (stdio) or origin (HTTP).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ProbeVerdict {
    /// `2026-07-28`: no handshake, `_meta` on every request.
    Modern,
    /// `2025-11-25`: `initialize` first.
    Legacy,
}

fn rpc_error_code(err: &BistreError) -> Option<i64> {
    let detail = err.detail_code.as_deref()?.strip_prefix("mcp_rpc_error_")?;
    let Ok(code) = detail.split(';').next()?.parse() else {
        return None;
    };
    Some(code)
}

#[derive(Default, Deserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct DiscoverResultWire<'a> {
    #[serde(rename = "supportedVersions")]
    supported_versions: Option<Vec<OptStr<'a>>>,
}

/// Classifies the answer to a `server/discover` probe (MCP `2026-07-28` versioning).
pub(crate) fn probe_verdict(answer: BistreResult<JsonRpcResponse>) -> BistreResult<ProbeVerdict> {
    let err = match answer {
        Ok(resp) => {
            let raw = resp
                .result
                .as_deref()
                .ok_or_else(|| mcp_err("mcp_discover_no_versions"))?;
            let parsed = serde_json::from_str::<DiscoverResultWire<'_>>(raw.get())
                .map_err(|_| mcp_err("mcp_discover_no_versions"))?;
            let supported = parsed
                .supported_versions
                .ok_or_else(|| mcp_err("mcp_discover_no_versions"))?;
            if supported
                .iter()
                .any(|v| v.as_deref() == Some(MCP_PROTOCOL_2026))
            {
                return Ok(ProbeVerdict::Modern);
            }
            let list: Vec<&str> = supported.iter().filter_map(OptStr::as_deref).collect();
            return Err(mcp_err(format!(
                "mcp_protocol_unsupported;reason={}",
                crate::finish::sanitize_reason(&list.join(","))
            )));
        }
        Err(err) => err,
    };
    if err.key != DiagnosticKey::McpRequestFailed {
        return Err(err);
    }
    if let Some(code) = rpc_error_code(&err) {
        return if MCP_SPEC_ERROR_CODES.contains(&code) {
            Err(err)
        } else {
            Ok(ProbeVerdict::Legacy)
        };
    }
    let detail = err.detail_code.as_deref().unwrap_or("");
    if detail == "mcp_stdio_timeout" || detail.starts_with("mcp_http_4") {
        return Ok(ProbeVerdict::Legacy);
    }
    Err(err)
}

/// How long a tool list may be cached (`2026-07-28` `CacheableResult`), over every page read.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct ListCache {
    pub(crate) ttl_ms: Option<u64>,
    pub(crate) private: bool,
}

impl ListCache {
    fn merge_fields(&mut self, ttl_ms: Option<u64>, cache_scope: Option<&str>) {
        if let Some(ttl) = ttl_ms {
            self.ttl_ms = Some(self.ttl_ms.map_or(ttl, |t| t.min(ttl)));
        }
        self.private |= cache_scope == Some("private");
    }
}

#[derive(Default, Deserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct ToolsListPageWire<'a> {
    tools: Option<Vec<Value>>,
    #[serde(rename = "ttlMs")]
    ttl_ms: OptU64,
    #[serde(rename = "cacheScope")]
    cache_scope: OptStr<'a>,
    #[serde(rename = "nextCursor")]
    next_cursor: OptStr<'a>,
}

/// Adds one `tools/list` page's tools up to [`MAX_MCP_TOOLS_PER_SERVER`], updates
/// `cache`, and returns the next non-repeating cursor (or `None` when capped or finished).
pub(crate) fn take_tools_page(
    page: &RawValue,
    cursor: Option<&str>,
    tools: &mut Vec<Value>,
    cache: &mut ListCache,
) -> Option<String> {
    let parsed = match serde_json::from_str::<ToolsListPageWire<'_>>(page.get()) {
        Ok(parsed) => parsed,
        Err(err) => {
            tracing::warn!(%err, "mcp tools/list page failed wire parse");
            return None;
        }
    };
    if let Some(listed) = parsed.tools {
        let room = MAX_MCP_TOOLS_PER_SERVER.saturating_sub(tools.len());
        tools.extend(listed.into_iter().take(room));
    }
    cache.merge_fields(parsed.ttl_ms.0, parsed.cache_scope.as_deref());
    if tools.len() >= MAX_MCP_TOOLS_PER_SERVER {
        return None;
    }
    parsed
        .next_cursor
        .as_deref()
        .filter(|next| !next.is_empty() && Some(*next) != cursor)
        .map(str::to_owned)
}

#[derive(Default, Deserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct ResultTypeProbe<'a> {
    #[serde(rename = "resultType")]
    result_type: OptStr<'a>,
}

/// The `result` of a JSON-RPC answer, accepted only when complete (`resultType` absent or `"complete"`).
pub(crate) fn complete_result(resp: &JsonRpcResponse) -> BistreResult<&RawValue> {
    let result = resp
        .result
        .as_deref()
        .ok_or_else(|| mcp_err("mcp_no_result"))?;
    let result_type = match serde_json::from_str::<ResultTypeProbe<'_>>(result.get()) {
        Ok(probe) => probe.result_type,
        Err(err) => {
            tracing::debug!(%err, "mcp result has non-object shape for resultType probe");
            OptStr::default()
        }
    };
    match result_type.as_deref() {
        None | Some("complete") => Ok(result),
        Some("input_required") => Err(mcp_err("mcp_input_required")),
        Some(_) => Err(mcp_err("mcp_result_type_unknown")),
    }
}

/// Stateful paginator for `tools/list` (bounded by [`MAX_TOOL_LIST_PAGES`]).
#[derive(Default)]
pub(super) struct ToolsPaginator {
    page: u64,
    cursor: Option<String>,
    raw_tools: Vec<Value>,
    cache: ListCache,
}

impl ToolsPaginator {
    pub(super) fn next_page(&mut self) -> Option<(u64, ToolsListParams<'_>)> {
        if self.page >= MAX_TOOL_LIST_PAGES || (self.page > 0 && self.cursor.is_none()) {
            return None;
        }
        let page = self.page;
        self.page += 1;
        Some((
            page,
            ToolsListParams {
                cursor: self.cursor.as_deref(),
            },
        ))
    }

    pub(super) fn push(&mut self, resp: &JsonRpcResponse) -> BistreResult<()> {
        let result = complete_result(resp)?;
        self.cursor = take_tools_page(
            result,
            self.cursor.as_deref(),
            &mut self.raw_tools,
            &mut self.cache,
        );
        Ok(())
    }

    pub(super) fn finish(self, server_id: &str) -> Vec<crate::mcp::McpDiscoveredTool> {
        if self.cursor.is_some() {
            tracing::warn!(server = %server_id, "tools/list page limit reached; later tools unlisted");
        }
        canonicalize_tools_bounded(server_id, &self.raw_tools, self.cache)
    }
}

#[cfg(test)]
#[path = "mcp_era_tests.rs"]
mod tests;
