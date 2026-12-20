//! Per-server Streamable HTTP MCP session state machine (`2026-07-28` stateless first with
//! `2025-11-25` session fallback, deduplicated init/renewal locks, and expired-session recovery).

use std::fmt;
use std::time::Duration;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use reqwest::StatusCode;
use serde_json::{Value, json};

use super::client::{
    MAX_MCP_HTTP_RESPONSE_BYTES, MCP_CALL_TIMEOUT, MCP_PROTOCOL_2025, MCP_PROTOCOL_2026,
    McpHttpTransport, json_rpc_result,
};
use super::http_transport::{
    McpHeaderSpec, handle_http_error, header_str, is_event_stream_content_type, mcp_headers,
    read_http_body_bounded, stream_mcp_sse_response, text_signals_expired_session,
};
use crate::mcp_era::{
    HttpEra, ProbeVerdict, cached_http_era, complete_result, forget_http_era, http_init_lock,
    probe_verdict, remember_http_era, with_modern_meta,
};

/// Maximum total duration for an active streaming SSE MCP tool call (`10 min`, `D2-4`).
const MCP_SSE_MAX_OPEN: Duration = Duration::from_mins(10);
const MCP_SESSION_HEADER: &str = "Mcp-Session-Id";

pub(super) fn request(id: u64, method: &str, params: &Value) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params })
}

fn is_rpc_answer(err: &BistreError) -> bool {
    err.detail_code
        .as_deref()
        .is_some_and(|d| d.starts_with("mcp_rpc_error_"))
}

fn is_expired_session_error(err: &BistreError) -> bool {
    err.detail_code
        .as_deref()
        .is_some_and(text_signals_expired_session)
}

/// Per-server MCP protocol state: the era, and for a legacy server its `Mcp-Session-Id`
/// with deduplicated renewal on expired-session responses.
pub(super) struct McpSession<'a> {
    pub(super) transport: &'a McpHttpTransport,
    pub(super) server_id: &'a str,
    pub(super) era_key: String,
    pub(super) url: &'a str,
    pub(super) bearer_token: Option<&'a str>,
    pub(super) session_id: Option<String>,
    pub(super) protocol_version: String,
    pub(super) renewed: bool,
    /// `2026-07-28`: `_meta` on every request, no session.
    pub(super) modern: bool,
}

impl fmt::Debug for McpSession<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("McpSession")
            .field("url", &self.url)
            .field("bearer_token", &self.bearer_token.map(|_| "[REDACTED]"))
            .field(
                "session_id",
                &self.session_id.as_ref().map(|_| "[REDACTED]"),
            )
            .field("protocol_version", &self.protocol_version)
            .field("renewed", &self.renewed)
            .field("modern", &self.modern)
            .finish()
    }
}

impl<'a> McpSession<'a> {
    pub(super) fn new(
        transport: &'a McpHttpTransport,
        server_id: &'a str,
        era_key: String,
        url: &'a str,
        bearer_token: Option<&'a str>,
    ) -> Self {
        Self {
            transport,
            server_id,
            era_key,
            url,
            bearer_token,
            session_id: None,
            protocol_version: String::new(),
            renewed: false,
            modern: false,
        }
    }

    pub(super) async fn open(&mut self) -> BistreResult<()> {
        MCP_PROTOCOL_2026.clone_into(&mut self.protocol_version);
        let probe = request(1, "server/discover", &with_modern_meta(json!({})));
        let answer = self.rpc("server/discover", None, &probe).await;
        if probe_verdict(answer)? == ProbeVerdict::Modern {
            self.modern = true;
        } else {
            self.initialize().await?;
        }
        Ok(())
    }

