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
use bistre_protocol::finish::{OptBool, OptStr};
use bistre_protocol::{BistreResult, lock_or_recover};
use bistre_storage::StorageHandle;
use serde::Deserialize;
use serde::de::IgnoredAny;
#[cfg(test)]
use serde_json::Value;

use crate::mcp::http_transport::is_content_type;
use crate::mcp::mcp_support::{CancelBridgeGuard, mcp_err};
use crate::mcp::{McpHttpTransport, McpServerConfig};
use crate::mcp_era::{HttpEra, auth_epoch, cached_http_era, http_era_key};

/// Longest one listen stream stays open before it is opened again (its request timeout).
pub(crate) const LISTEN_STREAM_MAX: Duration = Duration::from_hours(1);

/// First wait before a stream is opened again; it doubles per reopen up to
/// [`LISTEN_RETRY_MAX`] and starts over after a stream that stayed open [`LISTEN_STEADY`].
const LISTEN_RETRY_MIN: Duration = Duration::from_secs(5);
const LISTEN_RETRY_MAX: Duration = Duration::from_mins(10);
const LISTEN_STEADY: Duration = Duration::from_mins(10);

/// Coalescing window for bursts of `notifications/tools/list_changed` notices.
pub(crate) const LIST_CHANGED_DEBOUNCE: Duration = Duration::from_millis(250);
/// Upper wait cap so continuous notifications cannot starve a refresh indefinitely.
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
    /// The server returned `401 Unauthorized`: attempt OAuth 2.1 refresh before declining.
    Unauthorized,
    /// The server does not send tool list changes on a listen stream: stop.
    Declined,
}

/// What a listener was started from; a change (including token rotation epoch) starts a
/// new one.
fn fingerprint(server: &McpServerConfig, bearer: Option<&str>) -> BistreResult<String> {
    let auth_ctx = crate::mcp_refresh::auth_context(bearer)?;
    let mut hasher = blake3::Hasher::new();
    hasher.update(b"bistre.mcp.http.listen.v1\0");
    crate::mcp::mcp_wire::hash_len_prefixed(&mut hasher, server.id.as_bytes());
    crate::mcp::mcp_wire::hash_len_prefixed(&mut hasher, server.url.as_bytes());
    crate::mcp::mcp_wire::hash_len_prefixed(&mut hasher, auth_ctx.as_bytes());
    hasher.update(&auth_epoch(&server.id).to_le_bytes());
    Ok(hasher.finalize().to_hex().to_string())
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
        let Some(print) = crate::events::ok_or_warn(
            fingerprint(&server, bearer.as_deref()),
            "mcp listen auth_context key unavailable; skipping listener",
        ) else {
            continue;
        };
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
        let task = crate::task_spawn::spawn_erased(listen_loop(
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

/// Immediately stops any active listener for `server_id` and clears its declined status.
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
/// (or at most `max_wait` under a continuous stream of notices).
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
                next = rx.recv() => if let Some(()) = next {
                    deadline = (tokio::time::Instant::now() + debounce).min(max_deadline);
                } else {
                    on_fire();
                    return;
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
    let mut last_event_id: Option<String> = None;
    let current_bearer = Arc::new(Mutex::new(bearer));
    let (change_tx, change_rx) = tokio::sync::mpsc::channel(DEBOUNCE_QUEUE);
    let _debouncer = CancelBridgeGuard(Some(
        crate::task_spawn::spawn_erased(run_change_debouncer(
            change_rx,
            LIST_CHANGED_DEBOUNCE,
            LIST_CHANGED_MAX_WAIT,
            {
                let storage = Arc::clone(&storage);
                let vault = Arc::clone(&vault);
                let transport = transport.clone();
                let server = server.clone();
                let current_bearer = Arc::clone(&current_bearer);
                move || {
                    let bearer = lock_or_recover(&current_bearer, "mcp_listen_bearer").clone();
                    crate::mcp_refresh::spawn_refresh(
                        Arc::clone(&storage),
                        Arc::clone(&vault),
                        transport.clone(),
                        server.clone(),
                        bearer,
                    );
                }
            },
        ))
        .abort_handle(),
    ));
    let on_change = || {
        crate::mcp_refresh::note_list_changed(&server.id);
        if let Err(err) = change_tx.try_send(()) {
            tracing::debug!(%err, server = %server.id, "mcp change debounce coalesced");
        }
    };
    loop {
        let opened = Instant::now();
        let active_bearer = lock_or_recover(&current_bearer, "mcp_listen_bearer").clone();
        match listen_once(
            &transport,
            &server,
            active_bearer.as_deref(),
            &mut last_event_id,
            &on_change,
        )
        .await
        {
            Ok(StreamEnd::Declined) => {
                tracing::info!(server = %server.id, "mcp server sends no tool list changes");
                decline(&server.id, print);
                return;
            }
            Ok(StreamEnd::Unauthorized) => {
                tracing::info!(
                    server = %server.id,
                    "mcp listen stream unauthorized; stopping listener"
                );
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
                if record_listen_failure(&server.id, &mut failures, &err, "stream") {
                    decline(&server.id, print);
                    return;
                }
            }
        }
        tokio::time::sleep(wait).await;
        wait = wait.saturating_mul(2).min(LISTEN_RETRY_MAX);
    }
}

fn record_listen_failure(
    server_id: &str,
    failures: &mut u32,
    err: &bistre_protocol::BistreError,
    phase: &str,
) -> bool {
    *failures = failures.saturating_add(1);
    tracing::warn!(
        key = err.key.as_key(),
        detail = err.detail_code.as_deref().unwrap_or_default(),
        server = %server_id,
        failures = *failures,
        phase,
        "mcp listen failed"
    );
    *failures >= MAX_LISTEN_FAILURES
}

#[derive(Default, Deserialize)]
#[serde(default)]
struct ListenNotifications {
    #[serde(rename = "toolsListChanged")]
    tools_list_changed: OptBool,
}

enum ListenNotifField {
    Object(ListenNotifications),
    Other(IgnoredAny),
}

impl<'de> Deserialize<'de> for ListenNotifField {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct NotifVisitor;
        impl<'de> serde::de::Visitor<'de> for NotifVisitor {
            type Value = ListenNotifField;

            fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str("a notifications object or ignored JSON value")
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                map: A,
            ) -> Result<Self::Value, A::Error> {
                ListenNotifications::deserialize(serde::de::value::MapAccessDeserializer::new(map))
                    .map(ListenNotifField::Object)
            }

            fn visit_bool<E: serde::de::Error>(self, _v: bool) -> Result<Self::Value, E> {
                Ok(ListenNotifField::Other(IgnoredAny))
            }
            fn visit_i64<E: serde::de::Error>(self, _v: i64) -> Result<Self::Value, E> {
                Ok(ListenNotifField::Other(IgnoredAny))
            }
            fn visit_u64<E: serde::de::Error>(self, _v: u64) -> Result<Self::Value, E> {
                Ok(ListenNotifField::Other(IgnoredAny))
            }
            fn visit_f64<E: serde::de::Error>(self, _v: f64) -> Result<Self::Value, E> {
                Ok(ListenNotifField::Other(IgnoredAny))
            }
            fn visit_str<E: serde::de::Error>(self, _v: &str) -> Result<Self::Value, E> {
                Ok(ListenNotifField::Other(IgnoredAny))
            }
            fn visit_none<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(ListenNotifField::Other(IgnoredAny))
            }
            fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(ListenNotifField::Other(IgnoredAny))
            }
            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(ListenNotifField::Other(IgnoredAny))
            }
        }
        deserializer.deserialize_any(NotifVisitor)
    }
}

