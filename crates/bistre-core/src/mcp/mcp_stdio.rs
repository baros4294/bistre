//! Stdio MCP session pool, discovery, and tool invocation (`D2-3`, `D2-6`, `A-001`, `A-133`).

use std::collections::{BTreeMap, HashMap};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, lock_or_recover};
use serde_json::{Value, json};
use tokio::sync::Mutex as AsyncMutex;

use crate::mcp::mcp_support::{
    CancellationToken, MAX_STDIO_SESSIONS, StdioTaskRpc, cached_stdio_era, forget_stdio_era,
    is_reused_process_death, is_transport_idle, remember_stdio_era, verify_idle_liveness,
};
pub(crate) use crate::mcp::mcp_support::{
    check_and_record_stdio_start, reset_stdio_restart_budget,
};
pub(crate) use crate::mcp::sanitize::{McpToolCallOutput, parse_mcp_call_result};
pub(crate) use crate::mcp::stdio_io::STDIO_SHUTDOWN_GRACE;
use crate::mcp::stdio_io::{StdioTransport, stdio_err};
use crate::mcp::{
    MCP_CALL_TIMEOUT, MCP_PROTOCOL_2025, MCP_PROTOCOL_2026, McpDiscoveryReport, McpServerConfig,
    normalize_and_sort_tools,
};
use crate::mcp_era::{
    MCP_DISCOVER_PROBE_TIMEOUT, ProbeVerdict, complete_result, probe_verdict, with_modern_meta,
};

async fn open_listen(transport: &StdioTransport) -> BistreResult<()> {
    let id = transport.next_request_id();
    transport
        .send_line(&json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": "subscriptions/listen",
            "params": with_modern_meta(json!({ "notifications": { "toolsListChanged": true } })),
        }))
        .await
}

async fn handshake(
    transport: &StdioTransport,
    fingerprint: &str,
    cancel: &CancellationToken,
) -> BistreResult<String> {
    let cached = cached_stdio_era(fingerprint);
    let verdict = if let Some(v) = cached {
        v
    } else {
        let probe = transport
            .rpc(
                "server/discover",
                with_modern_meta(json!({})),
                MCP_DISCOVER_PROBE_TIMEOUT,
                cancel,
            )
            .await;
        let v = probe_verdict(probe)?;
        remember_stdio_era(fingerprint, v);
        v
    };
    if verdict == ProbeVerdict::Modern {
        return Ok(MCP_PROTOCOL_2026.to_owned());
    }
    let init_params = json!({
        "protocolVersion": MCP_PROTOCOL_2025,
        "capabilities": {},
        "clientInfo": { "name": "Bistre", "version": crate::CORE_VERSION }
    });
    let resp = match transport
        .rpc("initialize", init_params, MCP_CALL_TIMEOUT, cancel)
        .await
    {
        Ok(r) => r,
        Err(err) => {
            if cached.is_some() && err.detail_code.as_deref() != Some("mcp_cancelled") {
                forget_stdio_era(fingerprint);
            }
            return Err(err);
        }
    };
    let negotiated = complete_result(&resp)?
        .get("protocolVersion")
        .and_then(Value::as_str)
        .filter(|v| !v.is_empty())
        .ok_or_else(|| stdio_err("mcp_initialize_no_version"))?
        .to_owned();
    transport
        .send_line(&json!({ "jsonrpc": "2.0", "method": "notifications/initialized" }))
        .await?;
    Ok(negotiated)
}

struct StdioSession {
    transport: Arc<StdioTransport>,
    fingerprint: String,
    negotiated: String,
}

struct SessionSlot {
    init_lock: AsyncMutex<()>,
    closed: AtomicBool,
    live: Mutex<Option<Arc<StdioSession>>>,
}

static SESSIONS: LazyLock<Mutex<HashMap<String, Arc<SessionSlot>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

