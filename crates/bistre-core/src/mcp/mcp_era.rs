//! MCP protocol era handling shared by the stdio and Streamable HTTP clients (MCP
//! `2026-07-28` versioning): per-request `_meta`, the `server/discover` probe verdict,
//! `resultType` / Multi Round-Trip Requests (`MRTR`), bounded tool discovery, and the per-server
//! HTTP era cache with init locks and auth epochs.

#[cfg(feature = "desktop-host")]
use std::collections::BTreeMap;
use std::collections::HashMap;
use std::ops::RangeInclusive;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, lock_or_recover};
use serde_json::{Map, Value, json};
use tokio::sync::Mutex as AsyncMutex;

use crate::mcp::{MCP_PROTOCOL_2026, McpServerConfig};

/// How long `server/discover` waits before failing fast; on stdio, silence means a legacy server.
pub(crate) const MCP_DISCOVER_PROBE_TIMEOUT: Duration = Duration::from_secs(10);
/// JSON-RPC error codes the MCP spec reserves for itself (`UnsupportedProtocolVersion` = `-32022`).
const MCP_SPEC_ERROR_CODES: RangeInclusive<i64> = -32099..=-32020;
/// Most HTTP servers whose era (and legacy session) is remembered at once.
pub(crate) const MAX_HTTP_ERAS: usize = 64;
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

pub(crate) use crate::mcp::mcp_support::{BoundedLru, wrap_mcp_result};
use crate::mcp::mcp_support::{keyed_async_lock, mcp_err};

/// Stable session fingerprint for a stdio MCP server config using a BLAKE3 digest of the sorted
/// resolved `env` map (never plaintext env secrets).
#[cfg(feature = "desktop-host")]
#[must_use]
pub(crate) fn stdio_session_fingerprint(
    server: &McpServerConfig,
    resolved_env: &BTreeMap<String, String>,
) -> String {
    let env_digest = crate::mcp::mcp_vault::env_digest_hex(resolved_env);
    json!([server.command, server.args, env_digest]).to_string()
}

/// Legacy `initialize` request `params` shared by HTTP and stdio MCP handshakes.
pub(super) fn init_params() -> Value {
    json!({
        "protocolVersion": crate::mcp::MCP_PROTOCOL_2025,
        "capabilities": {},
        "clientInfo": { "name": "Bistre", "version": crate::CORE_VERSION }
    })
}

/// Extracts the negotiated `protocolVersion` from an `initialize` JSON-RPC response.
pub(super) fn parse_init_version(resp: &Value) -> BistreResult<String> {
    complete_result(resp)?
        .get("protocolVersion")
        .and_then(Value::as_str)
        .filter(|v| !v.is_empty())
        .map(str::to_owned)
        .ok_or_else(|| mcp_err("mcp_initialize_no_version"))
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
                .ok_or_else(|| mcp_err("mcp_discover_no_versions"))?;
            if supported
                .iter()
                .any(|v| v.as_str() == Some(MCP_PROTOCOL_2026))
            {
                return Ok(ProbeVerdict::Modern);
            }
            let list: Vec<&str> = supported.iter().filter_map(Value::as_str).collect();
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

/// The `tools/list` params for the page after `cursor` (the first page has none).
pub(crate) fn tools_list_params(cursor: Option<&str>) -> Value {
    cursor.map_or_else(|| json!({}), |c| json!({ "cursor": c }))
}

/// How long a tool list may be cached (`2026-07-28` `CacheableResult`), over every page read.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct ListCache {
    pub(crate) ttl_ms: Option<u64>,
    pub(crate) private: bool,
}

impl ListCache {
    fn merge(&mut self, page: &Value) {
        if let Some(ttl) = page.get("ttlMs").and_then(Value::as_u64) {
            self.ttl_ms = Some(self.ttl_ms.map_or(ttl, |t| t.min(ttl)));
        }
        self.private |= page.get("cacheScope").and_then(Value::as_str) == Some("private");
    }
}