#[derive(Default, Deserialize)]
#[serde(default)]
struct ListenParams {
    notifications: Option<ListenNotifField>,
}

enum ListenParamsField {
    Object(ListenParams),
    Other(IgnoredAny),
}

impl<'de> Deserialize<'de> for ListenParamsField {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ParamsVisitor;
        impl<'de> serde::de::Visitor<'de> for ParamsVisitor {
            type Value = ListenParamsField;

            fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str("a params object or ignored JSON value")
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                map: A,
            ) -> Result<Self::Value, A::Error> {
                ListenParams::deserialize(serde::de::value::MapAccessDeserializer::new(map))
                    .map(ListenParamsField::Object)
            }

            fn visit_bool<E: serde::de::Error>(self, _v: bool) -> Result<Self::Value, E> {
                Ok(ListenParamsField::Other(IgnoredAny))
            }
            fn visit_i64<E: serde::de::Error>(self, _v: i64) -> Result<Self::Value, E> {
                Ok(ListenParamsField::Other(IgnoredAny))
            }
            fn visit_u64<E: serde::de::Error>(self, _v: u64) -> Result<Self::Value, E> {
                Ok(ListenParamsField::Other(IgnoredAny))
            }
            fn visit_f64<E: serde::de::Error>(self, _v: f64) -> Result<Self::Value, E> {
                Ok(ListenParamsField::Other(IgnoredAny))
            }
            fn visit_str<E: serde::de::Error>(self, _v: &str) -> Result<Self::Value, E> {
                Ok(ListenParamsField::Other(IgnoredAny))
            }
            fn visit_none<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(ListenParamsField::Other(IgnoredAny))
            }
            fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(ListenParamsField::Other(IgnoredAny))
            }
            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(ListenParamsField::Other(IgnoredAny))
            }
        }
        deserializer.deserialize_any(ParamsVisitor)
    }
}

