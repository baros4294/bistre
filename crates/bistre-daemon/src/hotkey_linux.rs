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

use bistre_core::InProcessEngine;
use bistre_core::daemon_serve::AttachedApps;
use tokio::sync::Notify;
use zbus::export::futures_core::Stream;
use zbus::zvariant::{OwnedObjectPath, OwnedValue, Value};

use crate::hotkey_x11::{HotkeySpec, X11BindOutcome, bind_x11_hotkey};
use crate::tray_config::{HOTKEY_STATUS_KV_KEY, quick_entry_shortcut_in_storage};
use crate::tray_linux::dispatch_quick_ask;

const PORTAL_DEST: &str = "org.freedesktop.portal.Desktop";
const PORTAL_PATH: &str = "/org/freedesktop/portal/desktop";
const GLOBAL_SHORTCUTS_IFACE: &str = "org.freedesktop.portal.GlobalShortcuts";
const REQUEST_IFACE: &str = "org.freedesktop.portal.Request";
const QUICK_ASK_SHORTCUT_ID: &str = "quick_ask";

static PORTAL_TOKEN_SEQ: AtomicU64 = AtomicU64::new(1);

struct ActiveHotkeyHandle {
    stop: Arc<Notify>,
    task: tokio::task::JoinHandle<()>,
}