/// Adds one `tools/list` page's tools up to [`MAX_MCP_TOOLS_PER_SERVER`], updates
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
    let result = resp.get("result").ok_or_else(|| mcp_err("mcp_no_result"))?;
    match result.get("resultType").and_then(Value::as_str) {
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
    pub(super) fn next_page(&mut self) -> Option<(u64, Value)> {
        if self.page >= MAX_TOOL_LIST_PAGES || (self.page > 0 && self.cursor.is_none()) {
            return None;
        }
        let page = self.page;
        self.page += 1;
        Some((page, tools_list_params(self.cursor.as_deref())))
    }

    pub(super) fn push(&mut self, resp: &Value) -> BistreResult<()> {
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
    generation: u64,
}

/// Result of installing a fresh or renewed HTTP era under `http_init_lock`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct InstalledHttpEra {
    pub(crate) generation: u64,
    pub(crate) replaced: Option<HttpEra>,
}

static NEXT_HTTP_ERA_GENERATION: AtomicU64 = AtomicU64::new(1);

fn next_http_era_generation() -> u64 {
    NEXT_HTTP_ERA_GENERATION.fetch_add(1, Ordering::Relaxed)
}

static HTTP_ERAS: LazyLock<Mutex<BoundedLru<HttpEraEntry>>> =
    LazyLock::new(|| Mutex::new(BoundedLru::new(MAX_HTTP_ERAS)));

static HTTP_INIT_LOCKS: LazyLock<Mutex<HashMap<String, Arc<AsyncMutex<()>>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

static AUTH_EPOCHS: LazyLock<Mutex<BoundedLru<u64>>> =
    LazyLock::new(|| Mutex::new(BoundedLru::new(MAX_HTTP_ERAS)));

/// Current monotonic auth epoch for `server_id` (bumped on token rotation/revocation).
#[must_use]
pub(crate) fn auth_epoch(server_id: &str) -> u64 {
    lock_or_recover(&AUTH_EPOCHS, "mcp_auth_epochs")
        .get(server_id)
        .copied()
        .unwrap_or(0)
}

/// Bumps `server_id`'s auth epoch so cached HTTP eras and listen fingerprints invalidate.
pub(crate) fn bump_auth_epoch(server_id: &str) -> u64 {
    let mut map = lock_or_recover(&AUTH_EPOCHS, "mcp_auth_epochs");
    let next = map.get(server_id).copied().unwrap_or(0).saturating_add(1);
    map.insert(server_id.to_owned(), next);
    next
}

/// Per-key lock serializing concurrent `server/discover` / `initialize` and 404 session renewals.
pub(crate) fn http_init_lock(key: &str) -> Arc<AsyncMutex<()>> {
    keyed_async_lock(&HTTP_INIT_LOCKS, "mcp_http_init_locks", key, MAX_HTTP_ERAS)
}

/// Cache key bound to server id, trimmed URL, and current auth epoch.
#[must_use]
pub(crate) fn http_era_key(server: &McpServerConfig) -> String {
    json!([server.id, server.url.trim(), auth_epoch(&server.id)]).to_string()
}

#[must_use]
pub(crate) fn cached_http_era(key: &str) -> Option<HttpEra> {
    cached_http_era_with_generation(key).map(|(era, _)| era)
}

/// Reads the cached HTTP era together with its monotonic generation.
#[must_use]
pub(crate) fn cached_http_era_with_generation(key: &str) -> Option<(HttpEra, u64)> {
    lock_or_recover(&HTTP_ERAS, "mcp_http_eras")
        .get(key)
        .map(|e| (e.era.clone(), e.generation))
}

/// Installs a freshly opened or renewed `era` for `key` (bound to `server_id`) with a new
/// monotonic generation, returning the new generation and any replaced era for the same key.
pub(crate) fn install_http_era(key: &str, server_id: &str, era: HttpEra) -> InstalledHttpEra {
    let generation = next_http_era_generation();
    let replaced = lock_or_recover(&HTTP_ERAS, "mcp_http_eras")
        .insert(
            key.to_owned(),
            HttpEraEntry {
                server_id: server_id.to_owned(),
                era,
                generation,
            },
        )
        .map(|prev| prev.era);
    InstalledHttpEra {
        generation,
        replaced,
    }
}

/// Generation-checked update of a cached HTTP era.
///
/// Preserves `expected_generation` when `era` is unchanged, advances the generation when `era`
/// changed (e.g. rotated `Mcp-Session-Id`), and returns `None` if `key` is absent or belongs to
/// a different generation.
#[must_use]
pub(crate) fn update_http_era_if_generation(
    key: &str,
    expected_generation: u64,
    era: HttpEra,
) -> Option<u64> {
    let mut map = lock_or_recover(&HTTP_ERAS, "mcp_http_eras");
    let entry = map.get_mut(key)?;
    if entry.generation != expected_generation {
        return None;
    }
    if entry.era == era {
        return Some(expected_generation);
    }
    let next_generation = next_http_era_generation();
    entry.era = era;
    entry.generation = next_generation;
    Some(next_generation)
}

