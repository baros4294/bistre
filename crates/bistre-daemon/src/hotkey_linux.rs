//! Linux global quick-entry hotkey manager for `bistre-daemon`.
//!
//! Registers the user's configured `quickEntryShortcut` via the XDG Desktop Portal
//! `org.freedesktop.portal.GlobalShortcuts` interface on Wayland (with optional XDG activation
//! tokens) and falls back to pure-Rust X11 `GrabKey` when the portal is unavailable.
//! Publishes registration status (`active` / `disabled` / `refused` / `unsupported`) to
//! `kv_meta` key `runtime.quick_entry_hotkey_status` so Settings > Shortcuts reports conflicts
//! and unsupported sessions accurately.

#![cfg(target_os = "linux")]

use std::collections::HashMap;
use std::future::poll_fn;
use std::pin::Pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use bistre_core::{InProcessEngine, daemon_serve::AttachedApps};
use tokio::sync::Notify;
use zbus::export::futures_core::Stream;
use zbus::zvariant::{OwnedObjectPath, OwnedValue, Str, Value};

use crate::hotkey_x11::{HotkeySpec, X11BindOutcome, bind_x11_hotkey};
use crate::tray_config::{HOTKEY_STATUS_KV_KEY, quick_entry_shortcut_in_storage};
use crate::tray_linux::dispatch_quick_ask;

const PORTAL_DEST: &str = "org.freedesktop.portal.Desktop";
const PORTAL_PATH: &str = "/org/freedesktop/portal/desktop";
const GLOBAL_SHORTCUTS_IFACE: &str = "org.freedesktop.portal.GlobalShortcuts";
const REQUEST_IFACE: &str = "org.freedesktop.portal.Request";
const SESSION_IFACE: &str = "org.freedesktop.portal.Session";
const QUICK_ASK_SHORTCUT_ID: &str = "quick_ask";
const STOP_WAIT_TIMEOUT: Duration = Duration::from_millis(400);
const PORTAL_SESSION_CLOSE_TIMEOUT: Duration = Duration::from_millis(200);

static PORTAL_TOKEN_SEQ: AtomicU64 = AtomicU64::new(1);

const fn portal_request_timeout(interactive: bool) -> Duration {
    Duration::from_secs(if interactive { 60 } else { 5 })
}

struct ActiveHotkeyHandle {
    stop: Arc<Notify>,
    task: tokio::task::JoinHandle<()>,
}

impl ActiveHotkeyHandle {
    async fn stop_and_wait(self) {
        self.stop.notify_waiters();
        if tokio::time::timeout(STOP_WAIT_TIMEOUT, self.task)
            .await
            .is_err()
        {
            tracing::debug!("Linux hotkey listener task did not exit within timeout");
        }
    }
}

/// Spawns the event-driven Linux global hotkey task. Reconciles whenever `settings.ui_prefs`
/// updates and cleans up on daemon shutdown.
pub(crate) fn spawn_linux_hotkey_task(
    engine: Arc<InProcessEngine>,
    apps: Arc<AttachedApps>,
    stop: Arc<Notify>,
) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        let config_changed = engine.tray_config_changed();
        let mut current_combo: Option<String> = None;
        let mut active: Option<ActiveHotkeyHandle> = None;
        loop {
            let eng = Arc::clone(&engine);
            let desired =
                tokio::task::spawn_blocking(move || quick_entry_shortcut_in_storage(&eng))
                    .await
                    .unwrap_or_else(|err| {
                        tracing::warn!(error = %err, "reading quick entry shortcut failed");
                        String::new()
                    });
            if current_combo.as_deref() != Some(desired.as_str()) {
                if let Some(prev) = active.take() {
                    prev.stop_and_wait().await;
                }
                active = register_linux_hotkey(&engine, &apps, &desired).await;
                current_combo = Some(desired);
            }
            tokio::select! {
                () = config_changed.notified() => {}
                () = stop.notified() => break,
            }
        }
        if let Some(prev) = active.take() {
            prev.stop_and_wait().await;
        }
    })
}

async fn write_hotkey_status(engine: &InProcessEngine, combo: &str, status: &str, backend: &str) {
    let payload =
        serde_json::json!({ "combo": combo, "status": status, "backend": backend }).to_string();
    if let Err(err) = engine
        .set_kv_meta(HOTKEY_STATUS_KV_KEY.to_owned(), payload)
        .await
    {
        tracing::debug!(key = err.key.as_key(), "writing hotkey status failed");
    }
}

