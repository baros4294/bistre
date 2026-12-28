//! Per-server Streamable HTTP MCP session state machine (`2026-07-28` stateless first with
//! `2025-11-25` session fallback, deduplicated init/renewal locks, and expired-session recovery).

use std::fmt;
use std::sync::Arc;
use std::time::Duration;

use bistre_crypto::LocalSecretVault;
use bistre_protocol::BistreResult;
use serde::Serialize;

use crate::http_types::{HeaderMap, StatusCode};

use super::client::{
    MAX_MCP_HTTP_RESPONSE_BYTES, MCP_CALL_TIMEOUT, MCP_PROTOCOL_2025, MCP_PROTOCOL_2026,
    McpHttpTransport, McpServerConfig,
};
use super::http_transport::{
    McpHeaderSpec, handle_http_error, header_str, is_content_type, mcp_headers,
    read_http_body_bounded, text_signals_expired_session,
};
use super::mcp_support::{
    CancellationToken, is_expired_session_error, is_rpc_answer, is_transient_or_single_call_error,
    mcp_err,
};
use super::mcp_wire::{
    InitParams, JsonRpcNotification, JsonRpcRequest, JsonRpcResponse, McpParams, SessionParams,
    WithModernMeta,
};
use crate::mcp_era::{
    HttpEra, MCP_DISCOVER_PROBE_TIMEOUT, ProbeVerdict, cached_http_era_with_generation,
    forget_http_era_if_generation, http_init_lock, install_http_era, parse_init_version,
    probe_verdict, update_http_era_if_generation,
};

/// Bounded non-streaming header/body timeout for `initialize` and `tools/list`.
const MCP_CONTROL_TIMEOUT: Duration = Duration::from_secs(30);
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