    pub(super) async fn ensure_ready(&mut self) -> BistreResult<()> {
        if let Some(era) = cached_http_era(&self.era_key) {
            self.resume(era);
            return Ok(());
        }
        let lock = http_init_lock(&self.era_key);
        let _guard = lock.lock().await;
        if let Some(era) = cached_http_era(&self.era_key) {
            self.resume(era);
            return Ok(());
        }
        self.open().await?;
        remember_http_era(&self.era_key, self.server_id, self.era());
        Ok(())
    }

    pub(super) fn resume(&mut self, era: HttpEra) {
        match era {
            HttpEra::Modern => {
                self.modern = true;
                MCP_PROTOCOL_2026.clone_into(&mut self.protocol_version);
            }
            HttpEra::Legacy {
                session_id,
                protocol_version,
            } => {
                self.session_id = session_id;
                self.protocol_version = protocol_version;
            }
        }
    }

    pub(super) fn era(&self) -> HttpEra {
        if self.modern {
            HttpEra::Modern
        } else {
            HttpEra::Legacy {
                session_id: self.session_id.clone(),
                protocol_version: self.protocol_version.clone(),
            }
        }
    }

    pub(super) fn params(&self, params: Value) -> Value {
        if self.modern {
            with_modern_meta(params)
        } else {
            params
        }
    }

    async fn renew_legacy_session(&mut self, stale_id: &str) -> BistreResult<()> {
        self.renewed = true;
        let lock = http_init_lock(&self.era_key);
        let _guard = lock.lock().await;
        if let Some(HttpEra::Legacy {
            session_id: Some(fresh),
            protocol_version,
        }) = cached_http_era(&self.era_key)
            && fresh != stale_id
        {
            self.session_id = Some(fresh);
            self.protocol_version = protocol_version;
            return Ok(());
        }
        self.session_id = None;
        self.initialize().await?;
        remember_http_era(&self.era_key, self.server_id, self.era());
        Ok(())
    }

    fn should_retry_expired_status(&self, status: StatusCode, method: &str, bytes: &[u8]) -> bool {
        status == StatusCode::BAD_REQUEST
            && !self.renewed
            && !matches!(method, "initialize" | "tools/call")
            && text_signals_expired_session(&String::from_utf8_lossy(bytes))
    }

    pub(super) async fn rpc(
        &mut self,
        method: &str,
        tool_name: Option<&str>,
        body: &Value,
    ) -> BistreResult<Value> {
        let req_id = body.get("id").and_then(Value::as_u64);
        loop {
            let sent_sid = self.session_id.clone();
            let spec = McpHeaderSpec {
                method,
                tool_name,
                session_id: sent_sid.as_deref(),
                protocol_version: &self.protocol_version,
                has_json_body: true,
            };
            let headers = mcp_headers(self.url, self.bearer_token, &spec)?;
            let resp = self
                .transport
                .post_response(self.url, headers, body, MCP_SSE_MAX_OPEN)
                .await?;
            let status = resp.status();
            let resp_headers = resp.headers().clone();
            if let Some(id) = header_str(&resp_headers, MCP_SESSION_HEADER)
                .filter(|v| !v.is_empty() && v.len() <= 256)
            {
                self.session_id = Some(id.to_owned());
            }
            if matches!(status, StatusCode::NOT_FOUND | StatusCode::GONE)
                && let Some(stale) = sent_sid.as_deref()
                && !self.renewed
                && method != "initialize"
            {
                self.renew_legacy_session(stale).await?;
                continue;
            }
            if !status.is_success() {
                let bytes =
                    read_http_body_bounded(resp, MAX_MCP_HTTP_RESPONSE_BYTES, MCP_CALL_TIMEOUT)
                        .await?;
                if let Some(stale) = sent_sid.as_deref()
                    && self.should_retry_expired_status(status, method, &bytes)
                {
                    self.renew_legacy_session(stale).await?;
                    continue;
                }
                return handle_http_error(status, &resp_headers, &bytes);
            }
            let val = decode_success_response(resp, &resp_headers, req_id, self.server_id).await?;
            return json_rpc_result(val);
        }
    }

