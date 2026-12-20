//! `subscriptions/listen` (MCP `2026-07-28`) on Streamable HTTP: one long-lived stream per
//! enabled server last reached as `2026-07-28`, opened with the first message sent and kept
//! until the app closes or the server list changes. It asks only for `toolsListChanged`, and
//! change notices coalesce over [`LIST_CHANGED_DEBOUNCE`] before relisting in the background
//! (`mcp_refresh`). A server that does not acknowledge `toolsListChanged`, answers with an error
//! or a `4xx`, or fails [`MAX_LISTEN_FAILURES`] opens in a row is not asked again until its
//! address or token changes. Stdio servers get the same request on their session (`mcp_stdio`).

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::{Duration, Instant};

use bistre_crypto::LocalSecretVault;
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, lock_or_recover};
use bistre_storage::StorageHandle;
use serde_json::Value;

use crate::mcp::{McpHttpTransport, McpServerConfig};
use crate::mcp_era::{HttpEra, auth_epoch, cached_http_era, http_era_key};

/// Longest one listen stream stays open before it is opened again (its request timeout).
pub(crate) const LISTEN_STREAM_MAX: Duration = Duration::from_hours(1);

/// First wait before a stream is opened again; it doubles per reopen up to
/// [`LISTEN_RETRY_MAX`] and starts over after a stream that stayed open [`LISTEN_STEADY`].
const LISTEN_RETRY_MIN: Duration = Duration::from_secs(5);
const LISTEN_RETRY_MAX: Duration = Duration::from_mins(10);
const LISTEN_STEADY: Duration = Duration::from_mins(10);

/// Coalescing window for bursts of `notifications/tools/list_changed` notices (`A-179`).
pub(crate) const LIST_CHANGED_DEBOUNCE: Duration = Duration::from_millis(250);
/// Upper wait cap so continuous notifications cannot starve a refresh indefinitely (`A-179`).
const LIST_CHANGED_MAX_WAIT: Duration = Duration::from_secs(1);
/// Bounded debounce signal queue depth.
const DEBOUNCE_QUEUE: usize = 16;

/// Failed opens in a row after which a server is not listened to until it changes.
const MAX_LISTEN_FAILURES: u32 = 8;

/// Most servers listened to (and remembered as declined) at once.
const MAX_LISTENERS: usize = 64;

/// Most bytes read from one stream before it is opened again.
const MAX_LISTEN_STREAM_BYTES: usize = 4 * 1024 * 1024;

/// The listen request's JSON-RPC id, which its notices carry as their subscription id.
pub(crate) const LISTEN_REQUEST_ID: u64 = 1;

struct Listener {
    fingerprint: String,
    task: tokio::task::AbortHandle,
}

struct AbortOnDrop(tokio::task::AbortHandle);

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        self.0.abort();
    }
}

static LISTENERS: LazyLock<Mutex<HashMap<String, Listener>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// Server id -> declined fingerprint, not asked again until address, token, or epoch changes.
static DECLINED: LazyLock<Mutex<HashMap<String, String>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// How a stream ended.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum StreamEnd {
    /// The server closed it (or its time or byte limit passed): open it again.
    Ended,
    /// The server does not send tool list changes on a listen stream: stop.
    Declined,
}

/// What a listener was started from; a change (including token rotation epoch, `A-134`) starts a
/// new one.
fn fingerprint(server: &McpServerConfig, bearer: Option<&str>) -> String {
    serde_json::json!([
        server.id,
        server.url,
        crate::mcp_refresh::auth_context(bearer),
        auth_epoch(&server.id)
    ])
    .to_string()
}

/// Keeps one listener per server in `servers` that is HTTP and was last reached as
/// `2026-07-28`, and stops every other listener.
pub(crate) fn keep_listening(
    storage: &Arc<StorageHandle>,
    vault: &Arc<LocalSecretVault>,
    transport: &McpHttpTransport,
    servers: Vec<(McpServerConfig, Option<String>)>,
) {
    let mut listeners = lock_or_recover(&LISTENERS, "mcp_listeners");
    let mut wanted = HashSet::new();
    for (server, bearer) in servers {
        let modern = cached_http_era(&http_era_key(&server)) == Some(HttpEra::Modern);
        if server.transport.eq_ignore_ascii_case("stdio") || !modern {
            continue;
        }
        let print = fingerprint(&server, bearer.as_deref());
        wanted.insert(server.id.clone());
        let already_declined = lock_or_recover(&DECLINED, "mcp_listen_declined")
            .get(&server.id)
            .is_some_and(|p| p == &print);
        if listeners
            .get(&server.id)
            .is_some_and(|l| l.fingerprint == print)
            || already_declined
        {
            continue;
        }
        if listeners.len() >= MAX_LISTENERS && !listeners.contains_key(&server.id) {
            tracing::warn!(server = %server.id, "too many mcp listen streams; not listening");
            continue;
        }
        let task = tokio::spawn(listen_loop(
            Arc::clone(storage),
            Arc::clone(vault),
            transport.clone(),
            server.clone(),
            bearer,
            print.clone(),
        ))
        .abort_handle();
        if let Some(old) = listeners.insert(
            server.id,
            Listener {
                fingerprint: print,
                task,
            },
        ) {
            old.task.abort();
        }
    }
    listeners.retain(|id, l| {
        let keep = wanted.contains(id);
        if !keep {
            l.task.abort();
        }
        keep
    });
}

