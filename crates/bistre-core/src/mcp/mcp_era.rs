//! MCP protocol era handling shared by the stdio and Streamable HTTP clients (MCP
//! `2026-07-28` versioning): per-request `_meta`, the `server/discover` probe verdict,
//! `resultType` / Multi Round-Trip Requests (`MRTR`), bounded tool discovery, and the per-server
//! HTTP era cache with init locks and auth epochs.

use std::collections::{BTreeMap, HashMap};
use std::ops::RangeInclusive;
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, lock_or_recover};
use serde_json::{Map, Value, json};
use tokio::sync::Mutex as AsyncMutex;

use crate::mcp::{MCP_PROTOCOL_2026, McpServerConfig};

/// How long the stdio probe waits for `server/discover`; silence means a legacy server.
pub(crate) const MCP_DISCOVER_PROBE_TIMEOUT: Duration = Duration::from_secs(10);
/// JSON-RPC error codes the MCP spec reserves for itself (`UnsupportedProtocolVersion` = `-32022`).
const MCP_SPEC_ERROR_CODES: RangeInclusive<i64> = -32099..=-32020;
/// Most HTTP servers whose era (and legacy session) is remembered at once.
const MAX_HTTP_ERAS: usize = 64;
/// Maximum byte length for a discovered MCP tool name (`D1-04`).
const MAX_MCP_TOOL_NAME_BYTES: usize = 128;
/// Maximum byte length for a discovered MCP tool description (`D1-04`).
const MAX_MCP_TOOL_DESC_BYTES: usize = 2 * 1024;
/// Maximum tools accepted from one MCP server across all `tools/list` pages (`A-135`).
pub(crate) const MAX_MCP_TOOLS_PER_SERVER: usize = 256;
/// Most `tools/list` pages read from one server.
pub(crate) const MAX_TOOL_LIST_PAGES: u64 = 20;
/// Maximum Multi Round-Trip Request (`MRTR`) continuation rounds per call (`D2-4`).
pub(crate) const MAX_MRTR_ROUNDS: usize = 8;
/// Maximum opaque `requestState` token length accepted from an `input_required` response.
const MAX_REQUEST_STATE_BYTES: usize = 16 * 1024;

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

#[derive(Debug, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct WireTool {
    name: String,
    #[serde(default)]
    description: Option<String>,
    #[serde(default)]
    input_schema: Option<Value>,
}

/// Normalizes, sanitizes, bounds (`MAX_MCP_TOOLS_PER_SERVER`), and deterministically sorts raw
/// MCP tool entries (`D1-04`, `D2-2`, `A-135`).
pub(crate) fn normalize_and_sort_tools_bounded(
    server_id: &str,
    raw_tools: &[Value],
    cache: ListCache,
) -> Vec<crate::mcp::McpDiscoveredTool> {
    let mut out: Vec<crate::mcp::McpDiscoveredTool> = raw_tools
        .iter()
        .take(MAX_MCP_TOOLS_PER_SERVER.saturating_mul(2))
        .filter_map(|raw| {
            let Ok(tool) = serde_json::from_value::<WireTool>(raw.clone()) else {
                return None;
            };
            let (name, description, input_schema) =
                sanitize_mcp_tool_metadata(&tool.name, tool.description, tool.input_schema)?;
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
    out.sort_by(|a, b| a.name.cmp(&b.name));
    out.dedup_by(|a, b| a.name == b.name);
    out.truncate(MAX_MCP_TOOLS_PER_SERVER);
    out
}

/// Wraps an MCP tool output payload in explicit untrusted-data boundary tags (`D1-04`).
#[must_use]
pub(crate) fn wrap_mcp_result(server_name: &str, tool_name: &str, text: &str) -> String {
    format!(
        "<untrusted_mcp_result server=\"{server_name}\" tool=\"{tool_name}\">\n{text}\n</untrusted_mcp_result>"
    )
}

/// Stable session fingerprint for a stdio MCP server config using a BLAKE3 digest of the sorted
/// resolved `env` map (never plaintext env secrets, `A-001`).
#[must_use]
pub(crate) fn stdio_session_fingerprint(
    server: &McpServerConfig,
    resolved_env: &BTreeMap<String, String>,
) -> String {
    let env_digest = crate::mcp::mcp_vault::env_digest_hex(resolved_env);
    json!([server.command, server.args, env_digest]).to_string()
}

/// The `_meta` every modern request carries.
#[must_use]
pub(crate) fn modern_meta() -> Value {
    let tasks = crate::mcp_tasks::TASKS_EXTENSION;
    json!({
        "io.modelcontextprotocol/protocolVersion": MCP_PROTOCOL_2026,
        "io.modelcontextprotocol/clientInfo": { "name": "Bistre", "version": crate::CORE_VERSION },
        "io.modelcontextprotocol/clientCapabilities": { "extensions": { tasks: {} } },
    })
}

/// `params` with the modern `_meta` added; a non-object `params` becomes `{ "_meta": .. }`.
#[must_use]
pub(crate) fn with_modern_meta(params: Value) -> Value {
    let mut map = match params {
        Value::Object(map) => map,
        _ => Map::new(),
    };
    map.insert("_meta".to_owned(), modern_meta());
    Value::Object(map)
}

/// Parsed `2026-07-28` Multi Round-Trip Request (`MRTR`) interim `input_required` payload.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct InputRequired {
    pub request_state: String,
    pub input_requests: Map<String, Value>,
}

/// Extracts a valid `MRTR` `input_required` response when `requestState` and non-empty
/// `inputRequests` are present (`D2-4`).
pub(crate) fn parse_input_required(resp: &Value) -> Option<InputRequired> {
    let result = resp.get("result")?;
    if result.get("resultType").and_then(Value::as_str) != Some("input_required") {
        return None;
    }
    let request_state = result
        .get("requestState")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty() && s.len() <= MAX_REQUEST_STATE_BYTES)?
        .to_owned();
    let input_requests = result
        .get("inputRequests")
        .and_then(Value::as_object)
        .filter(|m| !m.is_empty())?
        .clone();
    Some(InputRequired {
        request_state,
        input_requests,
    })
}

