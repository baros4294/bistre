//! Shared MCP hardening primitives: cooperative cancellation, untrusted-output boundary
//! isolation, schema string sanitization, bounded LRU cache, error classification, and
//! stdio era/restart-budget state.

use std::collections::HashMap;
#[cfg(feature = "desktop-host")]
use std::collections::{BTreeMap, VecDeque};
#[cfg(feature = "desktop-host")]
use std::sync::LazyLock;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
#[cfg(feature = "desktop-host")]
use std::time::{Duration, Instant};

#[cfg(feature = "desktop-host")]
use bistre_protocol::BistreResult;
use bistre_protocol::{BistreError, lock_or_recover};
use serde_json::Value;
#[cfg(feature = "desktop-host")]
use serde_json::json;
use tokio::sync::{Mutex as AsyncMutex, Notify};

use crate::mcp::http_transport::text_signals_expired_session;
#[cfg(feature = "desktop-host")]
use crate::mcp::mcp_stdio::session_rpc;
#[cfg(feature = "desktop-host")]
use crate::mcp::stdio_io::StdioTransport;
#[cfg(feature = "desktop-host")]
use crate::mcp::{MCP_CALL_TIMEOUT, McpServerConfig};
#[cfg(feature = "desktop-host")]
use crate::mcp_era::ProbeVerdict;

pub(super) use crate::tool_spill::err_mcp as mcp_err;

pub(super) fn keyed_async_lock(
    locks: &Mutex<HashMap<String, Arc<AsyncMutex<()>>>>,
    label: &'static str,
    key: &str,
    cap: usize,
) -> Arc<AsyncMutex<()>> {
    let mut map = lock_or_recover(locks, label);
    if let Some(lock) = map.get(key) {
        return Arc::clone(lock);
    }
    if map.len() >= cap {
        map.retain(|_, lock| Arc::strong_count(lock) > 1);
    }
    let lock = Arc::new(AsyncMutex::new(()));
    map.insert(key.to_owned(), Arc::clone(&lock));
    lock
}

/// Maximum byte length for a nested JSON Schema `description` string.
pub(crate) const MAX_MCP_SCHEMA_DESCRIPTION_BYTES: usize = 512;
/// Maximum byte length for a nested JSON Schema `pattern` string.
pub(crate) const MAX_MCP_SCHEMA_PATTERN_BYTES: usize = 256;
/// Maximum byte length for a nested JSON Schema `format` string.
const MAX_MCP_SCHEMA_FORMAT_BYTES: usize = 64;
/// Maximum byte length for a string entry in `enum` or `const`.
const MAX_MCP_SCHEMA_ENUM_STR_BYTES: usize = 256;

#[cfg(feature = "desktop-host")]
pub(super) const MAX_STDIO_SESSIONS: usize = 64;
#[cfg(feature = "desktop-host")]
pub(crate) const MAX_STDIO_STARTS_PER_WINDOW: usize = 3;
#[cfg(feature = "desktop-host")]
pub(crate) const STDIO_RESTART_WINDOW: Duration = Duration::from_mins(10);
/// Idle duration after which a reused stdio session is verified with a bounded `ping`.
#[cfg(feature = "desktop-host")]
const STDIO_IDLE_PING_AFTER: Duration = Duration::from_mins(1);

/// Cooperative cancellation signal shared across an in-flight MCP invocation.
#[derive(Clone, Debug, Default)]
pub(crate) struct CancellationToken {
    cancelled: Arc<AtomicBool>,
    notify: Arc<Notify>,
}

impl CancellationToken {
    pub(crate) fn new() -> Self {
        Self::default()
    }

    pub(crate) fn cancel(&self) {
        if !self.cancelled.swap(true, Ordering::SeqCst) {
            self.notify.notify_waiters();
        }
    }

    pub(crate) fn is_cancelled(&self) -> bool {
        self.cancelled.load(Ordering::SeqCst)
    }

    pub(crate) async fn cancelled(&self) {
        let notified = self.notify.notified();
        tokio::pin!(notified);
        notified.as_mut().enable();
        if self.is_cancelled() {
            return;
        }
        notified.await;
    }