/// Immediately stops any active listener for `server_id` and clears its declined status (`A-134`).
pub(crate) fn stop_for_server(server_id: &str) {
    if let Some(old) = lock_or_recover(&LISTENERS, "mcp_listeners").remove(server_id) {
        old.task.abort();
    }
    lock_or_recover(&DECLINED, "mcp_listen_declined").remove(server_id);
}

/// Stops every listener and forgets which servers declined: the server list changed, or the
/// engine is shutting down.
pub(crate) fn stop_all() {
    for (_, l) in lock_or_recover(&LISTENERS, "mcp_listeners").drain() {
        l.task.abort();
    }
    lock_or_recover(&DECLINED, "mcp_listen_declined").clear();
}

fn decline(server_id: &str, print: String) {
    let mut declined = lock_or_recover(&DECLINED, "mcp_listen_declined");
    if declined.len() < MAX_LISTENERS || declined.contains_key(server_id) {
        declined.insert(server_id.to_owned(), print);
    }
}

/// Coalesces bursts of `tools/list_changed` notices into one refresh after `debounce` of quiet
/// (or at most `max_wait` under a continuous stream of notices, `A-179`).
async fn run_change_debouncer<F>(
    mut rx: tokio::sync::mpsc::Receiver<()>,
    debounce: Duration,
    max_wait: Duration,
    mut on_fire: F,
) where
    F: FnMut(),
{
    while rx.recv().await.is_some() {
        let first = tokio::time::Instant::now();
        let mut deadline = first + debounce;
        let max_deadline = first + max_wait;
        loop {
            let sleep = tokio::time::sleep_until(deadline);
            tokio::pin!(sleep);
            tokio::select! {
                biased;
                () = &mut sleep => break,
                next = rx.recv() => match next {
                    Some(()) => {
                        deadline = (tokio::time::Instant::now() + debounce).min(max_deadline);
                    }
                    None => {
                        on_fire();
                        return;
                    }
                }
            }
        }
        on_fire();
    }
}

async fn listen_loop(
    storage: Arc<StorageHandle>,
    vault: Arc<LocalSecretVault>,
    transport: McpHttpTransport,
    server: McpServerConfig,
    bearer: Option<String>,
    print: String,
) {
    let mut wait = LISTEN_RETRY_MIN;
    let mut failures = 0_u32;
    let (change_tx, change_rx) = tokio::sync::mpsc::channel(DEBOUNCE_QUEUE);
    let _debouncer = AbortOnDrop(
        tokio::spawn(run_change_debouncer(
            change_rx,
            LIST_CHANGED_DEBOUNCE,
            LIST_CHANGED_MAX_WAIT,
            {
                let storage = Arc::clone(&storage);
                let vault = Arc::clone(&vault);
                let transport = transport.clone();
                let server = server.clone();
                let bearer = bearer.clone();
                move || {
                    crate::mcp_refresh::spawn_refresh(
                        Arc::clone(&storage),
                        Arc::clone(&vault),
                        transport.clone(),
                        server.clone(),
                        bearer.clone(),
                    );
                }
            },
        ))
        .abort_handle(),
    );
    let on_change = || {
        crate::mcp_refresh::note_list_changed(&server.id);
        if let Err(err) = change_tx.try_send(()) {
            tracing::debug!(%err, server = %server.id, "mcp change debounce coalesced");
        }
    };
    loop {
        let opened = Instant::now();
        match listen_once(&transport, &server, bearer.as_deref(), &on_change).await {
            Ok(StreamEnd::Declined) => {
                tracing::info!(server = %server.id, "mcp server sends no tool list changes");
                decline(&server.id, print);
                return;
            }
            Ok(StreamEnd::Ended) => {
                failures = 0;
                if opened.elapsed() >= LISTEN_STEADY {
                    wait = LISTEN_RETRY_MIN;
                }
            }
            Err(err) => {
                failures = failures.saturating_add(1);
                tracing::warn!(
                    key = err.key.as_key(),
                    detail = err.detail_code.as_deref().unwrap_or_default(),
                    server = %server.id,
                    failures,
                    "mcp listen stream failed"
                );
                if failures >= MAX_LISTEN_FAILURES {
                    decline(&server.id, print);
                    return;
                }
            }
        }
        tokio::time::sleep(wait).await;
        wait = wait.saturating_mul(2).min(LISTEN_RETRY_MAX);
    }
}

