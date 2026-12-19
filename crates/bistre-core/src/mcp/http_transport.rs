//! Lazy HTTP transport for MCP servers, sharing one `PublicWebTransport` for remote hosts
//! and initializing the loopback client strictly on first local MCP call.

use std::sync::{Arc, OnceLock};
use std::time::Duration;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use reqwest::header::HeaderMap;
use reqwest::{Method, StatusCode};
use serde_json::Value;

use crate::mcp::client::{MAX_MCP_HTTP_RESPONSE_BYTES, MCP_CALL_TIMEOUT};
use crate::ssrf::PublicWebTransport;

/// HTTP transport for user-configured MCP servers.
///
/// Loopback servers (`127.0.0.0/8`, `::1`, `localhost`) use a lazy-initialized no-proxy,
/// no-redirect client; every other host shares `PublicWebTransport` (public IPs only, redirects refused).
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

    pub(super) async fn post(
        &self,
        url: &str,
        headers: HeaderMap,
        body: &Value,
    ) -> BistreResult<(StatusCode, HeaderMap, Vec<u8>)> {
        if !crate::net::is_loopback_url(url) {
            return self
                .public
                .send_json(
                    Method::POST,
                    url,
                    headers,
                    body,
                    MAX_MCP_HTTP_RESPONSE_BYTES,
                )
                .await;
        }
        let resp = self
            .local_client()?
            .post(url)
            .headers(headers)
            .json(body)
            .send()
            .await
            .map_err(|_| mcp_connect_err())?;
        let status = resp.status();
        let resp_headers = resp.headers().clone();
        let bytes = crate::http_clients::read_body_capped(
            resp,
            MAX_MCP_HTTP_RESPONSE_BYTES,
            BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "mcp_read"),
            BistreError::with_detail(
                DiagnosticKey::ProviderRequestFailed,
                "mcp_response_too_large",
            ),
        )
        .await?;
        Ok((status, resp_headers, bytes))
    }

    /// Sends `body` and returns the response before its body is read (a listen stream),
    /// open for at most [`crate::mcp_listen::LISTEN_STREAM_MAX`].
    pub(super) async fn open_stream(
        &self,
        url: &str,
        headers: HeaderMap,
        body: &Value,
    ) -> BistreResult<reqwest::Response> {
        let max_open = crate::mcp_listen::LISTEN_STREAM_MAX;
        if !crate::net::is_loopback_url(url) {
            return self
                .public
                .open_json_stream(url, headers, body, max_open)
                .await;
        }
        self.local_client()?
            .post(url)
            .headers(headers)
            .json(body)
            .timeout(max_open)
            .send()
            .await
            .map_err(|_| mcp_connect_err())
    }

    /// Sends a bodiless `DELETE` (session close); only the status matters.
    pub(super) async fn delete(&self, url: &str, headers: HeaderMap) -> BistreResult<StatusCode> {
        if !crate::net::is_loopback_url(url) {
            return self
                .public
                .send_json(
                    Method::DELETE,
                    url,
                    headers,
                    &Value::Null,
                    MAX_MCP_HTTP_RESPONSE_BYTES,
                )
                .await
                .map(|(status, _, _)| status);
        }
        self.local_client()?
            .delete(url)
            .headers(headers)
            .send()
            .await
            .map(|resp| resp.status())
            .map_err(|_| mcp_connect_err())
    }
}

fn mcp_connect_err() -> BistreError {
    BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "mcp_connect")
}