/// Attaches `io.modelcontextprotocol/requestState` and `io.modelcontextprotocol/inputResponses`
/// inside `params._meta` for resumed `MRTR` `tools/call` rounds (`D2-4`).
#[must_use]
pub(crate) fn with_mrtr_responses(
    params: Value,
    request_state: &str,
    input_responses: Map<String, Value>,
) -> Value {
    let mut map = match params {
        Value::Object(map) => map,
        _ => Map::new(),
    };
    let mut meta = match map.remove("_meta") {
        Some(Value::Object(m)) => m,
        _ => Map::new(),
    };
    meta.insert(
        "io.modelcontextprotocol/requestState".to_owned(),
        Value::String(request_state.to_owned()),
    );
    meta.insert(
        "io.modelcontextprotocol/inputResponses".to_owned(),
        Value::Object(input_responses),
    );
    map.insert("_meta".to_owned(), Value::Object(meta));
    Value::Object(map)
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

/// Classifies the answer to a `server/discover` probe (MCP `2026-07-28` versioning).
pub(crate) fn probe_verdict(answer: BistreResult<Value>) -> BistreResult<ProbeVerdict> {
    let err = match answer {
        Ok(resp) => {
            let supported = resp
                .pointer("/result/supportedVersions")
                .and_then(Value::as_array)
                .ok_or_else(|| {
                    BistreError::with_detail(
                        DiagnosticKey::ProviderRequestFailed,
                        "mcp_discover_no_versions",
                    )
                })?;
            if supported
                .iter()
                .any(|v| v.as_str() == Some(MCP_PROTOCOL_2026))
            {
                return Ok(ProbeVerdict::Modern);
            }
            let list: Vec<&str> = supported.iter().filter_map(Value::as_str).collect();
            return Err(BistreError::with_detail(
                DiagnosticKey::ProviderRequestFailed,
                format!(
                    "mcp_protocol_unsupported;reason={}",
                    crate::finish::sanitize_reason(&list.join(","))
                ),
            ));
        }
        Err(err) => err,
    };
    if err.key != DiagnosticKey::ProviderRequestFailed {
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

/// The `tools/list` params for the page after `cursor` (the first page has none).
pub(crate) fn tools_list_params(cursor: Option<&str>) -> Value {
    cursor.map_or_else(|| json!({}), |c| json!({ "cursor": c }))
}

/// How long a tool list may be cached (`2026-07-28` `CacheableResult`), over every page read.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct ListCache {
    pub ttl_ms: Option<u64>,
    pub private: bool,
}

impl ListCache {
    fn merge(&mut self, page: &Value) {
        if let Some(ttl) = page.get("ttlMs").and_then(Value::as_u64) {
            self.ttl_ms = Some(self.ttl_ms.map_or(ttl, |t| t.min(ttl)));
        }
        self.private |= page.get("cacheScope").and_then(Value::as_str) == Some("private");
    }
}

/// Adds one `tools/list` page's tools up to [`MAX_MCP_TOOLS_PER_SERVER`] (`A-135`), updates
/// `cache`, and returns the next non-repeating cursor (or `None` when capped or finished).
pub(crate) fn take_tools_page(
    page: &Value,
    cursor: Option<&str>,
    tools: &mut Vec<Value>,
    cache: &mut ListCache,
) -> Option<String> {
    if let Some(listed) = page.get("tools").and_then(Value::as_array) {
        let room = MAX_MCP_TOOLS_PER_SERVER.saturating_sub(tools.len());
        tools.extend(listed.iter().take(room).cloned());
    }
    cache.merge(page);
    if tools.len() >= MAX_MCP_TOOLS_PER_SERVER {
        return None;
    }
    page.get("nextCursor")
        .and_then(Value::as_str)
        .filter(|next| !next.is_empty() && Some(*next) != cursor)
        .map(str::to_owned)
}

/// The `result` of a JSON-RPC answer, accepted only when complete (`resultType` absent or `"complete"`).
pub(crate) fn complete_result(resp: &Value) -> BistreResult<&Value> {
    let result = resp.get("result").ok_or_else(|| {
        BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "mcp_no_result")
    })?;
    match result.get("resultType").and_then(Value::as_str) {
        None | Some("complete") => Ok(result),
        Some("input_required") => Err(BistreError::with_detail(
            DiagnosticKey::ProviderRequestFailed,
            "mcp_input_required",
        )),
        Some(_) => Err(BistreError::with_detail(
            DiagnosticKey::ProviderRequestFailed,
            "mcp_result_type_unknown",
        )),
    }
}

/// An HTTP server's era, and for a legacy server its open session.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HttpEra {
    Modern,
    Legacy {
        session_id: Option<String>,
        protocol_version: String,
    },
}

