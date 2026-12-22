//! Per-server Streamable HTTP MCP session state machine (`2026-07-28` stateless first with
//! `2025-11-25` session fallback, deduplicated init/renewal locks, and expired-session recovery).

use std::fmt;
use std::time::Duration;

use bistre_crypto::LocalSecretVault;
use bistre_protocol::BistreResult;
use reqwest::StatusCode;
use reqwest::header::HeaderMap;
use serde_json::{Value, json};

use super::client::{
    MAX_MCP_HTTP_RESPONSE_BYTES, MCP_CALL_TIMEOUT, MCP_PROTOCOL_2025, MCP_PROTOCOL_2026,
    McpHttpTransport, McpServerConfig, json_rpc_result,
};
use super::http_transport::{
    McpHeaderSpec, handle_http_error, header_str, is_content_type, mcp_headers,
    read_http_body_bounded, stream_mcp_sse_response, text_signals_expired_session,
};
use super::mcp_support::{
    CancellationToken, is_expired_session_error, is_rpc_answer, is_transient_or_single_call_error,
    mcp_err,
};
use crate::mcp_era::{
    HttpEra, ProbeVerdict, cached_http_era, complete_result, forget_http_era, http_era_key,
    http_init_lock, probe_verdict, remember_http_era, with_modern_meta,
};