fn listen_err(detail: &str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, detail)
}

/// What one stream message means: `None` to keep reading.
fn on_message(msg: &Value, acked: &mut bool, on_change: &(dyn Fn() + Sync)) -> Option<StreamEnd> {
    match msg.get("method").and_then(Value::as_str) {
        Some("notifications/subscriptions/acknowledged") => {
            *acked = true;
            let tools = msg.pointer("/params/notifications/toolsListChanged");
            (tools != Some(&Value::Bool(true))).then_some(StreamEnd::Declined)
        }
        Some("notifications/tools/list_changed") => {
            on_change();
            None
        }
        None if msg.get("error").is_some() => Some(StreamEnd::Declined),
        None if msg.get("result").is_some() => Some(StreamEnd::Ended),
        _ => None,
    }
}

fn dispatch_sse_payload(
    payload: &str,
    acked: &mut bool,
    on_change: &(dyn Fn() + Sync),
) -> Option<StreamEnd> {
    match serde_json::from_str::<Value>(payload) {
        Ok(msg) => on_message(&msg, acked, on_change),
        Err(err) => {
            tracing::debug!(%err, "mcp listen event is not json");
            None
        }
    }
}

fn is_json_content_type(resp: &reqwest::Response) -> bool {
    resp.headers()
        .get(reqwest::header::CONTENT_TYPE)
        .is_some_and(|v| {
            v.to_str().is_ok_and(|ct| {
                ct.split(';')
                    .next()
                    .is_some_and(|mime| mime.trim().eq_ignore_ascii_case("application/json"))
            })
        })
}

