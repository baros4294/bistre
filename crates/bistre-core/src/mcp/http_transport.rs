//! Lazy HTTP transport and wire framing for MCP servers: shares `PublicWebTransport` for remote
//! hosts (public IPs only, redirects refused), initializes the loopback client on first local call,
//! builds fail-closed headers, streams incremental `text/event-stream` replies, and enforces
//! bounded post-decompression reads (`D2-4`).

use bistre_protocol::ThinDeserialize;
use std::borrow::Cow;
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use bistre_protocol::finish::OptStr;
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use serde::Serialize;
use serde::de::IgnoredAny;
use serde_json::value::RawValue;

use crate::mcp::client::{MAX_MCP_HTTP_RESPONSE_BYTES, MCP_CALL_TIMEOUT};
use crate::mcp::mcp_support::{CancellationToken, mcp_err};
use crate::mcp::mcp_wire::JsonRpcResponse;
use crate::tool_spill::{err_blocked, err_internal, err_invalid};
use bistre_platform::http_clients::{HttpClient, HttpResponse};
use bistre_platform::http_types::{
    ACCEPT, AUTHORIZATION, CONTENT_TYPE, HeaderMap, HeaderValue, Method, StatusCode,
};
use bistre_platform::ssrf::{PublicBody, PublicWebTransport};
use bistre_protocol::url_parse::Url;

const MCP_SESSION_HEADER: &str = "Mcp-Session-Id";

/// HTTP transport for user-configured MCP servers.
#[derive(Debug, Clone)]
pub struct McpHttpTransport {
    local: Arc<OnceLock<Result<HttpClient, BistreError>>>,
    public: PublicWebTransport,
}

impl Default for McpHttpTransport {
    fn default() -> Self {
        Self::new()
    }
}

impl McpHttpTransport {
    pub fn new() -> Self {
        Self::with_public(PublicWebTransport::new())
    }

    /// Shares an existing [`PublicWebTransport`] instance instead of allocating a second client pool.
    pub(crate) fn with_public(public: PublicWebTransport) -> Self {
        Self {
            local: Arc::new(OnceLock::new()),
            public,
        }
    }

    fn local_client(&self) -> BistreResult<&HttpClient> {
        self.local
            .get_or_init(|| {
                bistre_platform::http_clients::loopback_client(
                    Duration::from_secs(5),
                    MCP_CALL_TIMEOUT,
                )
                .map_err(|_| err_internal("mcp_client_init"))
            })
            .as_ref()
            .map_err(Clone::clone)
    }

    /// Sends a pre-encoded JSON `POST` (when `body` is `Some`) or SSE resume `GET` (when `body`
    /// is `None`), returning the raw streaming [`HttpResponse`] limited to `max_open`.
    pub(super) async fn open_json_bytes(
        &self,
        url: &str,
        mut headers: HeaderMap,
        body: Option<Vec<u8>>,
        max_open: Duration,
    ) -> BistreResult<HttpResponse> {
        let parsed = validate_remote_mcp_url(url, true)?;
        if !bistre_platform::net::is_loopback_url(parsed.as_str()) {
            return self
                .public
                .open_json_stream(parsed.as_str(), headers, body, max_open)
                .await;
        }
        let client = self.local_client()?;
        let req = match body {
            Some(bytes) => {
                if !headers.contains_key(CONTENT_TYPE) {
                    headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
                }
                client.post(parsed).body(bytes)
            }
            None => client.get(parsed),
        };
        req.headers(headers)
            .timeout(max_open)
            .send()
            .await
            .map_err(|err| {
                if err.is_timeout() {
                    mcp_err("mcp_timeout")
                } else {
                    mcp_err("mcp_connect")
                }
            })
    }