    /// Bridges a run-level `Arc<AtomicStopSignal>` stop signal into a [`CancellationToken`]
    /// using the event-driven `until_cancelled` watcher. Dropping the returned guard aborts
    /// the bridge task immediately.
    pub(crate) fn from_cancel_flag(
        flag: &Arc<crate::providers::AtomicStopSignal>,
    ) -> (Self, CancelBridgeGuard) {
        let token = Self::new();
        if flag.is_stopped() {
            token.cancel();
            return (token, CancelBridgeGuard(None));
        }
        let flag_c = Arc::clone(flag);
        let tok_c = token.clone();
        let handle = tokio::spawn(async move {
            crate::providers::until_cancelled(&flag_c).await;
            tok_c.cancel();
        })
        .abort_handle();
        (token, CancelBridgeGuard(Some(handle)))
    }
}

/// Aborts a background task handle when dropped.
pub(crate) struct CancelBridgeGuard(pub(crate) Option<tokio::task::AbortHandle>);

impl Drop for CancelBridgeGuard {
    fn drop(&mut self) {
        if let Some(handle) = self.0.take() {
            handle.abort();
        }
    }
}

fn escape_xml_attr(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for c in raw.chars() {
        if c.is_control() {
            continue;
        }
        match c {
            '&' => out.push_str("&amp;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            _ => out.push(c),
        }
    }
    out
}

fn neutralize_closing_tags(text: &str, nonce: &str) -> String {
    const NEEDLE: &str = "</untrusted_mcp_result";
    let lower = text.to_ascii_lowercase();
    let mut out = String::with_capacity(text.len());
    let mut pos = 0_usize;
    while let Some(rel) = lower.get(pos..).and_then(|s| s.find(NEEDLE)) {
        let hit = pos + rel;
        out.push_str(text.get(pos..hit).unwrap_or_default());
        out.push_str("&lt;");
        pos = hit + 1;
    }
    out.push_str(text.get(pos..).unwrap_or_default());
    if !nonce.is_empty() && out.contains(nonce) {
        out = out.replace(nonce, "[redacted_nonce]");
    }
    out
}

/// Wraps an MCP tool output payload in randomized untrusted-data boundary tags (`D1-04`).
#[must_use]
pub(crate) fn wrap_mcp_result(server_name: &str, tool_name: &str, text: &str) -> String {
    let nonce = crate::tools::untrusted::boundary_nonce_hex();
    let server = escape_xml_attr(server_name);
    let tool = escape_xml_attr(tool_name);
    let safe_text = neutralize_closing_tags(text, &nonce);
    format!(
        "<untrusted_mcp_result nonce=\"{nonce}\" server=\"{server}\" tool=\"{tool}\">\n{safe_text}\n</untrusted_mcp_result nonce=\"{nonce}\">"
    )
}

/// Strips control characters and caps a JSON Schema string field to `max_bytes`.
pub(crate) fn sanitize_schema_string(raw: &str, max_bytes: usize) -> String {
    let mut clean: String = raw.chars().filter(|c| !c.is_control()).collect();
    if clean.len() > max_bytes {
        clean.truncate(clean.floor_char_boundary(max_bytes));
    }
    clean
}

/// Sanitizes a JSON Schema scalar keyword value (`description`, `pattern`, `format`, `enum`, `const`).
pub(crate) fn sanitize_scalar_value(key: &str, val: &Value) -> Option<Value> {
    match val {
        Value::String(s) => {
            let cap = match key {
                "description" => MAX_MCP_SCHEMA_DESCRIPTION_BYTES,
                "pattern" => MAX_MCP_SCHEMA_PATTERN_BYTES,
                "format" => MAX_MCP_SCHEMA_FORMAT_BYTES,
                _ => MAX_MCP_SCHEMA_ENUM_STR_BYTES,
            };
            Some(Value::String(sanitize_schema_string(s, cap)))
        }
        Value::Number(_) | Value::Bool(_) => Some(val.clone()),
        _ => None,
    }
}

/// Bounded map that evicts only the single least-recently-used entry at capacity.
#[derive(Debug)]
pub(crate) struct BoundedLru<V> {
    cap: usize,
    tick: u64,
    entries: HashMap<String, (V, u64)>,
}

impl<V> BoundedLru<V> {
    pub(crate) fn new(cap: usize) -> Self {
        Self {
            cap: cap.max(1),
            tick: 0,
            entries: HashMap::new(),
        }
    }

    fn next_tick(&mut self) -> u64 {
        self.tick = self.tick.saturating_add(1);
        self.tick
    }

    pub(crate) fn get(&mut self, key: &str) -> Option<&V> {
        let t = self.next_tick();
        let entry = self.entries.get_mut(key)?;
        entry.1 = t;
        Some(&entry.0)
    }

    pub(crate) fn get_mut(&mut self, key: &str) -> Option<&mut V> {
        let t = self.next_tick();
        let entry = self.entries.get_mut(key)?;
        entry.1 = t;
        Some(&mut entry.0)
    }

    pub(crate) fn insert(&mut self, key: String, val: V) -> Option<V> {
        if !self.entries.contains_key(&key)
            && self.entries.len() >= self.cap
            && let Some(lru_key) = self
                .entries
                .iter()
                .min_by_key(|(_, (_, last))| *last)
                .map(|(k, _)| k.clone())
        {
            self.entries.remove(&lru_key);
        }
        let t = self.next_tick();
        self.entries.insert(key, (val, t)).map(|(v, _)| v)
    }

    pub(crate) fn remove(&mut self, key: &str) -> Option<V> {
        self.entries.remove(key).map(|(v, _)| v)
    }

    pub(crate) fn remove_if<F>(&mut self, key: &str, pred: F) -> Option<V>
    where
        F: FnOnce(&V) -> bool,
    {
        if self.entries.get(key).is_some_and(|(v, _)| pred(v)) {
            self.entries.remove(key).map(|(v, _)| v)
        } else {
            None
        }
    }

    pub(crate) fn remove_where<F>(&mut self, mut pred: F) -> Vec<(String, V)>
    where
        F: FnMut(&str, &V) -> bool,
    {
        self.entries
            .extract_if(|k, (v, _)| pred(k, v))
            .map(|(k, (v, _))| (k, v))
            .collect()
    }
}

pub(super) fn is_rpc_answer(err: &BistreError) -> bool {
    err.detail_code
        .as_deref()
        .is_some_and(|d| d.starts_with("mcp_rpc_error_"))
}

pub(super) fn is_expired_session_error(err: &BistreError) -> bool {
    err.detail_code.as_deref().is_some_and(|detail| {
        detail == "mcp_session_expired" || text_signals_expired_session(detail)
    })
}

pub(super) fn is_transient_or_single_call_error(err: &BistreError) -> bool {
    !is_expired_session_error(err)
        && matches!(
            err.detail_code.as_deref(),
            Some(
                "mcp_timeout"
                    | "mcp_sse_timeout"
                    | "mcp_cancelled"
                    | "mcp_read"
                    | "mcp_sse_read"
                    | "mcp_sse_empty"
            )
        )
}

#[cfg(feature = "desktop-host")]
pub(super) fn is_reused_process_death(err: &BistreError) -> bool {
    matches!(
        err.detail_code.as_deref(),
        Some("mcp_stdio_eof" | "mcp_stdio_write" | "mcp_stdio_closed" | "mcp_stdio_read")
    )
}

/// Default deadline for stdio `ping` liveness checks.
#[cfg(feature = "desktop-host")]
const STDIO_PING_TIMEOUT: Duration = Duration::from_secs(5);

#[cfg(feature = "desktop-host")]
pub(super) fn is_transport_idle(transport: &StdioTransport) -> bool {
    let now = crate::engine_runs::utc_now_unix_ms();
    let idle_ms = i64::try_from(STDIO_IDLE_PING_AFTER.as_millis()).unwrap_or(i64::MAX);
    now.saturating_sub(transport.last_activity_ms()) >= idle_ms
}

#[cfg(feature = "desktop-host")]
pub(super) async fn verify_idle_liveness(
    transport: &StdioTransport,
    cancel: &CancellationToken,
) -> bool {
    !is_transport_idle(transport)
        || transport
            .rpc("ping", json!({}), STDIO_PING_TIMEOUT, cancel)
            .await
            .map_or_else(|err| is_rpc_answer(&err), |_| true)
}

#[cfg(feature = "desktop-host")]
static RESTART_BUDGET: LazyLock<Mutex<HashMap<String, VecDeque<Instant>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

#[cfg(feature = "desktop-host")]
static STDIO_ERAS: LazyLock<Mutex<BoundedLru<ProbeVerdict>>> =
    LazyLock::new(|| Mutex::new(BoundedLru::new(MAX_STDIO_SESSIONS)));

#[cfg(feature = "desktop-host")]
pub(super) fn cached_stdio_era(fingerprint: &str) -> Option<ProbeVerdict> {
    lock_or_recover(&STDIO_ERAS, "mcp_stdio_eras")
        .get(fingerprint)
        .copied()
}

#[cfg(feature = "desktop-host")]
pub(super) fn remember_stdio_era(fingerprint: &str, verdict: ProbeVerdict) {
    lock_or_recover(&STDIO_ERAS, "mcp_stdio_eras").insert(fingerprint.to_owned(), verdict);
}

#[cfg(feature = "desktop-host")]
pub(super) fn forget_stdio_era(fingerprint: &str) {
    let _removed = lock_or_recover(&STDIO_ERAS, "mcp_stdio_eras").remove(fingerprint);
}

/// Checks and records one stdio server start against the `3 starts / 10 min` budget.
#[cfg(feature = "desktop-host")]
pub(crate) fn record_stdio_start(server_id: &str, now: Instant) -> BistreResult<()> {
    let mut map = lock_or_recover(&RESTART_BUDGET, "mcp_stdio_restart_budget");
    let window = map.entry(server_id.to_owned()).or_default();
    while window
        .front()
        .is_some_and(|&front| now.saturating_duration_since(front) >= STDIO_RESTART_WINDOW)
    {
        window.pop_front();
    }
    if window.len() >= MAX_STDIO_STARTS_PER_WINDOW {
        return Err(mcp_err("mcp_restart_budget_exhausted"));
    }
    window.push_back(now);
    Ok(())
}

/// Clears restart budget state for a server (after explicit user edit or in unit tests).
#[cfg(feature = "desktop-host")]
pub(crate) fn reset_stdio_restart_budget(server_id: &str) {
    lock_or_recover(&RESTART_BUDGET, "mcp_stdio_restart_budget").remove(server_id);
}

#[cfg(feature = "desktop-host")]
pub(super) struct StdioTaskRpc<'a> {
    pub(super) server: &'a McpServerConfig,
    pub(super) resolved_env: &'a BTreeMap<String, String>,
}