/// Opens one listen stream and reads it until it ends, calling `on_change` per tool list
/// change notice and flushing `framer.finish()` on EOF (`A-179`).
pub(crate) async fn listen_once(
    transport: &McpHttpTransport,
    server: &McpServerConfig,
    bearer: Option<&str>,
    on_change: &(dyn Fn() + Sync),
) -> BistreResult<StreamEnd> {
    let mut resp = crate::mcp::open_listen_stream(transport, server, bearer).await?;
    let status = resp.status();
    if status.is_client_error() {
        return Ok(StreamEnd::Declined);
    }
    if !status.is_success() {
        return Err(listen_err("mcp_listen_status"));
    }
    let mut framer = crate::sse::SseFramer::new();
    let mut read_bytes = 0_usize;
    let mut acked = false;
    let is_json = is_json_content_type(&resp);
    let mut json_body = Vec::new();
    loop {
        let chunk = match resp.chunk().await {
            Ok(Some(chunk)) => chunk,
            Ok(None) => break,
            Err(err) if acked && err.is_timeout() => return Ok(StreamEnd::Ended),
            Err(_) => return Err(listen_err("mcp_listen_read")),
        };
        read_bytes = read_bytes.saturating_add(chunk.len());
        if read_bytes > MAX_LISTEN_STREAM_BYTES {
            return Ok(StreamEnd::Ended);
        }
        if is_json {
            json_body.extend_from_slice(&chunk);
            continue;
        }
        for payload in framer.push_bytes(&chunk)? {
            if let Some(end) = dispatch_sse_payload(&payload, &mut acked, on_change) {
                return Ok(end);
            }
        }
    }
    if is_json {
        let msg: Value =
            serde_json::from_slice(&json_body).map_err(|_| listen_err("mcp_listen_json"))?;
        return Ok(on_message(&msg, &mut acked, on_change).unwrap_or(StreamEnd::Ended));
    }
    for payload in framer.finish() {
        if let Some(end) = dispatch_sse_payload(&payload, &mut acked, on_change) {
            return Ok(end);
        }
    }
    if acked {
        Ok(StreamEnd::Ended)
    } else {
        Err(listen_err("mcp_listen_unacknowledged"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::{MockServer, Scripted};
    use std::sync::atomic::{AtomicUsize, Ordering};

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    fn server(url: String) -> McpServerConfig {
        McpServerConfig {
            id: "listen".to_owned(),
            name: "listen".to_owned(),
            transport: "http".to_owned(),
            command: String::new(),
            args: Vec::new(),
            url,
            enabled: true,
            env: std::collections::BTreeMap::new(),
            env_secret_keys: Vec::new(),
            auth_mode: String::new(),
        }
    }

    fn event(msg: &Value) -> String {
        format!("data: {msg}\n\n")
    }

    #[tokio::test]
    async fn a_listen_stream_reports_each_tool_list_change() -> TestResult {
        let ack = serde_json::json!({"jsonrpc": "2.0", "method": "notifications/subscriptions/acknowledged",
            "params": {"_meta": {"io.modelcontextprotocol/subscriptionId": 1}, "notifications": {"toolsListChanged": true}}});
        let change = serde_json::json!({"jsonrpc": "2.0", "method": "notifications/tools/list_changed",
            "params": {"_meta": {"io.modelcontextprotocol/subscriptionId": 1}}});
        let body = format!("{}{}{}", event(&ack), event(&change), event(&change));
        let mock = MockServer::start(vec![Scripted::sse(body).then_hang()]).await?;
        let srv = server(format!("{}/mcp", mock.base()));
        let changes = AtomicUsize::new(0);
        let count = || {
            changes.fetch_add(1, Ordering::SeqCst);
        };
        let transport = McpHttpTransport::new();
        let read = listen_once(&transport, &srv, None, &count);
        let stalled = tokio::time::timeout(Duration::from_secs(2), read).await;
        assert!(stalled.is_err(), "the stream stays open");
        assert_eq!(changes.load(Ordering::SeqCst), 2);
        let sent = mock.finish().await;
        let req = sent.first().ok_or("no request")?;
        assert_eq!(req.header("mcp-method"), Some("subscriptions/listen"));
        let body = req.body_json()?;
        assert_eq!(
            body.get("method").and_then(Value::as_str),
            Some("subscriptions/listen")
        );
        assert_eq!(
            body.pointer("/params/notifications"),
            Some(&serde_json::json!({"toolsListChanged": true}))
        );
        assert!(
            body.pointer("/params/_meta/io.modelcontextprotocol~1protocolVersion")
                .is_some_and(Value::is_string)
        );
        Ok(())
    }

    #[tokio::test]
    async fn a_server_without_tool_list_changes_declines() -> TestResult {
        let ack = serde_json::json!({"jsonrpc": "2.0", "method": "notifications/subscriptions/acknowledged",
            "params": {"notifications": {}}});
        let refusal = serde_json::json!({"jsonrpc": "2.0", "id": 1,
            "error": {"code": -32601, "message": "Method not found"}});
        let mock = MockServer::start(vec![
            Scripted::sse(event(&ack)).then_hang(),
            Scripted::json(200, &refusal),
            Scripted::status(404),
        ])
        .await?;
        let srv = server(format!("{}/mcp", mock.base()));
        let transport = McpHttpTransport::new();
        let never = || {};
        for _ in 0..3 {
            let end = tokio::time::timeout(
                Duration::from_secs(5),
                listen_once(&transport, &srv, None, &never),
            )
            .await??;
            assert_eq!(end, StreamEnd::Declined);
        }
        mock.finish().await;
        Ok(())
    }

    #[tokio::test]
    async fn trailing_eof_sse_event_is_flushed_via_framer_finish() -> TestResult {
        let ack = serde_json::json!({"jsonrpc": "2.0", "method": "notifications/subscriptions/acknowledged",
            "params": {"notifications": {"toolsListChanged": true}}});
        let change =
            serde_json::json!({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"});
        // Deliberately omit trailing blank line on the final event so only `framer.finish()` delivers it.
        let body = format!("{}data: {change}", event(&ack));
        let mock = MockServer::start(vec![Scripted::sse(body)]).await?;
        let srv = server(format!("{}/mcp", mock.base()));
        let changes = AtomicUsize::new(0);
        let end = listen_once(&McpHttpTransport::new(), &srv, None, &|| {
            changes.fetch_add(1, Ordering::SeqCst);
        })
        .await?;
        assert_eq!(end, StreamEnd::Ended);
        assert_eq!(changes.load(Ordering::SeqCst), 1);
        mock.finish().await;
        Ok(())
    }

    #[tokio::test(start_paused = true)]
    async fn change_debouncer_coalesces_burst_within_window() {
        let (tx, rx) = tokio::sync::mpsc::channel(16);
        let fires = Arc::new(AtomicUsize::new(0));
        let fires_bg = Arc::clone(&fires);
        let handle = tokio::spawn(run_change_debouncer(
            rx,
            LIST_CHANGED_DEBOUNCE,
            LIST_CHANGED_MAX_WAIT,
            move || {
                fires_bg.fetch_add(1, Ordering::SeqCst);
            },
        ));
        for _ in 0..4 {
            assert!(tx.send(()).await.is_ok());
            tokio::time::advance(Duration::from_millis(50)).await;
            tokio::task::yield_now().await;
        }
        assert_eq!(fires.load(Ordering::SeqCst), 0);
        tokio::time::advance(Duration::from_millis(260)).await;
        tokio::task::yield_now().await;
        assert_eq!(fires.load(Ordering::SeqCst), 1);
        drop(tx);
        assert!(handle.await.is_ok());
    }
}