#[derive(Default, Deserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct ListenEnvelope<'a> {
    method: OptStr<'a>,
    params: Option<ListenParamsField>,
    #[serde(rename = "error", deserialize_with = "deserialize_present")]
    has_error: bool,
    #[serde(rename = "result", deserialize_with = "deserialize_present")]
    has_result: bool,
}

fn deserialize_present<'de, D: serde::Deserializer<'de>>(d: D) -> Result<bool, D::Error> {
    IgnoredAny::deserialize(d).map(|_| true)
}

/// What one stream message means: `None` to keep reading.
fn on_message(
    msg: &ListenEnvelope<'_>,
    acked: &mut bool,
    on_change: &(dyn Fn() + Sync),
) -> Option<StreamEnd> {
    match msg.method.as_deref() {
        Some("notifications/subscriptions/acknowledged") => {
            *acked = true;
            let tools_ok = matches!(
                msg.params.as_ref(),
                Some(ListenParamsField::Object(p))
                    if matches!(
                        p.notifications.as_ref(),
                        Some(ListenNotifField::Object(n)) if n.tools_list_changed.is_true()
                    )
            );
            (!tools_ok).then_some(StreamEnd::Declined)
        }
        Some("notifications/tools/list_changed") => {
            on_change();
            None
        }
        None if msg.has_error => Some(StreamEnd::Declined),
        None if msg.has_result => Some(StreamEnd::Ended),
        _ => None,
    }
}

fn drain_sse_payloads(
    payloads: &[String],
    framer: &crate::sse::SseFramer,
    last_event_id: &mut Option<String>,
    acked: &mut bool,
    on_change: &(dyn Fn() + Sync),
) -> Option<StreamEnd> {
    if let Some(eid) = framer.last_event_id() {
        *last_event_id = Some(eid.to_owned());
    }
    payloads
        .iter()
        .find_map(|p| match serde_json::from_str::<ListenEnvelope<'_>>(p) {
            Ok(msg) => on_message(&msg, acked, on_change),
            Err(err) => {
                tracing::debug!(%err, "mcp listen event is not json");
                None
            }
        })
}

/// Opens one listen stream and reads it until it ends, calling `on_change` per tool list
/// change notice, tracking SSE `id:` into `last_event_id`, and flushing `framer.finish()` on EOF.
pub(crate) async fn listen_once(
    transport: &McpHttpTransport,
    server: &McpServerConfig,
    bearer: Option<&str>,
    last_event_id: &mut Option<String>,
    on_change: &(dyn Fn() + Sync),
) -> BistreResult<StreamEnd> {
    let mut resp =
        crate::mcp::open_listen_stream(transport, server, bearer, last_event_id.as_deref()).await?;
    match resp.status() {
        crate::http_types::StatusCode::UNAUTHORIZED => return Ok(StreamEnd::Unauthorized),
        s if s.is_client_error() => return Ok(StreamEnd::Declined),
        s if !s.is_success() => return Err(mcp_err("mcp_listen_status")),
        _ => {}
    }
    let mut framer = crate::sse::SseFramer::new();
    let mut read_bytes = 0_usize;
    let mut acked = false;
    let is_json = is_content_type(resp.headers(), "application/json");
    let mut json_body = Vec::new();
    loop {
        let chunk = match resp.chunk().await {
            Ok(Some(chunk)) => chunk,
            Ok(None) => break,
            Err(err) if acked && err.is_timeout() => return Ok(StreamEnd::Ended),
            Err(_) => return Err(mcp_err("mcp_listen_read")),
        };
        read_bytes = read_bytes.saturating_add(chunk.len());
        if read_bytes > MAX_LISTEN_STREAM_BYTES {
            return Ok(StreamEnd::Ended);
        }
        if is_json {
            json_body.extend_from_slice(&chunk);
            continue;
        }
        let payloads = framer.push_bytes(&chunk)?;
        if let Some(end) =
            drain_sse_payloads(&payloads, &framer, last_event_id, &mut acked, on_change)
        {
            return Ok(end);
        }
    }
    if is_json {
        let text = std::str::from_utf8(&json_body).map_err(|_| mcp_err("mcp_listen_json"))?;
        let msg: ListenEnvelope<'_> =
            serde_json::from_str(text).map_err(|_| mcp_err("mcp_listen_json"))?;
        return Ok(on_message(&msg, &mut acked, on_change).unwrap_or(StreamEnd::Ended));
    }
    let tail = framer.finish();
    if let Some(end) = drain_sse_payloads(&tail, &framer, last_event_id, &mut acked, on_change) {
        return Ok(end);
    }
    if acked {
        Ok(StreamEnd::Ended)
    } else {
        Err(mcp_err("mcp_listen_unacknowledged"))
    }
}

#[cfg(test)]
#[path = "mcp_listen_tests.rs"]
mod tests;