/// Dynamic or static authorization source for [`McpSession`].
pub(super) enum McpAuth<'a> {
    Static(Option<&'a str>),
    Vault {
        vault: &'a Arc<LocalSecretVault>,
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
    pub(super) era_generation: Option<u64>,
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
            .field("era_generation", &self.era_generation)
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
            era_generation: None,
        }
    }

    pub(super) async fn resolve_bearer(&self) -> Option<String> {
        match &self.auth {
            McpAuth::Static(tok) => tok.map(str::to_owned),
            McpAuth::Vault { vault, server } => {
                let key = crate::mcp::bearer_vault_key(&server.id);
                super::mcp_vault::read_vault_utf8_off_worker(
                    vault,
                    key,
                    server.id.clone(),
                    "bearer",
                )
                .await
            }
        }
    }

    pub(super) async fn open(&mut self) -> BistreResult<()> {
        MCP_PROTOCOL_2026.clone_into(&mut self.protocol_version);
        let answer = self
            .rpc(1, "server/discover", None, &WithModernMeta::empty())
            .await;
        if probe_verdict(answer)? == ProbeVerdict::Modern {
            self.modern = true;
        } else {
            self.initialize().await?;
        }
        Ok(())
    }

    pub(super) fn build_headers(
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
        if let Some((era, generation)) = cached_http_era_with_generation(&self.era_key) {
            self.resume(era, Some(generation));
            return Ok(());
        }
        let _guard = self.lock_init().await?;
        if let Some((era, generation)) = cached_http_era_with_generation(&self.era_key) {
            self.resume(era, Some(generation));
            return Ok(());
        }
        self.open().await?;
        let installed = install_http_era(&self.era_key, self.server_id, self.era());
        self.era_generation = Some(installed.generation);
        Ok(())
    }

    pub(super) async fn open_and_install(&mut self) -> BistreResult<Option<HttpEra>> {
        let _guard = self.lock_init().await?;
        self.open().await?;
        let installed = install_http_era(&self.era_key, self.server_id, self.era());
        self.era_generation = Some(installed.generation);
        Ok(installed.replaced)
    }

    pub(super) fn resume(&mut self, era: HttpEra, generation: Option<u64>) {
        self.era_generation = generation;
        match era {
            HttpEra::Modern => {
                self.modern = true;
                MCP_PROTOCOL_2026.clone_into(&mut self.protocol_version);
            }
            HttpEra::Legacy {
                session_id,
                protocol_version,
            } => {
                self.modern = false;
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

    pub(super) fn params<P: McpParams>(&self, params: P) -> SessionParams<P> {
        SessionParams::new(self.modern, params)
    }

    async fn renew_legacy_session(&mut self, stale_id: &str) -> BistreResult<()> {
        let _guard = self.lock_init().await?;
        if let Some((
            HttpEra::Legacy {
                session_id: Some(fresh),
                protocol_version,
            },
            generation,
        )) = cached_http_era_with_generation(&self.era_key)
            && fresh != stale_id
        {
            self.modern = false;
            self.session_id = Some(fresh);
            self.protocol_version = protocol_version;
            self.era_generation = Some(generation);
            return Ok(());
        }
        self.session_id = None;
        self.initialize().await?;
        let installed = install_http_era(&self.era_key, self.server_id, self.era());
        self.era_generation = Some(installed.generation);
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

    pub(super) async fn rpc<P: Serialize + ?Sized>(
        &mut self,
        req_id: u64,
        method: &str,
        tool_name: Option<&str>,
        params: &P,
    ) -> BistreResult<JsonRpcResponse> {
        let cancel = self.cancel.clone();
        self.rpc_with_cancel(req_id, method, tool_name, params, &cancel)
            .await
    }

    pub(super) async fn rpc_with_cancel<P: Serialize + ?Sized>(
        &mut self,
        req_id: u64,
        method: &str,
        tool_name: Option<&str>,
        params: &P,
        cancel: &CancellationToken,
    ) -> BistreResult<JsonRpcResponse> {
        let body = serde_json::to_vec(&JsonRpcRequest::new(req_id, method, params))
            .map_err(|_| crate::tool_spill::err_invalid("mcp_json_encode"))?;
        self.rpc_bytes(Some(req_id), method, tool_name, &body, cancel)
            .await
    }

    async fn rpc_bytes(
        &mut self,
        req_id: Option<u64>,
        method: &str,
        tool_name: Option<&str>,
        body: &[u8],
        cancel: &CancellationToken,
    ) -> BistreResult<JsonRpcResponse> {
        let budget = HttpRpcBudget::for_method(method);
        let mut renewed = false;
        loop {
            if cancel.is_cancelled() {
                return Err(mcp_err("mcp_cancelled"));
            }
            let sent_sid = self.session_id.clone();
            let sent_bearer = self.resolve_bearer().await;
            let headers =
                self.build_headers(method, tool_name, sent_bearer.as_deref(), true, None)?;
            let resp = tokio::select! {
                biased;
                () = cancel.cancelled() => return Err(mcp_err("mcp_cancelled")),
                res = self.transport.open_json_bytes(self.url, headers, Some(body.to_vec()), budget.header_timeout) => res?,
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
            return val.into_result();
        }
    }

    pub(super) async fn decode_json_response(
        resp: crate::http_clients::HttpResponse,
        req_id: Option<u64>,
        max_bytes: usize,
        timeout: Duration,
        cancel: &CancellationToken,
    ) -> BistreResult<JsonRpcResponse> {
        let bytes = read_http_body_bounded(resp, max_bytes, timeout, cancel).await?;
        let text = std::str::from_utf8(&bytes).map_err(|_| mcp_err("mcp_json"))?;
        let val = JsonRpcResponse::from_json_str(text)?;
        if let Some(expected_id) = req_id
            && !val.matches_id(expected_id)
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
    ) -> BistreResult<JsonRpcResponse> {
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

    async fn initialize(&mut self) -> BistreResult<JsonRpcResponse> {
        MCP_PROTOCOL_2025.clone_into(&mut self.protocol_version);
        let init_params = InitParams::legacy();
        let resp = Box::pin(self.rpc(1, "initialize", None, &init_params)).await?;
        self.protocol_version = parse_init_version(&resp)?;
        let notif = JsonRpcNotification::bare("notifications/initialized");
        let bearer = self.resolve_bearer().await;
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
        let Some(sid) = self.session_id.take() else {
            return;
        };
        self.delete_legacy_session(&sid, &self.protocol_version)
            .await;
    }

    pub(super) async fn close_superseded_era(&self, old_era: HttpEra) {
        if let HttpEra::Legacy {
            session_id: Some(old_sid),
            protocol_version,
        } = old_era
            && self.session_id.as_deref() != Some(old_sid.as_str())
        {
            self.delete_legacy_session(&old_sid, &protocol_version)
                .await;
        }
    }

    async fn delete_legacy_session(&self, session_id: &str, protocol_version: &str) {
        let bearer = self.resolve_bearer().await;
        let spec = McpHeaderSpec {
            method: "session/close",
            tool_name: None,
            session_id: Some(session_id),
            protocol_version,
            has_json_body: false,
            last_event_id: None,
        };
        let headers = mcp_headers(self.url, bearer.as_deref(), &spec);
        if let Some(h) = crate::events::ok_or_warn(headers, "mcp session close skipped")
            && let Err(err) = self.transport.delete(self.url, h).await
        {
            crate::events::debug_err(&err, "mcp session close failed");
        }
    }

    fn update_cached_era(&mut self) {
        if let Some(expected) = self.era_generation
            && let Some(updated) =
                update_http_era_if_generation(&self.era_key, expected, self.era())
        {
            self.era_generation = Some(updated);
        }
    }

    async fn evict_cached_era_and_close(&mut self) {
        if let Some(expected) = self.era_generation
            && forget_http_era_if_generation(&self.era_key, expected)
        {
            self.era_generation = None;
            self.close().await;
        }
    }

    pub(super) async fn settle(
        &mut self,
        answer: BistreResult<JsonRpcResponse>,
    ) -> BistreResult<JsonRpcResponse> {
        match &answer {
            Ok(_) => self.update_cached_era(),
            Err(err) if is_expired_session_error(err) => self.evict_cached_era_and_close().await,
            Err(err) if is_rpc_answer(err) => self.update_cached_era(),
            Err(err) if is_transient_or_single_call_error(err) => {}
            Err(_) => self.evict_cached_era_and_close().await,
        }
        answer
    }
}

#[cfg(test)]
#[path = "mcp_http_tests.rs"]
mod tests;