    /// Sends a typed JSON `POST` (when `body` is `Some`) or SSE resume `GET` (when `body` is
    /// `None`), returning the raw streaming [`HttpResponse`] limited to `max_open`.
    pub(super) async fn open_json_response<T: Serialize + ?Sized>(
        &self,
        url: &str,
        headers: HeaderMap,
        body: Option<&T>,
        max_open: Duration,
    ) -> BistreResult<HttpResponse> {
        let bytes = body
            .map(|payload| serde_json::to_vec(payload).map_err(|_| err_invalid("mcp_json_encode")))
            .transpose()?;
        self.open_json_bytes(url, headers, bytes, max_open).await
    }

    /// Sends `body` and returns the response before its body is read (a listen stream).
    pub(super) async fn open_stream<T: Serialize + ?Sized>(
        &self,
        url: &str,
        headers: HeaderMap,
        body: &T,
    ) -> BistreResult<HttpResponse> {
        self.open_json_response(
            url,
            headers,
            Some(body),
            crate::mcp_listen::LISTEN_STREAM_MAX,
        )
        .await
    }

    /// Sends a bodiless `DELETE` (session close, zero JSON `null` body); only the status matters.
    pub(super) async fn delete(&self, url: &str, headers: HeaderMap) -> BistreResult<StatusCode> {
        let parsed = validate_remote_mcp_url(url, true)?;
        if !bistre_platform::net::is_loopback_url(parsed.as_str()) {
            let scope = bistre_protocol::NetworkHostScope::allow_hosts(parsed.host_str());
            return self
                .public
                .send_strict(
                    Method::DELETE,
                    parsed.as_str(),
                    headers,
                    PublicBody::Empty,
                    MAX_MCP_HTTP_RESPONSE_BYTES,
                    &scope,
                )
                .await
                .map(|(status, _, _)| status)
                .map_err(map_too_large);
        }
        self.local_client()?
            .delete(parsed)
            .headers(headers)
            .send()
            .await
            .map(|resp| resp.status())
            .map_err(|_| mcp_err("mcp_connect"))
    }
}

pub(super) struct McpHeaderSpec<'a> {
    pub(super) method: &'a str,
    pub(super) tool_name: Option<&'a str>,
    pub(super) session_id: Option<&'a str>,
    pub(super) protocol_version: &'a str,
    pub(super) has_json_body: bool,
    pub(super) last_event_id: Option<&'a str>,
}

pub(super) fn mcp_headers(
    url: &str,
    bearer_token: Option<&str>,
    spec: &McpHeaderSpec<'_>,
) -> BistreResult<HeaderMap> {
    let mut headers = HeaderMap::new();
    if spec.has_json_body {
        headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
    }
    headers.insert(
        ACCEPT,
        HeaderValue::from_static("application/json, text/event-stream"),
    );
    for (name, val) in [
        ("MCP-Protocol-Version", Some(spec.protocol_version)),
        ("Mcp-Method", Some(spec.method)),
        ("Mcp-Name", spec.tool_name),
        (MCP_SESSION_HEADER, spec.session_id),
        (
            "Last-Event-ID",
            spec.last_event_id.filter(|s| !s.is_empty()),
        ),
    ] {
        if let Some(raw) = val
            && let Ok(v) = HeaderValue::from_str(raw)
        {
            headers.insert(name, v);
        }
    }
    if let Some(tok) = bearer_token.map(str::trim).filter(|t| !t.is_empty()) {
        let safe_scheme = Url::parse(url.trim()).is_ok_and(|parsed| {
            parsed.scheme() == "https"
                || (parsed.scheme() == "http"
                    && bistre_platform::net::is_loopback_url(parsed.as_str()))
        });
        if !safe_scheme {
            return Err(err_blocked("mcp_bearer_requires_https_or_loopback"));
        }
        let clean: String = tok.chars().filter(|c| !c.is_control()).collect();
        let val = HeaderValue::from_str(&format!("Bearer {clean}"))
            .map_err(|_| err_invalid("mcp_bearer_not_a_header_value"))?;
        headers.insert(AUTHORIZATION, val);
    }
    Ok(headers)
}

