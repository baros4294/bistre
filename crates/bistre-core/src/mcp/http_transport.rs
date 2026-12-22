//! Lazy HTTP transport and wire framing for MCP servers: shares `PublicWebTransport` for remote
//! hosts (public IPs only, redirects refused), initializes the loopback client on first local call,
//! builds fail-closed headers, streams incremental `text/event-stream` replies, and enforces
//! bounded post-decompression reads (`D2-4`, `A-030`, `A-135`).

use std::sync::{Arc, OnceLock};
use std::time::Duration;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use reqwest::header::{ACCEPT, CONTENT_TYPE, HeaderMap, HeaderValue};
use reqwest::{Method, StatusCode, Url};
use serde_json::Value;

use crate::mcp::client::{MAX_MCP_HTTP_RESPONSE_BYTES, MCP_CALL_TIMEOUT, json_rpc_result};
use crate::mcp::mcp_cancel::CancellationToken;
use crate::ssrf::{PublicBody, PublicWebTransport};

const MCP_SESSION_HEADER: &str = "Mcp-Session-Id";

/// HTTP transport for user-configured MCP servers.
#[derive(Debug, Clone)]
pub struct McpHttpTransport {
    local: Arc<OnceLock<Result<reqwest::Client, BistreError>>>,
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

    fn local_client(&self) -> BistreResult<&reqwest::Client> {
        self.local
            .get_or_init(|| {
                crate::http_clients::loopback_client(Duration::from_secs(5), MCP_CALL_TIMEOUT)
                    .map_err(|_| {
                        BistreError::with_detail(DiagnosticKey::InternalError, "mcp_client_init")
                    })
            })
            .as_ref()
            .map_err(Clone::clone)
    }

    /// Sends a JSON `POST` and returns the raw streaming `reqwest::Response` limited to `max_open`.
    pub(super) async fn post_response(
        &self,
        url: &str,
        headers: HeaderMap,
        body: &Value,
        max_open: Duration,
    ) -> BistreResult<reqwest::Response> {
        let parsed = validate_remote_mcp_url(url, true)?;
        if !crate::net::is_loopback_url(parsed.as_str()) {
            return self
                .public
                .open_json_stream(parsed.as_str(), headers, Some(body), max_open)
                .await;
        }
        self.local_client()?
            .post(parsed)
            .headers(headers)
            .json(body)
            .timeout(max_open)
            .send()
            .await
            .map_err(|_| mcp_connect_err())
    }

    /// Sends a `GET` request to resume an interrupted SSE stream with `Last-Event-ID`.
    pub(super) async fn get_stream(
        &self,
        url: &str,
        headers: HeaderMap,
        max_open: Duration,
    ) -> BistreResult<reqwest::Response> {
        let parsed = validate_remote_mcp_url(url, true)?;
        if !crate::net::is_loopback_url(parsed.as_str()) {
            return self
                .public
                .open_json_stream(parsed.as_str(), headers, None, max_open)
                .await;
        }
        self.local_client()?
            .get(parsed)
            .headers(headers)
            .timeout(max_open)
            .send()
            .await
            .map_err(|_| mcp_connect_err())
    }

    /// Sends `body` and returns the response before its body is read (a listen stream).
    pub(super) async fn open_stream(
        &self,
        url: &str,
        headers: HeaderMap,
        body: &Value,
    ) -> BistreResult<reqwest::Response> {
        self.post_response(url, headers, body, crate::mcp_listen::LISTEN_STREAM_MAX)
            .await
    }