#[derive(Debug, Clone)]
struct HttpEraEntry {
    server_id: String,
    era: HttpEra,
}

static HTTP_ERAS: LazyLock<Mutex<HashMap<String, HttpEraEntry>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

static HTTP_INIT_LOCKS: LazyLock<Mutex<HashMap<String, Arc<AsyncMutex<()>>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

static AUTH_EPOCHS: LazyLock<Mutex<HashMap<String, u64>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// Current monotonic auth epoch for `server_id` (bumped on token rotation/revocation, `A-134`).
#[must_use]
pub(crate) fn auth_epoch(server_id: &str) -> u64 {
    lock_or_recover(&AUTH_EPOCHS, "mcp_auth_epochs")
        .get(server_id)
        .copied()
        .unwrap_or(0)
}

/// Bumps `server_id`'s auth epoch so cached HTTP eras and listen fingerprints invalidate (`A-134`).
pub(crate) fn bump_auth_epoch(server_id: &str) -> u64 {
    let mut map = lock_or_recover(&AUTH_EPOCHS, "mcp_auth_epochs");
    if map.len() >= MAX_HTTP_ERAS && !map.contains_key(server_id) {
        map.clear();
    }
    let entry = map.entry(server_id.to_owned()).or_insert(0);
    *entry = entry.saturating_add(1);
    *entry
}

/// Per-key lock serializing concurrent `server/discover` / `initialize` and 404 session renewals.
pub(crate) fn http_init_lock(key: &str) -> Arc<AsyncMutex<()>> {
    let mut map = lock_or_recover(&HTTP_INIT_LOCKS, "mcp_http_init_locks");
    if let Some(lock) = map.get(key) {
        return Arc::clone(lock);
    }
    if map.len() >= MAX_HTTP_ERAS {
        map.retain(|_, lock| Arc::strong_count(lock) > 1);
    }
    let lock = Arc::new(AsyncMutex::new(()));
    map.insert(key.to_owned(), Arc::clone(&lock));
    lock
}

/// Cache key bound to server id, trimmed URL, and current auth epoch (`A-134`).
#[must_use]
pub(crate) fn http_era_key(server: &McpServerConfig) -> String {
    json!([server.id, server.url.trim(), auth_epoch(&server.id)]).to_string()
}

#[must_use]
pub(crate) fn cached_http_era(key: &str) -> Option<HttpEra> {
    lock_or_recover(&HTTP_ERAS, "mcp_http_eras")
        .get(key)
        .map(|e| e.era.clone())
}

/// Remembers `era` for `key` (bound to `server_id`).
pub(crate) fn remember_http_era(key: &str, server_id: &str, era: HttpEra) {
    let mut map = lock_or_recover(&HTTP_ERAS, "mcp_http_eras");
    if map.len() >= MAX_HTTP_ERAS && !map.contains_key(key) {
        map.clear();
    }
    map.insert(
        key.to_owned(),
        HttpEraEntry {
            server_id: server_id.to_owned(),
            era,
        },
    );
}

/// Forgets one server's era after a failed call, so the next call probes again.
pub(crate) fn forget_http_era(key: &str) {
    lock_or_recover(&HTTP_ERAS, "mcp_http_eras").remove(key);
}