pub(super) fn header_str<'h>(headers: &'h HeaderMap, name: &str) -> Option<&'h str> {
    match headers.get(name)?.to_str() {
        Ok(val) => Some(val),
        Err(_) => None,
    }
}

pub(super) fn is_content_type(headers: &HeaderMap, expected_mime: &str) -> bool {
    header_str(headers, CONTENT_TYPE.as_str()).is_some_and(|ct| {
        ct.split(';')
            .next()
            .is_some_and(|mime| mime.trim().eq_ignore_ascii_case(expected_mime))
    })
}

pub(super) fn text_signals_expired_session(text: &str) -> bool {
    let lower = text.to_ascii_lowercase();
    lower.contains("session")
        && (lower.contains("expired")
            || lower.contains("not found")
            || lower.contains("invalid")
            || lower.contains("unknown")
            || lower.contains("terminated")
            || lower.contains("missing"))
}

#[derive(ThinDeserialize)]
#[thin_serde(bound(deserialize = "'de: 'a"))]
struct HttpJsonRpcErrorBody<'a> {
    code: i64,
    #[thin_serde(default)]
    message: OptStr<'a>,
}

#[derive(ThinDeserialize)]
#[thin_serde(bound(deserialize = "'de: 'a"))]
struct HttpJsonRpcErrorEnvelope<'a> {
    #[thin_serde(rename = "jsonrpc")]
    _jsonrpc: IgnoredAny,
    error: HttpJsonRpcErrorBody<'a>,
}

pub(super) fn handle_http_error(
    status: StatusCode,
    _headers: &HeaderMap,
    bytes: &[u8],
) -> BistreResult<JsonRpcResponse> {
    if let Ok(text) = std::str::from_utf8(bytes)
        && let Ok(env) = serde_json::from_str::<HttpJsonRpcErrorEnvelope<'_>>(text)
    {
        let mut detail = format!("mcp_rpc_error_{}", env.error.code);
        if let Some(msg) = env
            .error
            .message
            .as_deref()
            .map(crate::finish::sanitize_reason)
            .filter(|m| !m.is_empty())
        {
            detail.push_str(";reason=");
            detail.push_str(&msg);
        }
        return Err(mcp_err(detail));
    }
    Err(mcp_err(format!("mcp_http_{}", status.as_u16())))
}

async fn next_http_chunk(
    resp: &mut HttpResponse,
    timeout: Duration,
    cancel: &CancellationToken,
    read_detail: &'static str,
    timeout_detail: &'static str,
) -> BistreResult<Option<impl std::ops::Deref<Target = [u8]> + use<>>> {
    if cancel.is_cancelled() {
        return Err(mcp_err("mcp_cancelled"));
    }
    tokio::select! {
        biased;
        () = cancel.cancelled() => Err(mcp_err("mcp_cancelled")),
        next = tokio::time::timeout(timeout, resp.chunk()) => match next {
            Ok(Ok(chunk)) => Ok(chunk),
            Ok(Err(_)) => Err(mcp_err(read_detail)),
            Err(_) => Err(mcp_err(timeout_detail)),
        }
    }
}

pub(super) async fn read_http_body_bounded(
    mut resp: HttpResponse,
    max_bytes: usize,
    timeout: Duration,
    cancel: &CancellationToken,
) -> BistreResult<Vec<u8>> {
    let deadline = tokio::time::Instant::now() + timeout;
    let mut body = Vec::new();
    loop {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            return Err(mcp_err("mcp_timeout"));
        }
        let Some(chunk) =
            next_http_chunk(&mut resp, remaining, cancel, "mcp_read", "mcp_timeout").await?
        else {
            return Ok(body);
        };
        if body.len().saturating_add(chunk.len()) > max_bytes {
            return Err(mcp_err("mcp_response_too_large"));
        }
        body.extend_from_slice(&chunk);
    }
}