fn session_slot(server_id: &str) -> BistreResult<Arc<SessionSlot>> {
    let mut map = lock_or_recover(&SESSIONS, "mcp_stdio_sessions");
    if let Some(slot) = map.get(server_id) {
        return Ok(Arc::clone(slot));
    }
    if map.len() >= MAX_STDIO_SESSIONS {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "mcp_stdio_too_many_servers",
        ));
    }
    let slot = Arc::new(SessionSlot {
        init_lock: AsyncMutex::new(()),
        closed: AtomicBool::new(false),
        live: Mutex::new(None),
    });
    map.insert(server_id.to_owned(), Arc::clone(&slot));
    Ok(slot)
}

fn close_slot(slot: &SessionSlot) -> Option<tokio::task::JoinHandle<bool>> {
    slot.closed.store(true, Ordering::SeqCst);
    lock_or_recover(&slot.live, "mcp_stdio_live")
        .take()?
        .transport
        .shutdown(true)
}

/// Closes the live session of `server_id`, if any (never skipping busy sessions, `D2-6`).
pub(crate) fn close_stdio_session(server_id: &str) {
    if let Some(slot) = lock_or_recover(&SESSIONS, "mcp_stdio_sessions").remove(server_id) {
        drop(close_slot(&slot));
    }
}

#[cfg(test)]
static PROTECTED_TEST_SESSIONS: LazyLock<Mutex<std::collections::HashSet<String>>> =
    LazyLock::new(|| Mutex::new(std::collections::HashSet::new()));

#[cfg(test)]
static CLOSE_ALL_TEST_LOCK: LazyLock<AsyncMutex<()>> = LazyLock::new(|| AsyncMutex::new(()));

#[cfg(test)]
pub(crate) fn protect_test_stdio_session(server_id: &str) {
    lock_or_recover(&PROTECTED_TEST_SESSIONS, "mcp_stdio_protected").insert(server_id.to_owned());
}

#[cfg(test)]
pub(crate) fn unprotect_test_stdio_session(server_id: &str) {
    lock_or_recover(&PROTECTED_TEST_SESSIONS, "mcp_stdio_protected").remove(server_id);
}

#[cfg(test)]
pub(crate) async fn lock_close_all_test() -> tokio::sync::MutexGuard<'static, ()> {
    CLOSE_ALL_TEST_LOCK.lock().await
}

/// Initiates graceful shutdown for every live stdio session without holding `SESSIONS` across
/// `.await` and returns the shutdown task handles.
pub(crate) fn start_close_all_stdio_sessions() -> Vec<tokio::task::JoinHandle<bool>> {
    #[cfg(not(test))]
    let slots: Vec<_> = lock_or_recover(&SESSIONS, "mcp_stdio_sessions")
        .drain()
        .collect();
    #[cfg(test)]
    let slots: Vec<_> = {
        let protected = lock_or_recover(&PROTECTED_TEST_SESSIONS, "mcp_stdio_protected");
        let mut sessions = lock_or_recover(&SESSIONS, "mcp_stdio_sessions");
        let ids: Vec<String> = sessions
            .keys()
            .filter(|id| !protected.contains(*id))
            .cloned()
            .collect();
        ids.into_iter()
            .filter_map(|id| sessions.remove(&id).map(|slot| (id, slot)))
            .collect()
    };
    let mut handles = Vec::new();
    for (id, slot) in slots {
        reset_stdio_restart_budget(&id);
        handles.extend(close_slot(&slot));
    }
    handles
}

/// Closes every live stdio session concurrently and awaits exit up to [`STDIO_SHUTDOWN_GRACE`].
#[cfg(test)]
pub(crate) async fn close_all_stdio_sessions() -> bool {
    close_all_stdio_sessions_within(STDIO_SHUTDOWN_GRACE).await
}

