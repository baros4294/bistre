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
use tokio::sync::watch;
use zbus::export::futures_core::Stream;
use zbus::zvariant::{OwnedObjectPath, OwnedValue, Str, Value};

use crate::hotkey_x11::{HotkeySpec, X11ActiveGrab, X11BindOutcome, bind_x11_hotkey};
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
    stop: watch::Sender<bool>,
    task: tokio::task::JoinHandle<()>,
}

impl ActiveHotkeyHandle {
    async fn stop_and_wait(self) {
        self.stop.send_replace(true);
        if tokio::time::timeout(STOP_WAIT_TIMEOUT, self.task)
            .await
            .is_err()
        {
            tracing::debug!("Linux hotkey listener task did not exit within timeout");
        }
    }
}

/// Spawns the event-driven Linux global hotkey task. Reconciles whenever `settings.ui_prefs`
/// updates and cleans up immediately when `stop` transitions to `true`.
pub(crate) fn spawn_linux_hotkey_task(
    engine: Arc<InProcessEngine>,
    apps: Arc<AttachedApps>,
    mut stop: watch::Receiver<bool>,
) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        let config_changed = engine.tray_config_changed();
        let mut current_combo: Option<String> = None;
        let mut active: Option<ActiveHotkeyHandle> = None;
        while !*stop.borrow() {
            let eng = Arc::clone(&engine);
            let Some(res) = crate::race_stop(
                &mut stop,
                tokio::task::spawn_blocking(move || quick_entry_shortcut_in_storage(&eng)),
            )
            .await
            else {
                break;
            };
            let desired = res.unwrap_or_else(|err| {
                tracing::warn!(error = %err, "reading quick entry shortcut failed");
                String::new()
            });
            if current_combo.as_deref() != Some(desired.as_str()) {
                if let Some(prev) = active.take() {
                    prev.stop_and_wait().await;
                }
                active = Box::pin(register_linux_hotkey(&engine, &apps, &desired, &mut stop)).await;
                current_combo = Some(desired);
            }
            if crate::race_stop(&mut stop, config_changed.notified())
                .await
                .is_none()
            {
                break;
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

fn spawn_x11_handle(
    grab: X11ActiveGrab,
    engine: &Arc<InProcessEngine>,
    apps: &Arc<AttachedApps>,
    combo: &str,
) -> ActiveHotkeyHandle {
    let (stop, stop_rx) = watch::channel(false);
    let (eng_cb, apps_cb) = (Arc::clone(engine), Arc::clone(apps));
    let (eng_disc, combo_disc) = (Arc::clone(engine), combo.to_owned());
    let task = tokio::spawn(async move {
        if grab
            .run(stop_rx, move || dispatch_quick_ask(&eng_cb, &apps_cb, None))
            .await
        {
            write_hotkey_status(&eng_disc, &combo_disc, "unsupported", "none").await;
        }
    });
    ActiveHotkeyHandle { stop, task }
}

async fn register_linux_hotkey(
    engine: &Arc<InProcessEngine>,
    apps: &Arc<AttachedApps>,
    combo: &str,
    stop: &mut watch::Receiver<bool>,
) -> Option<ActiveHotkeyHandle> {
    if *stop.borrow() {
        return None;
    }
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
    let (handle, status, backend) = if prefer_portal
        && let Some(h) = Box::pin(try_bind_portal_hotkey(engine, apps, combo, &spec, stop)).await
    {
        (Some(h), "active", "portal")
    } else if !*stop.borrow() {
        match bind_x11_hotkey(spec.clone(), stop).await {
            X11BindOutcome::Bound(grab) => (
                Some(spawn_x11_handle(grab, engine, apps, combo)),
                "active",
                "x11",
            ),
            X11BindOutcome::Conflict => (None, "refused", "x11"),
            X11BindOutcome::Unavailable if !prefer_portal && !*stop.borrow() => {
                match Box::pin(try_bind_portal_hotkey(engine, apps, combo, &spec, stop)).await {
                    Some(h) => (Some(h), "active", "portal"),
                    None => (None, "unsupported", "none"),
                }
            }
            X11BindOutcome::Unavailable => (None, "unsupported", "none"),
        }
    } else {
        return None;
    };
    if *stop.borrow() {
        if let Some(h) = handle {
            h.stop_and_wait().await;
        }
        return None;
    }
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

fn try_object_path(path: String) -> Option<OwnedObjectPath> {
    match OwnedObjectPath::try_from(path) {
        Ok(p) => Some(p),
        Err(_) => None,
    }
}

fn sanitize_dbus_sender(unique_name: &str) -> String {
    unique_name
        .strip_prefix(':')
        .unwrap_or(unique_name)
        .replace('.', "_")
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
    match zbus::Proxy::new(conn, PORTAL_DEST, path, iface).await {
        Ok(proxy) => match proxy.receive_signal(signal).await {
            Ok(stream) => Some(stream),
            Err(_) => None,
        },
        Err(_) => None,
    }
}

async fn call_portal_request(
    conn: &zbus::Connection,
    handle_token: &str,
    timeout: Duration,
    stop: &mut watch::Receiver<bool>,
    call: impl Future<Output = zbus::Result<OwnedObjectPath>>,
) -> Option<HashMap<String, OwnedValue>> {
    let presub = match conn
        .unique_name()
        .and_then(|n| portal_request_path(n.as_str(), handle_token))
    {
        Some(path) => crate::race_stop(
            stop,
            subscribe_portal_signal(conn, path.clone(), REQUEST_IFACE, "Response"),
        )
        .await?
        .map(|s| (path, s)),
        None => None,
    };
    let Ok(Ok(req_path)) = crate::race_stop(stop, tokio::time::timeout(timeout, call)).await?
    else {
        tracing::debug!("GlobalShortcuts portal request call failed");
        return None;
    };
    let mut stream = match presub {
        Some((expected_path, stream)) if expected_path == req_path => stream,
        _ => {
            crate::race_stop(
                stop,
                subscribe_portal_signal(conn, req_path, REQUEST_IFACE, "Response"),
            )
            .await??
        }
    };
    let Ok(Some(msg)) = crate::race_stop(
        stop,
        tokio::time::timeout(timeout, next_stream_item(&mut stream)),
    )
    .await?
    else {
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

async fn close_portal_session(conn: &zbus::Connection, session_path: &OwnedObjectPath) {
    let close_fut = async {
        let proxy = zbus::Proxy::new(conn, PORTAL_DEST, session_path, SESSION_IFACE).await?;
        proxy.call::<_, _, ()>("Close", &()).await
    };
    if !matches!(
        tokio::time::timeout(PORTAL_SESSION_CLOSE_TIMEOUT, close_fut).await,
        Ok(Ok(()))
    ) {
        tracing::debug!("closing portal session failed or timed out");
    }
}

async fn bind_or_close_session(
    bind: impl Future<Output = bool>,
    close: impl Future<Output = ()>,
    stop: &mut watch::Receiver<bool>,
) -> bool {
    if crate::race_stop(stop, bind)
        .await
        .is_some_and(|ok| ok && !*stop.borrow())
    {
        return true;
    }
    close.await;
    false
}

async fn try_bind_portal_hotkey(
    engine: &Arc<InProcessEngine>,
    apps: &Arc<AttachedApps>,
    combo: &str,
    spec: &HotkeySpec,
    stop: &mut watch::Receiver<bool>,
) -> Option<ActiveHotkeyHandle> {
    let setup = async {
        let conn = zbus::Connection::session().await?;
        let proxy =
            zbus::Proxy::new(&conn, PORTAL_DEST, PORTAL_PATH, GLOBAL_SHORTCUTS_IFACE).await?;
        Ok::<_, zbus::Error>((conn, proxy))
    };
    let Ok((conn, proxy)) = crate::race_stop(stop, setup).await? else {
        tracing::debug!("GlobalShortcuts portal proxy unavailable");
        return None;
    };
    let session_path = create_portal_session(&conn, &proxy, stop).await?;
    let trigger = spec.to_xdg_trigger();
    let mut bind_stop = stop.clone();
    let mut activated = None;
    let bound = Box::pin(bind_or_close_session(
        async {
            if !bind_portal_shortcut(&conn, &proxy, &session_path, &trigger, &mut bind_stop).await {
                return false;
            }
            activated = crate::race_stop(
                &mut bind_stop,
                subscribe_portal_signal(&conn, PORTAL_PATH, GLOBAL_SHORTCUTS_IFACE, "Activated"),
            )
            .await
            .flatten();
            activated.is_some()
        },
        close_portal_session(&conn, &session_path),
        stop,
    ))
    .await;
    let stream = bound.then_some(activated).flatten()?;
    let (stop_tx, stop_rx) = watch::channel(false);
    let (eng, apps_cl, combo_owned) = (Arc::clone(engine), Arc::clone(apps), combo.to_owned());
    let task = tokio::spawn(async move {
        let disconnected = drive_portal_signal_loop(
            Some(stream),
            stop_rx,
            |msg| {
                if let Ok((sess, id, _ts, opts)) =
                    msg.body()
                        .deserialize::<(OwnedObjectPath, String, u64, HashMap<String, OwnedValue>)>(
                        )
                    && sess == session_path
                    && id == QUICK_ASK_SHORTCUT_ID
                {
                    let token = opts
                        .get("activation_token")
                        .and_then(owned_value_string)
                        .filter(|t| !t.trim().is_empty());
                    dispatch_quick_ask(&eng, &apps_cl, token);
                }
            },
            close_portal_session(&conn, &session_path),
        )
        .await;
        if disconnected {
            write_hotkey_status(&eng, &combo_owned, "unsupported", "none").await;
        }
    });
    Some(ActiveHotkeyHandle {
        stop: stop_tx,
        task,
    })
}

async fn create_portal_session(
    conn: &zbus::Connection,
    proxy: &zbus::Proxy<'_>,
    stop: &mut watch::Receiver<bool>,
) -> Option<OwnedObjectPath> {
    let seq = PORTAL_TOKEN_SEQ.fetch_add(1, Ordering::Relaxed);
    let (handle_token, session_token) = (
        format!("bistre_gs_req_{seq}"),
        format!("bistre_gs_sess_{seq}"),
    );
    let opts = HashMap::from([
        ("handle_token", Value::from(handle_token.as_str())),
        ("session_handle_token", Value::from(session_token.as_str())),
    ]);
    let results = call_portal_request(
        conn,
        &handle_token,
        portal_request_timeout(false),
        stop,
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
    stop: &mut watch::Receiver<bool>,
) -> bool {
    let handle_token = format!(
        "bistre_gs_bind_{}",
        PORTAL_TOKEN_SEQ.fetch_add(1, Ordering::Relaxed)
    );
    let shortcuts = vec![(
        QUICK_ASK_SHORTCUT_ID,
        HashMap::from([
            ("description", Value::from("Quick Ask")),
            ("preferred_trigger", Value::from(preferred_trigger)),
        ]),
    )];
    let opts = HashMap::from([("handle_token", Value::from(handle_token.as_str()))]);
    call_portal_request(
        conn,
        &handle_token,
        portal_request_timeout(true),
        stop,
        proxy.call("BindShortcuts", &(session_path, shortcuts, "", opts)),
    )
    .await
    .is_some()
}

async fn drive_portal_signal_loop<S: Stream<Item = T> + Unpin, T>(
    mut stream: Option<S>,
    mut stop: watch::Receiver<bool>,
    mut handle_item: impl FnMut(T),
    close: impl Future<Output = ()>,
) -> bool {
    let mut disconnected = !*stop.borrow();
    if disconnected && let Some(ref mut events) = stream {
        while let Some(next) = crate::race_stop(&mut stop, next_stream_item(events)).await {
            match next {
                Some(item) => handle_item(item),
                None => break,
            }
        }
        disconnected = !*stop.borrow();
    }
    close.await;
    disconnected
}

#[cfg(test)]
#[path = "hotkey_linux_tests.rs"]
mod tests;