    /// Sends a bodiless `DELETE` (session close, zero JSON `null` body); only the status matters.
    pub(super) async fn delete(&self, url: &str, headers: HeaderMap) -> BistreResult<StatusCode> {
        let parsed = validate_remote_mcp_url(url, true)?;
        if !crate::net::is_loopback_url(parsed.as_str()) {
            return self
                .public
                .send_strict(
                    Method::DELETE,
                    parsed.as_str(),
                    headers,
                    PublicBody::Empty,
                    MAX_MCP_HTTP_RESPONSE_BYTES,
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
            .map_err(|_| mcp_connect_err())
    }

    /// SSRF-hardened form-encoded `POST` (OAuth 2.1 token refresh), failing closed on
    /// redirects and post-decompression truncation (`A-001`, `A-135`).
    pub(super) async fn post_form_strict(
        &self,
        url: &str,
        form: &[(String, String)],
        max_bytes: usize,
        allow_loopback: bool,
    ) -> BistreResult<(StatusCode, Vec<u8>)> {
        let parsed = validate_remote_mcp_url(url, allow_loopback)?;
        let mut headers = HeaderMap::new();
        headers.insert(ACCEPT, HeaderValue::from_static("application/json"));
        if !allow_loopback || !crate::net::is_loopback_url(parsed.as_str()) {
            return self
                .public
                .send_strict(
                    Method::POST,
                    parsed.as_str(),
                    headers,
                    PublicBody::Form(form),
                    max_bytes,
                )
                .await
                .map(|(status, _, body)| (status, body))
                .map_err(map_too_large);
        }
        let resp = self
            .local_client()?
            .post(parsed)
            .headers(headers)
            .header(CONTENT_TYPE, "application/x-www-form-urlencoded")
            .body(crate::ssrf::encode_form_urlencoded(form))
            .send()
            .await
            .map_err(|_| mcp_connect_err())?;
        read_local_strict(resp, max_bytes).await
    }
}

async fn read_local_strict(
    resp: reqwest::Response,
    max_bytes: usize,
) -> BistreResult<(StatusCode, Vec<u8>)> {
    let status = resp.status();
    let bytes = crate::http_clients::read_body_capped(
        resp,
        max_bytes,
        BistreError::with_detail(DiagnosticKey::McpRequestFailed, "mcp_read"),
        mcp_too_large_err(),
    )
    .await?;
    Ok((status, bytes))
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
    if let Ok(pv) = HeaderValue::from_str(spec.protocol_version) {
        headers.insert("MCP-Protocol-Version", pv);
    }
    if let Ok(m) = HeaderValue::from_str(spec.method) {
        headers.insert("Mcp-Method", m);
    }
    if let Some(tn) = spec.tool_name
        && let Ok(v) = HeaderValue::from_str(tn)
    {
        headers.insert("Mcp-Name", v);
    }
    if let Some(id) = spec.session_id
        && let Ok(v) = HeaderValue::from_str(id)
    {
        headers.insert(MCP_SESSION_HEADER, v);
    }
    if let Some(eid) = spec.last_event_id.filter(|s| !s.is_empty())
        && let Ok(v) = HeaderValue::from_str(eid)
    {
        headers.insert("Last-Event-ID", v);
    }
    if let Some(tok) = bearer_token.map(str::trim).filter(|t| !t.is_empty()) {
        let safe_scheme = Url::parse(url.trim()).is_ok_and(|parsed| {
            parsed.scheme() == "https"
                || (parsed.scheme() == "http" && crate::net::is_loopback_url(parsed.as_str()))
        });
        if !safe_scheme {
            return Err(BistreError::with_detail(
                DiagnosticKey::NetworkDestinationBlocked,
                "mcp_bearer_requires_https_or_loopback",
            ));
        }
        let clean: String = tok.chars().filter(|c| !c.is_control()).collect();
        let val = HeaderValue::from_str(&format!("Bearer {clean}")).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "mcp_bearer_not_a_header_value")
        })?;
        headers.insert(reqwest::header::AUTHORIZATION, val);
    }
    Ok(headers)
}

pub(super) fn header_str<'h>(headers: &'h HeaderMap, name: &str) -> Option<&'h str> {
    let Ok(s) = headers.get(name)?.to_str() else {
        return None;
    };
    Some(s)
}

