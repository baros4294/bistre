//! Per-server Streamable HTTP MCP session state machine (`2026-07-28` stateless first with
//! `2025-11-25` session fallback, deduplicated init/renewal locks, and expired-session recovery).

use std::fmt;
use std::time::Duration;

use bistre_crypto::LocalSecretVault;
use bistre_protocol::BistreResult;
use http::StatusCode;
use http::header::HeaderMap;
use serde_json::{Value, json};

use super::client::{
    MAX_MCP_HTTP_RESPONSE_BYTES, MCP_CALL_TIMEOUT, MCP_PROTOCOL_2025, MCP_PROTOCOL_2026,
    McpHttpTransport, McpServerConfig, json_rpc_result,
};
use super::http_transport::{
    McpHeaderSpec, handle_http_error, header_str, is_content_type, matches_expected_id,
    mcp_headers, read_http_body_bounded, stream_mcp_sse_response, text_signals_expired_session,
};
use super::mcp_support::{
    CancellationToken, is_expired_session_error, is_rpc_answer, is_transient_or_single_call_error,
    mcp_err,
};
use crate::mcp_era::{
    HttpEra, MCP_DISCOVER_PROBE_TIMEOUT, ProbeVerdict, cached_http_era, forget_http_era,
    http_init_lock, init_params, parse_init_version, probe_verdict, remember_http_era,
    with_modern_meta,
};

/// Bounded non-streaming header/body timeout for `initialize` and `tools/list`.
const MCP_CONTROL_TIMEOUT: Duration = Duration::from_secs(30);
/// Maximum total duration for an active streaming SSE MCP tool call (`10 min`, `D2-4`).
const MCP_SSE_MAX_OPEN: Duration = Duration::from_mins(10);
/// Maximum `GET` `Last-Event-ID` reconnection attempts after an SSE mid-stream drop.
const MAX_SSE_RESUME_ATTEMPTS: usize = 3;
const MCP_SESSION_HEADER: &str = "Mcp-Session-Id";

/// Per-method HTTP MCP timeout policy separating response-header waits from SSE lifetimes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct HttpRpcBudget {
    pub(super) header_timeout: Duration,
    pub(super) body_timeout: Duration,
}

impl HttpRpcBudget {
    pub(super) fn for_method(method: &str) -> Self {
        match method {
            "server/discover" => Self {
                header_timeout: MCP_DISCOVER_PROBE_TIMEOUT,
                body_timeout: MCP_DISCOVER_PROBE_TIMEOUT,
            },
            "initialize" | "tools/list" => Self {
                header_timeout: MCP_CONTROL_TIMEOUT,
                body_timeout: MCP_CONTROL_TIMEOUT,
            },
            _ => Self {
                header_timeout: MCP_CALL_TIMEOUT,
                body_timeout: MCP_CALL_TIMEOUT,
            },
        }
    }
}

/// Shared wall-clock deadline, cumulative byte cap, and resume cursor across an SSE stream
/// and all `Last-Event-ID` reconnection attempts.
pub(super) struct SseResumeState {
    pub(super) deadline: tokio::time::Instant,
    pub(super) remaining_bytes: usize,
    pub(super) last_event_id: Option<String>,
    attempt: usize,
}

impl SseResumeState {
    fn new(now: tokio::time::Instant) -> Self {
        Self {
            deadline: now + MCP_SSE_MAX_OPEN,
            remaining_bytes: MAX_MCP_HTTP_RESPONSE_BYTES,
            last_event_id: None,
            attempt: 0,
        }
    }

    pub(super) fn remaining_time(&self) -> Duration {
        self.deadline
            .saturating_duration_since(tokio::time::Instant::now())
    }

    fn can_resume(&self, err: &bistre_protocol::BistreError) -> bool {
        self.attempt < MAX_SSE_RESUME_ATTEMPTS
            && matches!(
                err.detail_code.as_deref(),
                Some("mcp_sse_read" | "mcp_sse_empty")
            )
            && self.last_event_id.as_deref().is_some_and(|s| !s.is_empty())
    }
}

pub(super) fn request(id: u64, method: &str, params: &Value) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params })
}