/// Closes every live stdio session concurrently and awaits exit up to `timeout`, aborting and
/// awaiting remaining tasks on timeout so `KillOnDrop` kills their process trees before return.
pub(crate) async fn close_all_stdio_sessions_within(timeout: Duration) -> bool {
    let mut iter = start_close_all_stdio_sessions().into_iter();
    let deadline = tokio::time::Instant::now() + timeout;
    let mut all_clean = true;
    while let Some(mut handle) = iter.next() {
        match tokio::time::timeout_at(deadline, &mut handle).await {
            Ok(Ok(clean)) => all_clean &= clean,
            Ok(Err(err)) => {
                tracing::debug!(%err, "mcp stdio shutdown task failed");
                all_clean = false;
            }
            Err(_) => {
                for pending in std::iter::once(handle).chain(iter) {
                    pending.abort();
                    if let Err(err) = pending.await {
                        tracing::debug!(%err, "mcp stdio shutdown aborted");
                    }
                }
                return false;
            }
        }
    }
    all_clean
}

fn try_reuse_fresh_session(
    slot: &Arc<SessionSlot>,
    fingerprint: &str,
) -> Option<(Arc<SessionSlot>, Arc<StdioSession>)> {
    let existing = lock_or_recover(&slot.live, "mcp_stdio_live")
        .as_ref()
        .filter(|s| {
            s.fingerprint == fingerprint
                && s.transport.is_alive()
                && !is_transport_idle(&s.transport)
        })
        .cloned()?;
    Some((Arc::clone(slot), existing))
}

async fn try_reuse_live_session_locked(
    slot: &Arc<SessionSlot>,
    fingerprint: &str,
    cancel: &CancellationToken,
) -> Option<(Arc<SessionSlot>, Arc<StdioSession>)> {
    let existing = lock_or_recover(&slot.live, "mcp_stdio_live")
        .as_ref()
        .filter(|s| s.fingerprint == fingerprint && s.transport.is_alive())
        .cloned()?;
    if verify_idle_liveness(&existing.transport, cancel).await {
        return Some((Arc::clone(slot), existing));
    }
    if !cancel.is_cancelled() {
        drop_broken_session(slot, &existing);
    }
    None
}

async fn get_or_spawn_session(
    server: &McpServerConfig,
    resolved_env: &BTreeMap<String, String>,
    cancel: &CancellationToken,
) -> BistreResult<(Arc<SessionSlot>, Arc<StdioSession>, bool)> {
    if cancel.is_cancelled() {
        return Err(stdio_err("mcp_cancelled"));
    }
    let slot = session_slot(&server.id)?;
    let fingerprint = crate::mcp_era::stdio_session_fingerprint(server, resolved_env);
    if let Some((s, sess)) = try_reuse_fresh_session(&slot, &fingerprint) {
        return Ok((s, sess, true));
    }
    let _init = tokio::select! {
        biased;
        () = cancel.cancelled() => return Err(stdio_err("mcp_cancelled")),
        g = slot.init_lock.lock() => g,
    };
    if let Some((s, sess)) = try_reuse_live_session_locked(&slot, &fingerprint, cancel).await {
        return Ok((s, sess, true));
    }
    if cancel.is_cancelled() {
        return Err(stdio_err("mcp_cancelled"));
    }
    if let Some(old) = lock_or_recover(&slot.live, "mcp_stdio_live").take() {
        drop(old.transport.shutdown(false));
    }
    let transport = StdioTransport::spawn(server, resolved_env)?;
    let negotiated = handshake(&transport, &fingerprint, cancel).await?;
    if negotiated == MCP_PROTOCOL_2026 {
        open_listen(&transport).await?;
    }
    let session = Arc::new(StdioSession {
        transport,
        fingerprint,
        negotiated,
    });
    if slot.closed.load(Ordering::SeqCst) {
        drop(session.transport.shutdown(false));
        return Err(stdio_err("mcp_stdio_closed"));
    }
    *lock_or_recover(&slot.live, "mcp_stdio_live") = Some(Arc::clone(&session));
    Ok((Arc::clone(&slot), session, false))
}

fn drop_broken_session(slot: &SessionSlot, session: &Arc<StdioSession>) {
    let mut live = lock_or_recover(&slot.live, "mcp_stdio_live");
    if live.as_ref().is_some_and(|cur| Arc::ptr_eq(cur, session)) {
        *live = None;
    }
    drop(live);
    drop(session.transport.shutdown(false));
}