pub(super) fn is_event_stream_content_type(headers: &HeaderMap) -> bool {
    header_str(headers, CONTENT_TYPE.as_str()).is_some_and(|ct| {
        ct.split(';')
            .next()
            .is_some_and(|mime| mime.trim().eq_ignore_ascii_case("text/event-stream"))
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

pub(super) fn handle_http_error(
    status: StatusCode,
    headers: &HeaderMap,
    bytes: &[u8],
) -> BistreResult<Value> {
    if let Ok(val) = serde_json::from_slice::<Value>(bytes)
        && val.get("jsonrpc").is_some()
        && val.pointer("/error/code").is_some_and(Value::is_i64)
    {
        return json_rpc_result(val);
    }
    if status == StatusCode::UNAUTHORIZED
        && header_str(headers, reqwest::header::WWW_AUTHENTICATE.as_str()).is_some_and(|h| {
            crate::mcp::oauth::parse_www_authenticate(h)
                .resource_metadata
                .is_some()
        })
    {
        return Err(BistreError::with_detail(
            DiagnosticKey::McpRequestFailed,
            "mcp_http_401;oauth_metadata_advertised",
        ));
    }
    Err(BistreError::with_detail(
        DiagnosticKey::McpRequestFailed,
        format!("mcp_http_{}", status.as_u16()),
    ))
}

pub(super) async fn read_http_body_bounded(
    mut resp: reqwest::Response,
    max_bytes: usize,
    timeout: Duration,
    cancel: &CancellationToken,
) -> BistreResult<Vec<u8>> {
    let deadline = tokio::time::Instant::now() + timeout;
    let mut body = Vec::new();
    loop {
        if cancel.is_cancelled() {
            return Err(mcp_cancelled_err());
        }
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            return Err(BistreError::with_detail(
                DiagnosticKey::McpRequestFailed,
                "mcp_timeout",
            ));
        }
        let chunk = tokio::select! {
            biased;
            () = cancel.cancelled() => return Err(mcp_cancelled_err()),
            next = tokio::time::timeout(remaining, resp.chunk()) => match next {
                Ok(Ok(Some(c))) => c,
                Ok(Ok(None)) => return Ok(body),
                Ok(Err(_)) => {
                    return Err(BistreError::with_detail(
                        DiagnosticKey::McpRequestFailed,
                        "mcp_read",
                    ));
                }
                Err(_) => {
                    return Err(BistreError::with_detail(
                        DiagnosticKey::McpRequestFailed,
                        "mcp_timeout",
                    ));
                }
            }
        };
        if body.len().saturating_add(chunk.len()) > max_bytes {
            return Err(mcp_too_large_err());
        }
        body.extend_from_slice(&chunk);
    }
}

/// Streams a Streamable HTTP `text/event-stream` response incrementally (`D2-4`, `A-135`),
/// returning as soon as `expected_id` arrives under per-chunk idle timeout, cancellation, and
/// hard byte cap. Captures any SSE `id:` into `last_event_id` for `Last-Event-ID` resumption.
pub(super) async fn stream_mcp_sse_response(
    mut resp: reqwest::Response,
    expected_id: Option<u64>,
    server_id: &str,
    cancel: &CancellationToken,
    last_event_id: &mut Option<String>,
) -> BistreResult<Value> {
    let mut framer = crate::sse::SseFramer::new();
    let mut read_bytes = 0_usize;
    let mut fallback: Option<Value> = None;
    loop {
        if cancel.is_cancelled() {
            return Err(mcp_cancelled_err());
        }
        let chunk = tokio::select! {
            biased;
            () = cancel.cancelled() => return Err(mcp_cancelled_err()),
            next = tokio::time::timeout(MCP_CALL_TIMEOUT, resp.chunk()) => match next {
                Ok(Ok(Some(c))) => c,
                Ok(Ok(None)) => break,
                Ok(Err(_)) => {
                    return Err(BistreError::with_detail(
                        DiagnosticKey::McpRequestFailed,
                        "mcp_sse_read",
                    ));
                }
                Err(_) => {
                    return Err(BistreError::with_detail(
                        DiagnosticKey::McpRequestFailed,
                        "mcp_sse_timeout",
                    ));
                }
            }
        };
        read_bytes = read_bytes.saturating_add(chunk.len());
        if read_bytes > MAX_MCP_HTTP_RESPONSE_BYTES {
            return Err(mcp_too_large_err());
        }
        let payloads = framer.push_bytes(&chunk)?;
        if let Some(eid) = framer.last_event_id() {
            *last_event_id = Some(eid.to_owned());
        }
        for payload in payloads {
            if let Some(matched) =
                inspect_sse_event(&payload, expected_id, server_id, &mut fallback)
            {
                return Ok(matched);
            }
        }
    }
    let tail = framer.finish();
    if let Some(eid) = framer.last_event_id() {
        *last_event_id = Some(eid.to_owned());
    }
    for payload in tail {
        if let Some(matched) = inspect_sse_event(&payload, expected_id, server_id, &mut fallback) {
            return Ok(matched);
        }
    }
    fallback
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::McpRequestFailed, "mcp_sse_empty"))
}

fn inspect_sse_event(
    payload: &str,
    expected_id: Option<u64>,
    server_id: &str,
    fallback: &mut Option<Value>,
) -> Option<Value> {
    let Ok(val) = serde_json::from_str::<Value>(payload) else {
        return None;
    };
    if val.get("method").and_then(Value::as_str) == Some("notifications/tools/list_changed") {
        crate::mcp_refresh::note_list_changed(server_id);
        return None;
    }
    if val.get("method").is_some() {
        return None;
    }
    if let Some(eid) = expected_id
        && val.get("id").and_then(Value::as_u64) == Some(eid)
    {
        return Some(val);
    }
    if val.get("result").is_some() || val.get("error").is_some() {
        *fallback = Some(val);
    }
    None
}

/// Validates an MCP HTTP URL (`A-030`): rejects embedded credentials, scoped zones, and private
/// RFC1918 addresses. Loopback is allowed only when `allow_loopback` is true (never remote registry).
pub(crate) fn validate_remote_mcp_url(raw: &str, allow_loopback: bool) -> BistreResult<Url> {
    let parsed = crate::net::parse_http_url_without_credentials(
        raw,
        "invalid_mcp_url",
        DiagnosticKey::InvalidInput,
        "invalid_mcp_url",
    )?;
    if crate::net::is_loopback_url(parsed.as_str()) {
        if allow_loopback {
            return Ok(parsed);
        }
        return Err(BistreError::with_detail(
            DiagnosticKey::NetworkDestinationBlocked,
            "mcp_loopback_requires_confirmation",
        ));
    }
    crate::ssrf::validate_public_url(parsed.as_str())
}

pub(super) fn mcp_cancelled_err() -> BistreError {
    BistreError::with_detail(DiagnosticKey::McpRequestFailed, "mcp_cancelled")
}

fn mcp_connect_err() -> BistreError {
    BistreError::with_detail(DiagnosticKey::McpRequestFailed, "mcp_connect")
}

fn mcp_too_large_err() -> BistreError {
    BistreError::with_detail(DiagnosticKey::McpRequestFailed, "mcp_response_too_large")
}

fn map_too_large(err: BistreError) -> BistreError {
    if err.detail_code.as_deref() == Some("response_too_large") {
        mcp_too_large_err()
    } else {
        err
    }
}
