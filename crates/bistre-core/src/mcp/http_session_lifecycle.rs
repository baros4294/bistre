//! Lifecycle, era cache synchronization, renewal, and bounded teardown for Streamable HTTP
//! MCP sessions (`McpSession`).

use std::time::Duration;

use bistre_protocol::BistreResult;

use super::client::MCP_PROTOCOL_2026;
use super::http_session::McpSession;
use super::http_transport::{McpHeaderSpec, mcp_headers};
use super::mcp_support::{
    is_expired_session_error, is_rpc_answer, is_transient_or_single_call_error, mcp_err,
};
use super::mcp_wire::JsonRpcResponse;
use crate::mcp_era::{
    HttpEra, cached_http_era_with_generation, forget_http_era_if_generation, http_init_lock,
    install_http_era, update_http_era_if_generation,
};

/// Upper bound on best-effort `DELETE` teardown requests for legacy HTTP MCP sessions.
pub(super) const MCP_SESSION_CLOSE_TIMEOUT: Duration = Duration::from_secs(5);

impl McpSession<'_> {
    pub(super) async fn lock_init(&self) -> BistreResult<tokio::sync::OwnedMutexGuard<()>> {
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

    pub(super) async fn renew_legacy_session(&mut self, stale_id: &str) -> BistreResult<()> {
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
        let Some(h) = crate::events::ok_or_warn(headers, "mcp session close skipped") else {
            return;
        };
        match tokio::time::timeout(
            MCP_SESSION_CLOSE_TIMEOUT,
            self.transport.delete(self.url, h),
        )
        .await
        {
            Ok(Ok(_)) => {}
            Ok(Err(err)) => crate::events::debug_err(&err, "mcp session close failed"),
            Err(_) => {
                tracing::debug!(server_id = self.server_id, "mcp session close timed out");
            }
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