    async fn initialize(&mut self) -> BistreResult<Value> {
        MCP_PROTOCOL_2025.clone_into(&mut self.protocol_version);
        let init_body = json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {
                "protocolVersion": MCP_PROTOCOL_2025,
                "capabilities": {},
                "clientInfo": { "name": "Bistre", "version": crate::CORE_VERSION }
            }
        });
        let resp = Box::pin(self.rpc("initialize", None, &init_body)).await?;
        complete_result(&resp)?
            .get("protocolVersion")
            .and_then(Value::as_str)
            .filter(|v| !v.is_empty())
            .ok_or_else(|| {
                BistreError::with_detail(
                    DiagnosticKey::ProviderRequestFailed,
                    "mcp_initialize_no_version",
                )
            })?
            .clone_into(&mut self.protocol_version);
        let notif = json!({ "jsonrpc": "2.0", "method": "notifications/initialized" });
        let spec = McpHeaderSpec {
            method: "notifications/initialized",
            tool_name: None,
            session_id: self.session_id.as_deref(),
            protocol_version: &self.protocol_version,
            has_json_body: true,
        };
        if let Ok(headers) = mcp_headers(self.url, self.bearer_token, &spec)
            && let Err(err) = self
                .transport
                .post_response(self.url, headers, &notif, MCP_CALL_TIMEOUT)
                .await
        {
            tracing::debug!(
                key = err.key.as_key(),
                "mcp notifications/initialized ignored"
            );
        }
        Ok(resp)
    }

    pub(super) async fn close(&mut self) {
        let Some(id) = self.session_id.take() else {
            return;
        };
        let spec = McpHeaderSpec {
            method: "session/close",
            tool_name: None,
            session_id: Some(&id),
            protocol_version: &self.protocol_version,
            has_json_body: false,
        };
        let headers = match mcp_headers(self.url, self.bearer_token, &spec) {
            Ok(h) => h,
            Err(err) => {
                tracing::warn!(key = err.key.as_key(), "mcp session close skipped");
                return;
            }
        };
        if let Err(err) = self.transport.delete(self.url, headers).await {
            tracing::debug!(key = err.key.as_key(), "mcp session close failed");
        }
    }

    pub(super) async fn settle(&mut self, answer: BistreResult<Value>) -> BistreResult<Value> {
        match &answer {
            Ok(_) => remember_http_era(&self.era_key, self.server_id, self.era()),
            Err(err) if is_rpc_answer(err) && !is_expired_session_error(err) => {
                remember_http_era(&self.era_key, self.server_id, self.era());
            }
            Err(_) => {
                forget_http_era(&self.era_key);
                self.close().await;
            }
        }
        answer
    }
}

async fn decode_success_response(
    resp: reqwest::Response,
    resp_headers: &reqwest::header::HeaderMap,
    req_id: Option<u64>,
    server_id: &str,
) -> BistreResult<Value> {
    if is_event_stream_content_type(resp_headers) {
        return stream_mcp_sse_response(resp, req_id, server_id).await;
    }
    let bytes = read_http_body_bounded(resp, MAX_MCP_HTTP_RESPONSE_BYTES, MCP_CALL_TIMEOUT).await?;
    serde_json::from_slice::<Value>(&bytes)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "mcp_json"))
}

/// Task polls on the HTTP session that launched the tool call.
pub(super) struct HttpTaskRpc<'s, 'a>(pub(super) &'s mut McpSession<'a>, pub(super) u64);

impl crate::mcp_tasks::TaskRpc for HttpTaskRpc<'_, '_> {
    async fn call(&mut self, method: &'static str, params: Value) -> BistreResult<Value> {
        self.1 += 1;
        let body = request(self.1, method, &self.0.params(params));
        self.0.rpc(method, None, &body).await
    }
}

#[cfg(test)]
#[path = "mcp_http_tests.rs"]
mod tests;