/// Evicts `key` only when its cached generation matches `expected_generation`.
#[must_use]
pub(crate) fn forget_http_era_if_generation(key: &str, expected_generation: u64) -> bool {
    lock_or_recover(&HTTP_ERAS, "mcp_http_eras")
        .remove_if(key, |e| e.generation == expected_generation)
        .is_some()
}

fn drain_http_eras(mut pred: impl FnMut(&str, &HttpEraEntry) -> bool) -> Vec<(String, HttpEra)> {
    lock_or_recover(&HTTP_ERAS, "mcp_http_eras")
        .remove_where(&mut pred)
        .into_iter()
        .map(|(k, e)| (k, e.era))
        .collect()
}

/// Forgets every cached HTTP era belonging to `server_id` (used on token rotation).
pub(crate) fn forget_http_eras_for_server(server_id: &str) -> Vec<(String, HttpEra)> {
    drain_http_eras(|_, e| e.server_id == server_id)
}

/// Forgets the eras of servers whose key is not in `kept` and returns them so legacy sessions close.
pub(crate) fn forget_http_eras_except<S: std::hash::BuildHasher>(
    kept: Option<&std::collections::HashSet<String, S>>,
) -> Vec<(String, HttpEra)> {
    drain_http_eras(|k, _| kept.is_none_or(|keep| !keep.contains(k)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tool_spill::err_mcp;

    fn rpc_err(code: i64) -> BistreResult<Value> {
        Err(err_mcp(format!("mcp_rpc_error_{code};reason=x")))
    }

    fn detail(d: &str) -> BistreResult<Value> {
        Err(err_mcp(d))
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

    fn legacy_era(sid: &str) -> HttpEra {
        HttpEra::Legacy {
            session_id: Some(sid.to_owned()),
            protocol_version: crate::mcp::MCP_PROTOCOL_2025.to_owned(),
        }
    }

    #[test]
    fn http_era_cas_preserves_same_gen_bumps_on_rotation_and_rejects_aba() {
        let _shared = crate::mcp::mcp_support::HTTP_ERAS_TEST_LOCK.blocking_read();
        let key = "test-http-era-cas-key";
        let srv = "test-http-era-cas-srv";

        let s1 = legacy_era("s1");
        let s1_rot = legacy_era("s1-rotated");
        let s2 = legacy_era("s2");

        let inst1 = install_http_era(key, srv, s1.clone());
        assert_eq!(inst1.replaced, None);
        assert_eq!(
            cached_http_era_with_generation(key),
            Some((s1.clone(), inst1.generation))
        );

        // Identical era keeps the current generation.
        assert_eq!(
            update_http_era_if_generation(key, inst1.generation, s1.clone()),
            Some(inst1.generation)
        );

        // Rotated Mcp-Session-Id advances the generation and rejects the stale generation.
        let rotated_gen = update_http_era_if_generation(key, inst1.generation, s1_rot.clone());
        assert!(rotated_gen.is_some_and(|g| g > inst1.generation));
        let rotated_gen = rotated_gen.unwrap_or(0);
        assert_eq!(
            update_http_era_if_generation(key, inst1.generation, s1.clone()),
            None
        );
        assert!(!forget_http_era_if_generation(key, inst1.generation));

        // Lock-held renewal replaces the era and rejects prior generations.
        let inst2 = install_http_era(key, srv, s2.clone());
        assert_eq!(inst2.replaced, Some(s1_rot));
        assert!(inst2.generation > rotated_gen);
        assert_eq!(
            update_http_era_if_generation(key, rotated_gen, s1.clone()),
            None
        );
        assert!(!forget_http_era_if_generation(key, rotated_gen));
        assert_eq!(cached_http_era(key), Some(s2));

        // ABA: evict and re-install the original session; the old generation is still rejected.
        assert!(forget_http_era_if_generation(key, inst2.generation));
        assert_eq!(cached_http_era(key), None);
        let inst3 = install_http_era(key, srv, s1.clone());
        assert!(inst3.generation > inst2.generation);
        assert!(!forget_http_era_if_generation(key, inst1.generation));
        assert!(forget_http_era_if_generation(key, inst3.generation));
    }
}