impl ActiveHotkeyHandle {
    async fn stop_and_wait(self) {
        self.stop.notify_waiters();
        if tokio::time::timeout(std::time::Duration::from_millis(400), self.task)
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
                match tokio::task::spawn_blocking(move || quick_entry_shortcut_in_storage(&eng))
                    .await
                {
                    Ok(combo) => combo,
                    Err(err) => {
                        tracing::warn!(error = %err, "reading quick entry shortcut failed");
                        String::new()
                    }
                };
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
    let payload = serde_json::json!({
        "combo": combo,
        "status": status,
        "backend": backend,
    })
    .to_string();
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
    if prefer_portal && let Some(handle) = try_bind_portal_hotkey(engine, apps, &spec).await {
        write_hotkey_status(engine, combo, "active", "portal").await;
        return Some(handle);
    }
    let stop = Arc::new(Notify::new());
    let eng_cb = Arc::clone(engine);
    let apps_cb = Arc::clone(apps);
    match bind_x11_hotkey(spec.clone(), Arc::clone(&stop), move || {
        dispatch_quick_ask(&eng_cb, &apps_cb, None);
    })
    .await
    {
        X11BindOutcome::Bound(task) => {
            write_hotkey_status(engine, combo, "active", "x11").await;
            return Some(ActiveHotkeyHandle { stop, task });
        }
        X11BindOutcome::Conflict => {
            write_hotkey_status(engine, combo, "refused", "x11").await;
            return None;
        }
        X11BindOutcome::Unavailable => {}
    }
    if !prefer_portal && let Some(handle) = try_bind_portal_hotkey(engine, apps, &spec).await {
        write_hotkey_status(engine, combo, "active", "portal").await;
        return Some(handle);
    }
    write_hotkey_status(engine, combo, "unsupported", "none").await;
    None
}

async fn next_signal_msg(stream: &mut zbus::proxy::SignalStream<'_>) -> Option<zbus::Message> {
    poll_fn(|cx| Pin::new(&mut *stream).poll_next(cx)).await
}

async fn try_bind_portal_hotkey(
    engine: &Arc<InProcessEngine>,
    apps: &Arc<AttachedApps>,
    spec: &HotkeySpec,
) -> Option<ActiveHotkeyHandle> {
    let conn = match zbus::Connection::session().await {
        Ok(c) => c,
        Err(err) => {
            tracing::debug!(error = %err, "session D-Bus unavailable for GlobalShortcuts");
            return None;
        }
    };
    let proxy =
        match zbus::Proxy::new(&conn, PORTAL_DEST, PORTAL_PATH, GLOBAL_SHORTCUTS_IFACE).await {
            Ok(p) => p,
            Err(err) => {
                tracing::debug!(error = %err, "GlobalShortcuts proxy creation failed");
                return None;
            }
        };
    let session_path = create_portal_session(&conn, &proxy).await?;
    let trigger = spec.to_xdg_trigger();
    if !bind_portal_shortcut(&conn, &proxy, &session_path, &trigger).await {
        return None;
    }
    let stop = Arc::new(Notify::new());
    let stop_clone = Arc::clone(&stop);
    let eng = Arc::clone(engine);
    let apps_clone = Arc::clone(apps);
    let task = tokio::spawn(async move {
        run_portal_signal_loop(conn, session_path, eng, apps_clone, stop_clone).await;
    });
    Some(ActiveHotkeyHandle { stop, task })
}

async fn create_portal_session(
    conn: &zbus::Connection,
    proxy: &zbus::Proxy<'_>,
) -> Option<OwnedObjectPath> {
    let seq = PORTAL_TOKEN_SEQ.fetch_add(1, Ordering::Relaxed);
    let handle_token = format!("bistre_gs_req_{seq}");
    let session_token = format!("bistre_gs_sess_{seq}");
    let mut opts: HashMap<&str, Value<'_>> = HashMap::new();
    opts.insert("handle_token", Value::from(handle_token.as_str()));
    opts.insert("session_handle_token", Value::from(session_token.as_str()));

    let req_path: OwnedObjectPath = match proxy.call("CreateSession", &(opts,)).await {
        Ok(p) => p,
        Err(err) => {
            tracing::debug!(error = %err, "GlobalShortcuts.CreateSession unavailable");
            return None;
        }
    };
    let results = await_portal_response(conn, &req_path).await?;
    let raw_handle = results.get("session_handle")?;
    let path_str: String = match raw_handle.try_clone() {
        Ok(val) => match String::try_from(val) {
            Ok(s) => s,
            Err(_) => return None,
        },
        Err(_) => return None,
    };
    match OwnedObjectPath::try_from(path_str) {
        Ok(p) => Some(p),
        Err(_) => None,
    }
}

async fn bind_portal_shortcut(
    conn: &zbus::Connection,
    proxy: &zbus::Proxy<'_>,
    session_path: &OwnedObjectPath,
    preferred_trigger: &str,
) -> bool {
    let seq = PORTAL_TOKEN_SEQ.fetch_add(1, Ordering::Relaxed);
    let handle_token = format!("bistre_gs_bind_{seq}");
    let mut shortcut_opts: HashMap<&str, Value<'_>> = HashMap::new();
    shortcut_opts.insert("description", Value::from("Quick Ask"));
    shortcut_opts.insert("preferred_trigger", Value::from(preferred_trigger));
    let shortcuts: Vec<(&str, HashMap<&str, Value<'_>>)> =
        vec![(QUICK_ASK_SHORTCUT_ID, shortcut_opts)];
    let mut opts: HashMap<&str, Value<'_>> = HashMap::new();
    opts.insert("handle_token", Value::from(handle_token.as_str()));

    let req_path: OwnedObjectPath = match proxy
        .call("BindShortcuts", &(session_path, shortcuts, "", opts))
        .await
    {
        Ok(p) => p,
        Err(err) => {
            tracing::debug!(error = %err, "GlobalShortcuts.BindShortcuts failed");
            return false;
        }
    };
    await_portal_response(conn, &req_path).await.is_some()
}

async fn await_portal_response(
    conn: &zbus::Connection,
    req_path: &OwnedObjectPath,
) -> Option<HashMap<String, OwnedValue>> {
    let Ok(req_proxy) = zbus::Proxy::new(conn, PORTAL_DEST, req_path, REQUEST_IFACE).await else {
        return None;
    };
    let Ok(mut stream) = req_proxy.receive_signal("Response").await else {
        return None;
    };
    let Ok(Some(msg)) = tokio::time::timeout(
        std::time::Duration::from_secs(3),
        next_signal_msg(&mut stream),
    )
    .await
    else {
        return None;
    };
    let Ok((code, results)) = msg
        .body()
        .deserialize::<(u32, HashMap<String, OwnedValue>)>()
    else {
        return None;
    };
    if code == 0 { Some(results) } else { None }
}

async fn run_portal_signal_loop(
    conn: zbus::Connection,
    session_path: OwnedObjectPath,
    engine: Arc<InProcessEngine>,
    apps: Arc<AttachedApps>,
    stop: Arc<Notify>,
) {
    let Ok(proxy) = zbus::Proxy::new(&conn, PORTAL_DEST, PORTAL_PATH, GLOBAL_SHORTCUTS_IFACE).await
    else {
        return;
    };
    let Ok(mut stream) = proxy.receive_signal("Activated").await else {
        return;
    };
    loop {
        tokio::select! {
            () = stop.notified() => break,
            maybe_msg = next_signal_msg(&mut stream) => {
                let Some(msg) = maybe_msg else {
                    break;
                };
                if let Ok((sess, shortcut_id, _ts, opts)) = msg
                    .body()
                    .deserialize::<(OwnedObjectPath, String, u64, HashMap<String, OwnedValue>)>()
                    && sess == session_path
                    && shortcut_id == QUICK_ASK_SHORTCUT_ID
                {
                    let token = opts
                        .get("activation_token")
                        .and_then(|v| match v.try_clone() {
                            Ok(cloned) => match String::try_from(cloned) {
                                Ok(s) => Some(s),
                                Err(_) => None,
                            },
                            Err(_) => None,
                        })
                        .filter(|t| !t.trim().is_empty());
                    dispatch_quick_ask(&engine, &apps, token);
                }
            }
        }
    }
}