/// Dynamic or static authorization source for [`McpSession`].
pub(super) enum McpAuth<'a> {
    Static(Option<&'a str>),
    Vault {
        vault: &'a LocalSecretVault,
        server: &'a McpServerConfig,
    },
}

/// Per-server MCP protocol state: the era, and for a legacy server its `Mcp-Session-Id`
/// with deduplicated renewal on expired-session responses.
pub(super) struct McpSession<'a> {
    pub(super) transport: &'a McpHttpTransport,
    pub(super) server_id: &'a str,
    pub(super) era_key: String,
    pub(super) url: &'a str,
    pub(super) auth: McpAuth<'a>,
    pub(super) cancel: CancellationToken,
    pub(super) session_id: Option<String>,
    pub(super) protocol_version: String,
    /// `2026-07-28`: `_meta` on every request, no session.
    pub(super) modern: bool,
}

impl fmt::Debug for McpSession<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let auth_redacted = match &self.auth {
            McpAuth::Static(Some(_)) | McpAuth::Vault { .. } => Some("[REDACTED]"),
            McpAuth::Static(None) => None,
        };
        f.debug_struct("McpSession")
            .field("url", &self.url)
            .field("bearer_token", &auth_redacted)
            .field(
                "session_id",
                &self.session_id.as_ref().map(|_| "[REDACTED]"),
            )
            .field("protocol_version", &self.protocol_version)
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
        auth: McpAuth<'a>,
        cancel: CancellationToken,
    ) -> Self {
        Self {
            transport,
            server_id,
            era_key,
            url,
            auth,
            cancel,
            session_id: None,
            protocol_version: String::new(),
            modern: false,
        }
    }

    fn resolve_bearer(&self) -> Option<String> {
        match &self.auth {
            McpAuth::Static(tok) => tok.map(str::to_owned),
            McpAuth::Vault { vault, server } => {
                let key = crate::mcp::bearer_vault_key(&server.id);
                crate::mcp::mcp_vault::read_vault_utf8(vault, &key, &server.id, "bearer")
            }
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

    fn build_headers(
        &self,
        method: &str,
        tool_name: Option<&str>,
        bearer: Option<&str>,
        has_json_body: bool,
        last_event_id: Option<&str>,
    ) -> BistreResult<HeaderMap> {
        let spec = McpHeaderSpec {
            method,
            tool_name,
            session_id: self.session_id.as_deref(),
            protocol_version: &self.protocol_version,
            has_json_body,
            last_event_id,
        };
        mcp_headers(self.url, bearer, &spec)
    }

    async fn lock_init(&self) -> BistreResult<tokio::sync::OwnedMutexGuard<()>> {
        let lock = http_init_lock(&self.era_key);
        tokio::select! {
            biased;
            () = self.cancel.cancelled() => Err(mcp_err("mcp_cancelled")),
            g = lock.lock_owned() => Ok(g),
        }
    }

    pub(super) async fn ensure_ready(&mut self) -> BistreResult<()> {
        if let Some(era) = cached_http_era(&self.era_key) {
            self.resume(era);
            return Ok(());
        }
        let _guard = self.lock_init().await?;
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
        let _guard = self.lock_init().await?;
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

    fn should_retry_expired_status(
        status: StatusCode,
        renewed: bool,
        method: &str,
        bytes: &[u8],
    ) -> bool {
        status == StatusCode::BAD_REQUEST
            && !renewed
            && !matches!(method, "initialize" | "tools/call")
            && text_signals_expired_session(&String::from_utf8_lossy(bytes))
    }

    pub(super) async fn rpc(
        &mut self,
        method: &str,
        tool_name: Option<&str>,
        body: &Value,
    ) -> BistreResult<Value> {
        let cancel = self.cancel.clone();
        self.rpc_with_cancel(method, tool_name, body, &cancel).await
    }

    pub(super) async fn rpc_with_cancel(
        &mut self,
        method: &str,
        tool_name: Option<&str>,
        body: &Value,
        cancel: &CancellationToken,
    ) -> BistreResult<Value> {
        let req_id = body.get("id").and_then(Value::as_u64);
        let budget = HttpRpcBudget::for_method(method);
        let mut renewed = false;
        loop {
            if cancel.is_cancelled() {
                return Err(mcp_err("mcp_cancelled"));
            }
            let sent_sid = self.session_id.clone();
            let sent_bearer = self.resolve_bearer();
            let headers =
                self.build_headers(method, tool_name, sent_bearer.as_deref(), true, None)?;
            let resp = tokio::select! {
                biased;
                () = cancel.cancelled() => return Err(mcp_err("mcp_cancelled")),
                res = self.transport.open_json_response(self.url, headers, Some(body), budget.header_timeout) => res?,
            };
            let status = resp.status();
            let resp_headers = resp.headers().clone();
            if let Some(id) = header_str(&resp_headers, MCP_SESSION_HEADER)
                .filter(|v| !v.is_empty() && v.len() <= 256)
            {
                self.session_id = Some(id.to_owned());
            }
            if matches!(status, StatusCode::NOT_FOUND | StatusCode::GONE)
                && let Some(stale) = sent_sid.as_deref()
                && !renewed
                && method != "initialize"
            {
                renewed = true;
                self.renew_legacy_session(stale).await?;
                continue;
            }
            if !status.is_success() {
                let bytes = read_http_body_bounded(
                    resp,
                    MAX_MCP_HTTP_RESPONSE_BYTES,
                    budget.body_timeout,
                    cancel,
                )
                .await?;
                if let Some(stale) = sent_sid.as_deref()
                    && Self::should_retry_expired_status(status, renewed, method, &bytes)
                {
                    renewed = true;
                    self.renew_legacy_session(stale).await?;
                    continue;
                }
                return handle_http_error(status, &resp_headers, &bytes);
            }
            let val = self
                .decode_success_response(resp, req_id, method, tool_name, budget, cancel)
                .await?;
            return json_rpc_result(val);
        }
    }

    async fn decode_json_response(
        resp: crate::http_clients::HttpResponse,
        req_id: Option<u64>,
        max_bytes: usize,
        timeout: Duration,
        cancel: &CancellationToken,
    ) -> BistreResult<Value> {
        let bytes = read_http_body_bounded(resp, max_bytes, timeout, cancel).await?;
        let text = std::str::from_utf8(&bytes).map_err(|_| mcp_err("mcp_json"))?;
        let val = serde_json::from_str::<Value>(text).map_err(|_| mcp_err("mcp_json"))?;
        if let Some(expected_id) = req_id
            && !matches_expected_id(&val, expected_id)
        {
            return Err(mcp_err("mcp_id_mismatch"));
        }
        Ok(val)
    }

    async fn decode_success_response(
        &self,
        resp: crate::http_clients::HttpResponse,
        req_id: Option<u64>,
        method: &str,
        tool_name: Option<&str>,
        budget: HttpRpcBudget,
        cancel: &CancellationToken,
    ) -> BistreResult<Value> {
        if is_content_type(resp.headers(), "text/event-stream") {
            return self
                .stream_sse_with_resume(resp, req_id, method, tool_name, budget, cancel)
                .await;
        }
        Self::decode_json_response(
            resp,
            req_id,
            MAX_MCP_HTTP_RESPONSE_BYTES,
            budget.body_timeout,
            cancel,
        )
        .await
    }

    async fn open_sse_resume(
        &self,
        method: &str,
        tool_name: Option<&str>,
        state: &SseResumeState,
        budget: HttpRpcBudget,
        cancel: &CancellationToken,
    ) -> BistreResult<crate::http_clients::HttpResponse> {
        let remaining = state.remaining_time();
        if remaining.is_zero() {
            return Err(mcp_err("mcp_sse_timeout"));
        }
        let bearer = self.resolve_bearer();
        let headers = self.build_headers(
            method,
            tool_name,
            bearer.as_deref(),
            false,
            state.last_event_id.as_deref(),
        )?;
        let open_timeout = remaining.min(budget.header_timeout);
        let res = tokio::select! {
            biased;
            () = cancel.cancelled() => return Err(mcp_err("mcp_cancelled")),
            res = self.transport.open_json_response(self.url, headers, None, open_timeout) => res,
        };
        match res {
            Ok(resp) => Ok(resp),
            Err(err) if err.detail_code.as_deref() == Some("mcp_timeout") => {
                Err(mcp_err("mcp_sse_timeout"))
            }
            Err(err) => Err(err),
        }
    }

    async fn stream_sse_with_resume(
        &self,
        mut resp: crate::http_clients::HttpResponse,
        req_id: Option<u64>,
        method: &str,
        tool_name: Option<&str>,
        budget: HttpRpcBudget,
        cancel: &CancellationToken,
    ) -> BistreResult<Value> {
        let mut state = SseResumeState::new(tokio::time::Instant::now());
        loop {
            match stream_mcp_sse_response(resp, req_id, self.server_id, cancel, &mut state).await {
                Ok(val) => return Ok(val),
                Err(err) if state.can_resume(&err) => {
                    state.attempt = state.attempt.saturating_add(1);
                    let resumed = self
                        .open_sse_resume(method, tool_name, &state, budget, cancel)
                        .await?;
                    let status = resumed.status();
                    if matches!(status, StatusCode::NOT_FOUND | StatusCode::GONE) {
                        return Err(mcp_err("mcp_session_expired"));
                    }
                    if !status.is_success() {
                        return Err(err);
                    }
                    if is_content_type(resumed.headers(), "application/json") {
                        let remaining = state.remaining_time();
                        if remaining.is_zero() {
                            return Err(mcp_err("mcp_sse_timeout"));
                        }
                        return Self::decode_json_response(
                            resumed,
                            req_id,
                            state.remaining_bytes,
                            remaining.min(budget.body_timeout),
                            cancel,
                        )
                        .await;
                    }
                    if !is_content_type(resumed.headers(), "text/event-stream") {
                        return Err(mcp_err("mcp_sse_content_type"));
                    }
                    resp = resumed;
                }
                Err(err) => return Err(err),
            }
        }
    }

    async fn initialize(&mut self) -> BistreResult<Value> {
        MCP_PROTOCOL_2025.clone_into(&mut self.protocol_version);
        let init_body = request(1, "initialize", &init_params());
        let resp = Box::pin(self.rpc("initialize", None, &init_body)).await?;
        self.protocol_version = parse_init_version(&resp)?;
        let notif = json!({ "jsonrpc": "2.0", "method": "notifications/initialized" });
        let bearer = self.resolve_bearer();
        if let Ok(headers) = self.build_headers(
            "notifications/initialized",
            None,
            bearer.as_deref(),
            true,
            None,
        ) && let Err(err) = self
            .transport
            .open_json_response(self.url, headers, Some(&notif), MCP_CONTROL_TIMEOUT)
            .await
        {
            crate::events::debug_err(&err, "mcp notifications/initialized ignored");
        }
        Ok(resp)
    }

    pub(super) async fn close(&mut self) {
        if self.session_id.is_none() {
            return;
        }
        let bearer = self.resolve_bearer();
        let headers = self.build_headers("session/close", None, bearer.as_deref(), false, None);
        self.session_id = None;
        if let Some(h) = crate::events::ok_or_warn(headers, "mcp session close skipped")
            && let Err(err) = self.transport.delete(self.url, h).await
        {
            crate::events::debug_err(&err, "mcp session close failed");
        }
    }

    pub(super) async fn settle(&mut self, answer: BistreResult<Value>) -> BistreResult<Value> {
        match &answer {
            Ok(_) => remember_http_era(&self.era_key, self.server_id, self.era()),
            Err(err) if is_expired_session_error(err) => {
                forget_http_era(&self.era_key);
                self.close().await;
            }
            Err(err) if is_rpc_answer(err) => {
                remember_http_era(&self.era_key, self.server_id, self.era());
            }
            Err(err) if is_transient_or_single_call_error(err) => {}
            Err(_) => {
                forget_http_era(&self.era_key);
                self.close().await;
            }
        }
        answer
    }
}

#[cfg(test)]
#[path = "mcp_http_tests.rs"]
mod tests;