#[cfg(feature = "desktop-host")]
impl crate::mcp_tasks::TaskRpc for StdioTaskRpc<'_> {
    async fn call(
        &mut self,
        method: &'static str,
        params: Value,
        cancel: &CancellationToken,
    ) -> BistreResult<Value> {
        session_rpc(
            self.server,
            self.resolved_env,
            method,
            params,
            MCP_CALL_TIMEOUT,
            cancel,
        )
        .await
        .map(|(resp, _, _)| resp)
    }
}

#[cfg(test)]
pub(crate) static HTTP_ERAS_TEST_LOCK: LazyLock<tokio::sync::RwLock<()>> =
    LazyLock::new(|| tokio::sync::RwLock::new(()));

#[cfg(test)]
static PROTECTED_TEST_SESSIONS: LazyLock<Mutex<std::collections::HashSet<String>>> =
    LazyLock::new(|| Mutex::new(std::collections::HashSet::new()));

#[cfg(test)]
static CLOSE_ALL_TEST_LOCK: LazyLock<tokio::sync::Mutex<()>> =
    LazyLock::new(|| tokio::sync::Mutex::new(()));

#[cfg(test)]
pub(crate) fn protect_test_stdio_session(server_id: &str) {
    lock_or_recover(&PROTECTED_TEST_SESSIONS, "mcp_stdio_protected").insert(server_id.to_owned());
}

#[cfg(test)]
pub(crate) fn unprotect_test_stdio_session(server_id: &str) {
    lock_or_recover(&PROTECTED_TEST_SESSIONS, "mcp_stdio_protected").remove(server_id);
}

#[cfg(test)]
pub(crate) fn is_protected_test_stdio_session(server_id: &str) -> bool {
    lock_or_recover(&PROTECTED_TEST_SESSIONS, "mcp_stdio_protected").contains(server_id)
}

#[cfg(test)]
pub(crate) async fn lock_close_all_test() -> tokio::sync::MutexGuard<'static, ()> {
    CLOSE_ALL_TEST_LOCK.lock().await
}