async fn register_linux_hotkey(
    engine: &Arc<InProcessEngine>,
    apps: &Arc<AttachedApps>,
    combo: &str,
) -> Option<ActiveHotkeyHandle> {
    if combo.trim().is_empty() {
        write_hotkey_status(engine, "", "disabled", "none").await;
        return None;
    }
    let Some(spec) = HotkeySpec::parse(combo) else {
        write_hotkey_status(engine, combo, "refused", "none").await;
        return None;
    };
    let prefer_portal = std::env::var_os("WAYLAND_DISPLAY").is_some()
        || std::env::var("XDG_SESSION_TYPE").is_ok_and(|v| v.eq_ignore_ascii_case("wayland"));
    let (handle, status, backend) =
        if prefer_portal && let Some(h) = try_bind_portal_hotkey(engine, apps, &spec).await {
            (Some(h), "active", "portal")
        } else {
            let stop = Arc::new(Notify::new());
            let (eng_cb, apps_cb) = (Arc::clone(engine), Arc::clone(apps));
            match bind_x11_hotkey(spec.clone(), Arc::clone(&stop), move || {
                dispatch_quick_ask(&eng_cb, &apps_cb, None);
            })
            .await
            {
                X11BindOutcome::Bound(task) => {
                    (Some(ActiveHotkeyHandle { stop, task }), "active", "x11")
                }
                X11BindOutcome::Conflict => (None, "refused", "x11"),
                X11BindOutcome::Unavailable if !prefer_portal => {
                    match try_bind_portal_hotkey(engine, apps, &spec).await {
                        Some(h) => (Some(h), "active", "portal"),
                        None => (None, "unsupported", "none"),
                    }
                }
                X11BindOutcome::Unavailable => (None, "unsupported", "none"),
            }
        };
    write_hotkey_status(engine, combo, status, backend).await;
    handle
}

async fn next_stream_item<S: Stream + Unpin>(stream: &mut S) -> Option<S::Item> {
    poll_fn(|cx| Pin::new(&mut *stream).poll_next(cx)).await
}

fn owned_value_string(val: &OwnedValue) -> Option<String> {
    match val.downcast_ref::<Str<'_>>() {
        Ok(s) => Some(s.as_str().to_owned()),
        Err(_) => None,
    }
}

fn sanitize_dbus_sender(unique_name: &str) -> String {
    unique_name
        .strip_prefix(':')
        .unwrap_or(unique_name)
        .replace('.', "_")
}

fn try_object_path(path: String) -> Option<OwnedObjectPath> {
    match OwnedObjectPath::try_from(path) {
        Ok(p) => Some(p),
        Err(_) => None,
    }
}

fn portal_request_path(unique_name: &str, handle_token: &str) -> Option<OwnedObjectPath> {
    let sender = sanitize_dbus_sender(unique_name);
    let valid_token = !handle_token.is_empty()
        && handle_token
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_');
    if sender.is_empty() || !valid_token {
        return None;
    }
    try_object_path(format!(
        "/org/freedesktop/portal/desktop/request/{sender}/{handle_token}"
    ))
}

async fn subscribe_portal_signal(
    conn: &zbus::Connection,
    path: impl TryInto<zbus::zvariant::ObjectPath<'static>, Error: Into<zbus::Error>>,
    iface: &'static str,
    signal: &'static str,
) -> Option<zbus::proxy::SignalStream<'static>> {
    let Ok(proxy) = zbus::Proxy::new(conn, PORTAL_DEST, path, iface).await else {
        return None;
    };
    match proxy.receive_signal(signal).await {
        Ok(stream) => Some(stream),
        Err(_) => None,
    }
}

async fn call_portal_request(
    conn: &zbus::Connection,
    handle_token: &str,
    timeout: Duration,
    call: impl Future<Output = zbus::Result<OwnedObjectPath>>,
) -> Option<HashMap<String, OwnedValue>> {
    let presub = if let Some(path) = conn
        .unique_name()
        .and_then(|n| portal_request_path(n.as_str(), handle_token))
    {
        subscribe_portal_signal(conn, path.clone(), REQUEST_IFACE, "Response")
            .await
            .map(|s| (path, s))
    } else {
        None
    };
    let Ok(req_path) = call.await else {
        tracing::debug!("GlobalShortcuts portal request call failed");
        return None;
    };
    await_portal_response(conn, &req_path, presub, timeout).await
}

async fn close_portal_session(conn: &zbus::Connection, session_path: &OwnedObjectPath) {
    let close_fut = async {
        let proxy = zbus::Proxy::new(conn, PORTAL_DEST, session_path, SESSION_IFACE).await?;
        proxy.call::<_, _, ()>("Close", &()).await
    };
    match tokio::time::timeout(PORTAL_SESSION_CLOSE_TIMEOUT, close_fut).await {
        Ok(Ok(())) => {}
        Ok(Err(err)) => tracing::debug!(error = %err, "closing portal session failed"),
        Err(_) => tracing::debug!("closing portal session timed out"),
    }
}

async fn bind_or_close_session(
    bind: impl Future<Output = bool>,
    close: impl Future<Output = ()>,
) -> bool {
    if bind.await {
        return true;
    }
    close.await;
    false
}