/// Forgets every cached HTTP era belonging to `server_id` (used on token rotation, `A-134`).
pub(crate) fn forget_http_eras_for_server(server_id: &str) -> Vec<(String, HttpEra)> {
    let mut map = lock_or_recover(&HTTP_ERAS, "mcp_http_eras");
    let gone: Vec<String> = map
        .iter()
        .filter(|(_, v)| v.server_id == server_id)
        .map(|(k, _)| k.clone())
        .collect();
    gone.into_iter()
        .filter_map(|k| map.remove(&k).map(|e| (k, e.era)))
        .collect()
}

/// Forgets the eras of servers whose key is not in `kept` and returns them so legacy sessions close.
pub(crate) fn forget_http_eras_except<S: std::hash::BuildHasher>(
    kept: Option<&std::collections::HashSet<String, S>>,
) -> Vec<(String, HttpEra)> {
    let mut map = lock_or_recover(&HTTP_ERAS, "mcp_http_eras");
    let gone: Vec<String> = map
        .keys()
        .filter(|k| kept.is_none_or(|keep| !keep.contains(*k)))
        .cloned()
        .collect();
    gone.into_iter()
        .filter_map(|k| map.remove(&k).map(|e| (k, e.era)))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rpc_err(code: i64) -> BistreResult<Value> {
        Err(BistreError::with_detail(
            DiagnosticKey::ProviderRequestFailed,
            format!("mcp_rpc_error_{code};reason=x"),
        ))
    }

    fn detail(d: &str) -> BistreResult<Value> {
        Err(BistreError::with_detail(
            DiagnosticKey::ProviderRequestFailed,
            d,
        ))
    }

    #[test]
    fn the_probe_tells_modern_from_legacy_and_never_falls_back_on_a_modern_error()
    -> BistreResult<()> {
        let modern = json!({"result": {"resultType": "complete", "supportedVersions": ["2025-11-25", "2026-07-28"]}});
        assert_eq!(probe_verdict(Ok(modern))?, ProbeVerdict::Modern);
        let other = json!({"result": {"supportedVersions": ["2027-01-01"]}});
        let err = probe_verdict(Ok(other)).err().and_then(|e| e.detail_code);
        assert_eq!(
            err.as_deref(),
            Some("mcp_protocol_unsupported;reason=2027-01-01")
        );
        assert!(probe_verdict(rpc_err(-32022)).is_err());
        assert_eq!(probe_verdict(rpc_err(-32601))?, ProbeVerdict::Legacy);
        assert_eq!(probe_verdict(rpc_err(-32602))?, ProbeVerdict::Legacy);
        assert_eq!(
            probe_verdict(detail("mcp_stdio_timeout"))?,
            ProbeVerdict::Legacy
        );
        assert_eq!(probe_verdict(detail("mcp_http_404"))?, ProbeVerdict::Legacy);
        assert!(probe_verdict(detail("mcp_http_503")).is_err());
        assert!(probe_verdict(detail("mcp_stdio_eof")).is_err());
        Ok(())
    }

    #[test]
    fn only_a_complete_result_is_accepted_and_mrtr_payloads_parse_cleanly() {
        assert!(complete_result(&json!({"result": {"content": []}})).is_ok());
        assert!(complete_result(&json!({"result": {"resultType": "complete"}})).is_ok());
        let interim = json!({"result": {"resultType": "input_required", "inputRequests": {}}});
        assert_eq!(
            complete_result(&interim)
                .err()
                .and_then(|e| e.detail_code)
                .as_deref(),
            Some("mcp_input_required")
        );
        assert!(parse_input_required(&interim).is_none());
        let mrtr = json!({"result": {"resultType": "input_required", "requestState": "tok-1", "inputRequests": {"p": {"method": "ping"}}}});
        let parsed = parse_input_required(&mrtr);
        assert_eq!(
            parsed.as_ref().map(|m| m.request_state.as_str()),
            Some("tok-1")
        );
        assert!(complete_result(&json!({"result": {"resultType": "partial"}})).is_err());
    }

    #[test]
    fn modern_meta_is_added_to_every_params_shape() {
        let p = with_modern_meta(json!({"name": "t"}));
        assert_eq!(p.get("name").and_then(Value::as_str), Some("t"));
        assert_eq!(
            p.pointer("/_meta/io.modelcontextprotocol~1protocolVersion")
                .and_then(Value::as_str),
            Some(MCP_PROTOCOL_2026)
        );
        assert!(
            p.pointer("/_meta/io.modelcontextprotocol~1clientCapabilities")
                .is_some_and(Value::is_object)
        );
        assert_eq!(
            p.pointer("/_meta/io.modelcontextprotocol~1clientInfo/name")
                .and_then(Value::as_str),
            Some("Bistre")
        );
        assert!(
            with_modern_meta(Value::Null)
                .get("_meta")
                .is_some_and(Value::is_object)
        );
    }
}
