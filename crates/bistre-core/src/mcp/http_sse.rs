//! SSE `Last-Event-ID` resume state machine for Streamable HTTP MCP sessions (`D2-4`):
//! enforces a single shared wall-clock deadline and cumulative byte budget across initial
//! `text/event-stream` delivery and bounded `GET` reconnections.

use std::time::Duration;

use bistre_protocol::BistreResult;

use crate::mcp::mcp_wire::JsonRpcResponse;
use bistre_platform::http_types::StatusCode;

use super::client::MAX_MCP_HTTP_RESPONSE_BYTES;
use super::http_session::{HttpRpcBudget, McpSession};
use super::http_transport::{is_content_type, stream_mcp_sse_response};
use super::mcp_support::{CancellationToken, mcp_err};

/// Maximum total duration for an active streaming SSE MCP tool call (`10 min`, `D2-4`).
const MCP_SSE_MAX_OPEN: Duration = Duration::from_mins(10);
/// Maximum `GET` `Last-Event-ID` reconnection attempts after an SSE mid-stream drop.
const MAX_SSE_RESUME_ATTEMPTS: usize = 3;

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

impl McpSession<'_> {
    async fn open_sse_resume(
        &self,
        method: &str,
        tool_name: Option<&str>,
        state: &SseResumeState,
        budget: HttpRpcBudget,
        cancel: &CancellationToken,
    ) -> BistreResult<bistre_platform::http_clients::HttpResponse> {
        let remaining = state.remaining_time();
        if remaining.is_zero() {
            return Err(mcp_err("mcp_sse_timeout"));
        }
        let bearer = self.resolve_bearer().await;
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
            res = self.transport.open_json_bytes(self.url, headers, None, open_timeout) => res,
        };
        match res {
            Ok(resp) => Ok(resp),
            Err(err) if err.detail_code.as_deref() == Some("mcp_timeout") => {
                Err(mcp_err("mcp_sse_timeout"))
            }
            Err(err) => Err(err),
        }
    }

    pub(super) async fn stream_sse_with_resume(
        &self,
        mut resp: bistre_platform::http_clients::HttpResponse,
        req_id: Option<u64>,
        method: &str,
        tool_name: Option<&str>,
        budget: HttpRpcBudget,
        cancel: &CancellationToken,
    ) -> BistreResult<JsonRpcResponse> {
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
}