/// Streams a Streamable HTTP `text/event-stream` response incrementally (`D2-4`),
/// returning as soon as `expected_id` arrives under the shared `SseResumeState` deadline,
/// per-chunk idle timeout, cancellation, and cumulative byte cap. Captures any SSE `id:`
/// into `state.last_event_id` for `Last-Event-ID` resumption.
pub(super) async fn stream_mcp_sse_response(
    mut resp: HttpResponse,
    expected_id: Option<u64>,
    server_id: &str,
    cancel: &CancellationToken,
    state: &mut super::http_sse::SseResumeState,
) -> BistreResult<JsonRpcResponse> {
    let mut framer = crate::sse::SseFramer::new();
    let check_batch = |framer: &crate::sse::SseFramer,
                       payloads: &[String],
                       last_event_id: &mut Option<String>| {
        if let Some(eid) = framer.last_event_id() {
            *last_event_id = Some(eid.to_owned());
        }
        payloads
            .iter()
            .find_map(|p| inspect_sse_event(p, expected_id, server_id))
    };
    loop {
        let remaining = state.remaining_time();
        if remaining.is_zero() {
            return Err(mcp_err("mcp_sse_timeout"));
        }
        let chunk_timeout = remaining.min(MCP_CALL_TIMEOUT);
        let Some(chunk) = next_http_chunk(
            &mut resp,
            chunk_timeout,
            cancel,
            "mcp_sse_read",
            "mcp_sse_timeout",
        )
        .await?
        else {
            break;
        };
        if chunk.len() > state.remaining_bytes {
            return Err(mcp_err("mcp_response_too_large"));
        }
        state.remaining_bytes -= chunk.len();
        let payloads = framer.push_bytes(&chunk)?;
        if let Some(matched) = check_batch(&framer, &payloads, &mut state.last_event_id) {
            return Ok(matched);
        }
    }
    let tail = framer.finish();
    if let Some(matched) = check_batch(&framer, &tail, &mut state.last_event_id) {
        return Ok(matched);
    }
    Err(mcp_err("mcp_sse_empty"))
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct McpSseEnvelope<'a> {
    #[thin_serde(borrow)]
    method: Option<&'a RawValue>,
    #[thin_serde(borrow)]
    id: Option<&'a RawValue>,
}

fn inspect_sse_event(
    payload: &str,
    expected_id: Option<u64>,
    server_id: &str,
) -> Option<JsonRpcResponse> {
    let Ok(env) = serde_json::from_str::<McpSseEnvelope<'_>>(payload) else {
        return None;
    };
    if let Some(method_raw) = env.method {
        if crate::ok_opt(serde_json::from_str::<Cow<'_, str>>(method_raw.get())).as_deref()
            == Some("notifications/tools/list_changed")
        {
            crate::mcp_refresh::note_list_changed(server_id);
        }
        return None;
    }
    let id = env
        .id
        .and_then(|raw| crate::ok_opt(raw.get().trim().parse::<u64>()))?;
    if expected_id != Some(id) {
        return None;
    }
    crate::ok_opt(serde_json::from_str::<JsonRpcResponse>(payload))
}

/// Validates an MCP HTTP URL: rejects embedded credentials, scoped zones, and private
/// RFC1918 addresses. Loopback is allowed only when `allow_loopback` is true (never remote registry).
pub(crate) fn validate_remote_mcp_url(raw: &str, allow_loopback: bool) -> BistreResult<Url> {
    let parsed = bistre_platform::net::parse_http_url_without_credentials(
        raw,
        "invalid_mcp_url",
        DiagnosticKey::InvalidInput,
        "invalid_mcp_url",
    )?;
    if bistre_platform::net::is_loopback_url(parsed.as_str()) {
        if allow_loopback {
            return Ok(parsed);
        }
        return Err(err_blocked("mcp_loopback_requires_confirmation"));
    }
    bistre_platform::ssrf::validate_public_url(parsed.as_str())
}

fn map_too_large(err: BistreError) -> BistreError {
    if err.detail_code.as_deref() == Some("response_too_large") {
        mcp_err("mcp_response_too_large")
    } else {
        err
    }
}