#[cfg(test)]
pub(crate) fn mark_stdio_session_idle_for_test(server_id: &str) {
    let slot = lock_or_recover(&SESSIONS, "mcp_stdio_sessions")
        .get(server_id)
        .cloned();
    if let Some(slot) = slot
        && let Some(sess) = lock_or_recover(&slot.live, "mcp_stdio_live").as_ref()
    {
        sess.transport.set_last_activity_ms(0);
    }
}

pub(crate) async fn session_rpc(
    server: &McpServerConfig,
    resolved_env: &BTreeMap<String, String>,
    method: &str,
    params: Value,
    timeout: Duration,
    cancel: &CancellationToken,
) -> BistreResult<(Value, String, Vec<String>)> {
    let mut retried = false;
    loop {
        let (slot, session, reused) = get_or_spawn_session(server, resolved_env, cancel).await?;
        let payload = if session.negotiated == MCP_PROTOCOL_2026 {
            with_modern_meta(params.clone())
        } else {
            params.clone()
        };
        match session
            .transport
            .rpc(method, payload, timeout, cancel)
            .await
        {
            Ok(resp) => {
                return Ok((
                    resp,
                    session.negotiated.clone(),
                    session.transport.take_quarantined(),
                ));
            }
            Err(err) => {
                let cancelled = err.detail_code.as_deref() == Some("mcp_cancelled");
                let rpc = err
                    .detail_code
                    .as_deref()
                    .is_some_and(|d| d.starts_with("mcp_rpc_error_"));
                if !rpc && !cancelled {
                    drop_broken_session(&slot, &session);
                    if !slot.closed.load(Ordering::SeqCst)
                        && reused
                        && !retried
                        && is_reused_process_death(&err)
                    {
                        retried = true;
                        continue;
                    }
                }
                return Err(err);
            }
        }
    }
}

/// Sends a bounded `ping` on `server`'s stdio session, recycling the child on timeout (`A-133`).
#[cfg(test)]
pub(crate) async fn ping_stdio_session(
    server: &McpServerConfig,
    resolved_env: &BTreeMap<String, String>,
    timeout: Duration,
) -> BistreResult<()> {
    let cancel = CancellationToken::new();
    drop(session_rpc(server, resolved_env, "ping", json!({}), timeout, &cancel).await?);
    Ok(())
}

/// Discovers tools from a local `stdio` MCP server using `server.env`.
pub(crate) async fn discover_stdio_mcp_server(
    server: &McpServerConfig,
) -> BistreResult<McpDiscoveryReport> {
    discover_stdio_mcp_server_with_env(server, &server.env).await
}

/// Discovers tools from a local `stdio` MCP server with a vault-resolved Stage-2 `env` overlay.
pub(crate) async fn discover_stdio_mcp_server_with_env(
    server: &McpServerConfig,
    resolved_env: &BTreeMap<String, String>,
) -> BistreResult<McpDiscoveryReport> {
    let cancel = CancellationToken::new();
    let mut raw_tools = Vec::new();
    let mut quarantined = Vec::new();
    let mut negotiated = String::new();
    let mut cache = crate::mcp_era::ListCache::default();
    let mut cursor: Option<String> = None;
    for _ in 0..crate::mcp_era::MAX_TOOL_LIST_PAGES {
        let params = crate::mcp_era::tools_list_params(cursor.as_deref());
        let (list_resp, era, noise) = session_rpc(
            server,
            resolved_env,
            "tools/list",
            params,
            MCP_CALL_TIMEOUT,
            &cancel,
        )
        .await?;
        negotiated = era;
        quarantined.extend(noise);
        let result = complete_result(&list_resp)?;
        cursor =
            crate::mcp_era::take_tools_page(result, cursor.as_deref(), &mut raw_tools, &mut cache);
        if cursor.is_none() {
            break;
        }
    }
    if cursor.is_some() {
        tracing::warn!(server = %server.id, "tools/list page limit reached; later tools unlisted");
    }
    Ok(McpDiscoveryReport {
        negotiated_protocol: negotiated,
        tools: normalize_and_sort_tools(&server.id, &raw_tools, cache),
        quarantined_stdout_lines: quarantined,
    })
}