async fn try_bind_portal_hotkey(
    engine: &Arc<InProcessEngine>,
    apps: &Arc<AttachedApps>,
    spec: &HotkeySpec,
) -> Option<ActiveHotkeyHandle> {
    let Ok(conn) = zbus::Connection::session().await else {
        tracing::debug!("session D-Bus unavailable for GlobalShortcuts");
        return None;
    };
    let Ok(proxy) = zbus::Proxy::new(&conn, PORTAL_DEST, PORTAL_PATH, GLOBAL_SHORTCUTS_IFACE).await
    else {
        tracing::debug!("GlobalShortcuts proxy creation failed");
        return None;
    };
    let session_path = create_portal_session(&conn, &proxy).await?;
    let trigger = spec.to_xdg_trigger();
    if !bind_or_close_session(
        bind_portal_shortcut(&conn, &proxy, &session_path, &trigger),
        close_portal_session(&conn, &session_path),
    )
    .await
    {
        return None;
    }
    let stop = Arc::new(Notify::new());
    let task = tokio::spawn(run_portal_signal_loop(
        conn,
        session_path,
        Arc::clone(engine),
        Arc::clone(apps),
        Arc::clone(&stop),
    ));
    Some(ActiveHotkeyHandle { stop, task })
}

async fn create_portal_session(
    conn: &zbus::Connection,
    proxy: &zbus::Proxy<'_>,
) -> Option<OwnedObjectPath> {
    let seq = PORTAL_TOKEN_SEQ.fetch_add(1, Ordering::Relaxed);
    let handle_token = format!("bistre_gs_req_{seq}");
    let session_token = format!("bistre_gs_sess_{seq}");
    let opts = HashMap::from([
        ("handle_token", Value::from(handle_token.as_str())),
        ("session_handle_token", Value::from(session_token.as_str())),
    ]);
    let results = call_portal_request(
        conn,
        &handle_token,
        portal_request_timeout(false),
        proxy.call("CreateSession", &(opts,)),
    )
    .await?;
    try_object_path(owned_value_string(results.get("session_handle")?)?)
}

async fn bind_portal_shortcut(
    conn: &zbus::Connection,
    proxy: &zbus::Proxy<'_>,
    session_path: &OwnedObjectPath,
    preferred_trigger: &str,
) -> bool {
    let seq = PORTAL_TOKEN_SEQ.fetch_add(1, Ordering::Relaxed);
    let handle_token = format!("bistre_gs_bind_{seq}");
    let shortcut_opts = HashMap::from([
        ("description", Value::from("Quick Ask")),
        ("preferred_trigger", Value::from(preferred_trigger)),
    ]);
    let shortcuts = vec![(QUICK_ASK_SHORTCUT_ID, shortcut_opts)];
    let opts = HashMap::from([("handle_token", Value::from(handle_token.as_str()))]);
    call_portal_request(
        conn,
        &handle_token,
        portal_request_timeout(true),
        proxy.call("BindShortcuts", &(session_path, shortcuts, "", opts)),
    )
    .await
    .is_some()
}

async fn await_portal_response(
    conn: &zbus::Connection,
    req_path: &OwnedObjectPath,
    presubscribed: Option<(OwnedObjectPath, zbus::proxy::SignalStream<'static>)>,
    timeout: Duration,
) -> Option<HashMap<String, OwnedValue>> {
    let mut stream = match presubscribed {
        Some((expected_path, stream)) if expected_path == *req_path => stream,
        _ => subscribe_portal_signal(conn, req_path.clone(), REQUEST_IFACE, "Response").await?,
    };
    let Ok(Some(msg)) = tokio::time::timeout(timeout, next_stream_item(&mut stream)).await else {
        return None;
    };
    match msg
        .body()
        .deserialize::<(u32, HashMap<String, OwnedValue>)>()
    {
        Ok((0, results)) => Some(results),
        _ => None,
    }
}

async fn drive_portal_signal_loop<S: Stream<Item = T> + Unpin, T>(
    mut stream: Option<S>,
    stop: &Notify,
    mut handle_item: impl FnMut(T),
    close: impl Future<Output = ()>,
) {
    if let Some(ref mut events) = stream {
        loop {
            tokio::select! {
                () = stop.notified() => break,
                maybe_item = next_stream_item(events) => match maybe_item {
                    Some(item) => handle_item(item),
                    None => break,
                },
            }
        }
    }
    close.await;
}

async fn run_portal_signal_loop(
    conn: zbus::Connection,
    session_path: OwnedObjectPath,
    engine: Arc<InProcessEngine>,
    apps: Arc<AttachedApps>,
    stop: Arc<Notify>,
) {
    let stream =
        subscribe_portal_signal(&conn, PORTAL_PATH, GLOBAL_SHORTCUTS_IFACE, "Activated").await;
    drive_portal_signal_loop(
        stream,
        &stop,
        |msg| {
            if let Ok((sess, shortcut_id, _ts, opts)) =
                msg.body()
                    .deserialize::<(OwnedObjectPath, String, u64, HashMap<String, OwnedValue>)>()
                && sess == session_path
                && shortcut_id == QUICK_ASK_SHORTCUT_ID
            {
                let token = opts
                    .get("activation_token")
                    .and_then(owned_value_string)
                    .filter(|t| !t.trim().is_empty());
                dispatch_quick_ask(&engine, &apps, token);
            }
        },
        close_portal_session(&conn, &session_path),
    )
    .await;
}

#[cfg(test)]
#[path = "hotkey_linux_tests.rs"]
mod tests;
