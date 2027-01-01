//! Per-server Streamable HTTP MCP session state machine (`2026-07-28` stateless first with
//! `2025-11-25` session fallback, deduplicated init/renewal locks, and expired-session recovery).

use std::fmt;
use std::sync::Arc;
use std::time::Duration;

use bistre_crypto::LocalSecretVault;
use bistre_protocol::BistreResult;
use serde::Serialize;

use bistre_platform::http_types::{HeaderMap, StatusCode};

use super::client::{
    MAX_MCP_HTTP_RESPONSE_BYTES, MCP_CALL_TIMEOUT, MCP_PROTOCOL_2025, MCP_PROTOCOL_2026,
    McpHttpTransport, McpServerConfig,
};
use super::http_transport::{
    McpHeaderSpec, handle_http_error, header_str, is_content_type, mcp_headers,
    read_http_body_bounded, text_signals_expired_session,
};
use super::mcp_support::{CancellationToken, mcp_err};
use super::mcp_wire::{
    InitParams, JsonRpcNotification, JsonRpcRequest, JsonRpcResponse, McpParams, SessionParams,
    WithModernMeta,
};
use crate::mcp_era::{MCP_DISCOVER_PROBE_TIMEOUT, ProbeVerdict, parse_init_version, probe_verdict};

/// Bounded non-streaming header/body timeout for `initialize` and `tools/list`.
const MCP_CONTROL_TIMEOUT: Duration = Duration::from_secs(30);
const MCP_SESSION_HEADER: &str = "Mcp-Session-Id";
const MAX_MCP_SESSION_ID_BYTES: usize = 256;

/// Returns `true` when `id` is a valid non-empty printable ASCII `Mcp-Session-Id` token.
pub(super) fn is_valid_session_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= MAX_MCP_SESSION_ID_BYTES
        && id.bytes().all(|b| (0x21..=0x7e).contains(&b))
}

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

    pub(super) fn params<P: McpParams>(&self, params: P) -> SessionParams<P> {
        SessionParams::new(self.modern, params)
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
            if let Some(id) =
                header_str(&resp_headers, MCP_SESSION_HEADER).filter(|v| is_valid_session_id(v))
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
        resp: bistre_platform::http_clients::HttpResponse,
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
        resp: bistre_platform::http_clients::HttpResponse,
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

    pub(super) async fn initialize(&mut self) -> BistreResult<JsonRpcResponse> {
        MCP_PROTOCOL_2025.clone_into(&mut self.protocol_version);
        let init_params = InitParams::legacy();
        let resp = Box::pin(self.rpc(1, "initialize", None, &init_params)).await?;
        self.protocol_version = parse_init_version(&resp)?;
        if self.cancel.is_cancelled() {
            return Err(mcp_err("mcp_cancelled"));
        }
        let notif = JsonRpcNotification::bare("notifications/initialized");
        let bearer = self.resolve_bearer().await;
        if let Ok(headers) = self.build_headers(
            "notifications/initialized",
            None,
            bearer.as_deref(),
            true,
            None,
        ) {
            tokio::select! {
                biased;
                () = self.cancel.cancelled() => return Err(mcp_err("mcp_cancelled")),
                res = self.transport.open_json_response(
                    self.url,
                    headers,
                    Some(&notif),
                    MCP_CONTROL_TIMEOUT,
                ) => {
                    if let Err(err) = res {
                        crate::events::debug_err(&err, "mcp notifications/initialized ignored");
                    }
                }
            }
        }
        Ok(resp)
    }
}

#[cfg(test)]
#[path = "mcp_http_tests.rs"]
mod tests;