/// Calls a tool on a local `stdio` MCP server using `server.env`.
#[cfg(test)]
pub(crate) async fn call_stdio_mcp_tool(
    server: &McpServerConfig,
    tool_name: &str,
    arguments: &Value,
    data_dir: Option<&Path>,
) -> BistreResult<McpToolCallOutput> {
    let cancel = CancellationToken::new();
    call_stdio_mcp_tool_with_env(server, &server.env, tool_name, arguments, data_dir, &cancel).await
}

/// Calls a tool on a local `stdio` MCP server with a vault-resolved Stage-2 `env` overlay.
pub(crate) async fn call_stdio_mcp_tool_with_env(
    server: &McpServerConfig,
    resolved_env: &BTreeMap<String, String>,
    tool_name: &str,
    arguments: &Value,
    data_dir: Option<&Path>,
    cancel: &CancellationToken,
) -> BistreResult<McpToolCallOutput> {
    let args = json!({ "name": tool_name, "arguments": arguments });
    let (resp, _negotiated, _quarantined) = session_rpc(
        server,
        resolved_env,
        "tools/call",
        args,
        MCP_CALL_TIMEOUT,
        cancel,
    )
    .await?;
    let result = match crate::mcp_tasks::read_call_answer(&resp)? {
        crate::mcp_tasks::CallAnswer::Result(result) => result.clone(),
        crate::mcp_tasks::CallAnswer::Task { task_id, poll } => {
            let mut rpc = StdioTaskRpc {
                server,
                resolved_env,
                cancel,
            };
            crate::mcp_tasks::await_task(
                &mut rpc,
                &task_id,
                poll,
                crate::mcp_tasks::MAX_TASK_WAIT,
                cancel,
            )
            .await?
        }
    };
    Ok(parse_mcp_call_result(&result, data_dir))
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::Engine as _;
    use std::time::Instant;
    use tempfile::tempdir;

    #[test]
    fn stdio_restart_budget_caps_at_three_starts_per_ten_minutes() {
        let id = "budget-test-srv";
        reset_stdio_restart_budget(id);
        let t0 = Instant::now();
        assert!(check_and_record_stdio_start(id, t0).is_ok());
        assert!(check_and_record_stdio_start(id, t0 + Duration::from_secs(10)).is_ok());
        assert!(check_and_record_stdio_start(id, t0 + Duration::from_secs(20)).is_ok());
        let fourth = check_and_record_stdio_start(id, t0 + Duration::from_secs(30));
        let code = fourth.err().and_then(|e| e.detail_code);
        assert_eq!(code.as_deref(), Some("mcp_restart_budget_exhausted"));
        assert!(check_and_record_stdio_start(id, t0 + Duration::from_secs(605)).is_ok());
        reset_stdio_restart_budget(id);
    }

    #[test]
    fn rich_content_persists_image_attachment() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempdir()?;
        let png_b64 =
            base64::engine::general_purpose::STANDARD.encode([137_u8, 80, 78, 71, 13, 10, 26, 10]);
        let parsed = parse_mcp_call_result(
            &json!({
                "isError": false,
                "content": [
                    { "type": "text", "text": "Captured viewport" },
                    { "type": "image", "mimeType": "image/png", "data": png_b64 }
                ]
            }),
            Some(dir.path()),
        );
        assert!(!parsed.is_error);
        assert!(parsed.text.contains("Captured viewport"));
        assert_eq!(parsed.media_attachments.len(), 1);
        let first_mime = parsed
            .media_attachments
            .first()
            .map(|a| a.mime_type.as_str());
        assert_eq!(first_mime, Some("image/png"));
        Ok(())
    }
}

#[cfg(test)]
#[path = "mcp_stdio_tests.rs"]
mod mcp_stdio_tests;