/// Maximum total duration for an active streaming SSE MCP tool call (`10 min`, `D2-4`).
const MCP_SSE_MAX_OPEN: Duration = Duration::from_mins(10);
/// Maximum `GET` `Last-Event-ID` reconnection attempts after an SSE mid-stream drop.
const MAX_SSE_RESUME_ATTEMPTS: usize = 3;
const MCP_SESSION_HEADER: &str = "Mcp-Session-Id";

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

    async fn resolve_bearer(&self) -> BistreResult<Option<String>> {
        match &self.auth {
            McpAuth::Static(tok) => Ok(tok.map(str::to_owned)),
            McpAuth::Vault { vault, server } => {
                crate::mcp::oauth::resolve_mcp_http_auth(self.transport, vault, server).await
            }
        }
    }

    async fn try_refresh_on_401(&mut self, rejected_bearer: Option<&str>) -> bool {
        let McpAuth::Vault { vault, server } = &self.auth else {
            return false;
        };
        match crate::mcp::oauth::force_refresh_oauth_access_token(
            self.transport,
            vault,
            self.server_id,
            self.url,
            rejected_bearer,
            crate::engine_runs::utc_now_unix_ms(),
        )
        .await
        {
            Ok(Some(refreshed)) if !refreshed.trim().is_empty() => {
                self.era_key = http_era_key(server);
                true
            }
            Ok(_) => false,
            Err(err) => {
                tracing::warn!(
                    key = err.key.as_key(),
                    detail = err.detail_code.as_deref().unwrap_or_default(),
                    server = %self.server_id,
                    "mcp http 401 oauth refresh failed"
                );
                false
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
        session_id: Option<&str>,
        bearer: Option<&str>,
        has_json_body: bool,
        last_event_id: Option<&str>,
    ) -> BistreResult<HeaderMap> {
        let spec = McpHeaderSpec {
            method,
            tool_name,
            session_id,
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
        let mut renewed = false;
        let mut auth_refreshed = false;
        loop {
            if cancel.is_cancelled() {
                return Err(mcp_err("mcp_cancelled"));
            }
            let sent_sid = self.session_id.clone();
            let sent_bearer = self.resolve_bearer().await?;
            let headers = self.build_headers(
                method,
                tool_name,
                sent_sid.as_deref(),
                sent_bearer.as_deref(),
                true,
                None,
            )?;
            let resp = tokio::select! {
                biased;
                () = cancel.cancelled() => return Err(mcp_err("mcp_cancelled")),
                res = self.transport.open_json_response(self.url, headers, Some(body), MCP_SSE_MAX_OPEN) => res?,
            };
            let status = resp.status();
            let resp_headers = resp.headers().clone();
            if let Some(id) = header_str(&resp_headers, MCP_SESSION_HEADER)
                .filter(|v| !v.is_empty() && v.len() <= 256)
            {
                self.session_id = Some(id.to_owned());
            }
            if status == StatusCode::UNAUTHORIZED && !auth_refreshed {
                auth_refreshed = true;
                if self.try_refresh_on_401(sent_bearer.as_deref()).await {
                    continue;
                }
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
                    MCP_CALL_TIMEOUT,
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
                .decode_success_response(resp, req_id, method, tool_name, cancel)
                .await?;
            return json_rpc_result(val);
        }
    }

    async fn decode_success_response(
        &self,
        resp: reqwest::Response,
        req_id: Option<u64>,
        method: &str,
        tool_name: Option<&str>,
        cancel: &CancellationToken,
    ) -> BistreResult<Value> {
        if is_content_type(resp.headers(), "text/event-stream") {
            return self
                .stream_sse_with_resume(resp, req_id, method, tool_name, cancel)
                .await;
        }
        let bytes =
            read_http_body_bounded(resp, MAX_MCP_HTTP_RESPONSE_BYTES, MCP_CALL_TIMEOUT, cancel)
                .await?;
        serde_json::from_slice::<Value>(&bytes).map_err(|_| mcp_err("mcp_json"))
    }

    async fn stream_sse_with_resume(
        &self,
        mut resp: reqwest::Response,
        req_id: Option<u64>,
        method: &str,
        tool_name: Option<&str>,
        cancel: &CancellationToken,
    ) -> BistreResult<Value> {
        let mut last_event_id: Option<String> = None;
        for attempt in 0..=MAX_SSE_RESUME_ATTEMPTS {
            match stream_mcp_sse_response(resp, req_id, self.server_id, cancel, &mut last_event_id)
                .await
            {
                Ok(val) => return Ok(val),
                Err(err)
                    if attempt < MAX_SSE_RESUME_ATTEMPTS
                        && matches!(
                            err.detail_code.as_deref(),
                            Some("mcp_sse_read" | "mcp_sse_empty")
                        )
                        && last_event_id.as_deref().is_some_and(|s| !s.is_empty()) =>
                {
                    let bearer = self.resolve_bearer().await?;
                    let headers = self.build_headers(
                        method,
                        tool_name,
                        self.session_id.as_deref(),
                        bearer.as_deref(),
                        false,
                        last_event_id.as_deref(),
                    )?;
                    let resumed = tokio::select! {
                        biased;
                        () = cancel.cancelled() => return Err(mcp_err("mcp_cancelled")),
                        res = self.transport.open_json_response(self.url, headers, None, MCP_SSE_MAX_OPEN) => res?,
                    };
                    if !resumed.status().is_success() {
                        return Err(err);
                    }
                    resp = resumed;
                }
                Err(err) => return Err(err),
            }
        }
        Err(mcp_err("mcp_sse_empty"))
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
            .ok_or_else(|| mcp_err("mcp_initialize_no_version"))?
            .clone_into(&mut self.protocol_version);
        let notif = json!({ "jsonrpc": "2.0", "method": "notifications/initialized" });
        let bearer = self.resolve_bearer().await.unwrap_or(None);
        if let Ok(headers) = self.build_headers(
            "notifications/initialized",
            None,
            self.session_id.as_deref(),
            bearer.as_deref(),
            true,
            None,
        ) && let Err(err) = self
            .transport
            .open_json_response(self.url, headers, Some(&notif), MCP_CALL_TIMEOUT)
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
        let bearer = match self.resolve_bearer().await {
            Ok(b) => b,
            Err(err) => {
                tracing::debug!(key = err.key.as_key(), "mcp session close auth skipped");
                None
            }
        };
        let headers = match self.build_headers(
            "session/close",
            None,
            Some(&id),
            bearer.as_deref(),
            false,
            None,
        ) {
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
