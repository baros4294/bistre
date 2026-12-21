//! Pure-Rust Linux `StatusNotifierItem` system tray (`ksni 0.3.8`) inside `bistre-daemon` (ADR-0003).
//!
//! Zero C/GTK dependencies; works across Wayland (GNOME `AppIndicator`, KDE Plasma, sway/waybar,
//! COSMIC) and X11. Respects `settings.ui_prefs` (`systemTrayEnabled`) and `settings.tray_labels`
//! live without restarting the daemon, and passes Wayland XDG activation tokens on window focus.

#![cfg(target_os = "linux")]

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use bistre_core::InProcessEngine;
use bistre_core::daemon_serve::AttachedApps;
use ksni::TrayMethods;
use tokio::sync::{Notify, watch};

use crate::tray_config::{
    TrayLabels, escape_dbusmenu_label, fallback_argb32_icon_24, tray_enabled_in_storage,
    tray_labels_in_storage,
};

struct BistreTray {
    tray_id: String,
    labels: TrayLabels,
    engine: Arc<InProcessEngine>,
    apps: Arc<AttachedApps>,
    shutdown: Arc<watch::Sender<bool>>,
    icon_pixmap: Vec<ksni::Icon>,
}

impl BistreTray {
    fn new(
        tray_id: String,
        labels: TrayLabels,
        engine: Arc<InProcessEngine>,
        apps: Arc<AttachedApps>,
        shutdown: Arc<watch::Sender<bool>>,
    ) -> Self {
        let (width, height, data) = fallback_argb32_icon_24();
        Self {
            tray_id,
            labels,
            engine,
            apps,
            shutdown,
            icon_pixmap: vec![ksni::Icon {
                width,
                height,
                data,
            }],
        }
    }

    fn trigger_quick_ask(&self) {
        if let Some(token) = ksni::current_xdg_activation_token() {
            dispatch_quick_ask(&self.engine, &self.apps, Some(token));
            return;
        }
        let engine = Arc::clone(&self.engine);
        let apps = Arc::clone(&self.apps);
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(1)).await;
            let token = ksni::current_xdg_activation_token();
            dispatch_quick_ask(&engine, &apps, token);
        });
    }

    fn trigger_open(&self) {
        if let Some(token) = ksni::current_xdg_activation_token() {
            dispatch_open(&self.engine, &self.apps, Some(token));
            return;
        }
        // KDE Plasma may deliver the Wayland activation token right after the D-Bus callback;
        // wait 1 ms asynchronously without blocking a runtime worker thread.
        let engine = Arc::clone(&self.engine);
        let apps = Arc::clone(&self.apps);
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(1)).await;
            let token = ksni::current_xdg_activation_token();
            dispatch_open(&engine, &apps, token);
        });
    }

    fn trigger_quit(&self) {
        self.engine.emit_window_action("quit".to_owned(), None);
        if self.shutdown.send(true).is_err() {
            tracing::debug!("shutdown receiver already dropped");
        }
    }
}

impl ksni::Tray for BistreTray {
    fn id(&self) -> String {
        self.tray_id.clone()
    }

    fn category(&self) -> ksni::Category {
        ksni::Category::ApplicationStatus
    }

    fn title(&self) -> String {
        "Bistre".to_owned()
    }

    fn status(&self) -> ksni::Status {
        ksni::Status::Active
    }

    fn icon_name(&self) -> String {
        "bistre".to_owned()
    }

    fn icon_pixmap(&self) -> Vec<ksni::Icon> {
        self.icon_pixmap.clone()
    }

    fn activate(&mut self, _x: i32, _y: i32) {
        self.trigger_open();
    }

    fn watcher_offline(&self, _reason: ksni::OfflineReason) -> bool {
        // Keep waiting for StatusNotifierWatcher (panel restart or slow desktop boot).
        true
    }

    fn menu(&self) -> Vec<ksni::MenuItem<Self>> {
        vec![
            ksni::MenuItem::Standard(ksni::menu::StandardItem {
                label: escape_dbusmenu_label(&self.labels.quick_ask),
                activate: Box::new(|tray: &mut Self| tray.trigger_quick_ask()),
                ..ksni::menu::StandardItem::default()
            }),
            ksni::MenuItem::Standard(ksni::menu::StandardItem {
                label: escape_dbusmenu_label(&self.labels.open),
                activate: Box::new(|tray: &mut Self| tray.trigger_open()),
                ..ksni::menu::StandardItem::default()
            }),
            ksni::MenuItem::Standard(ksni::menu::StandardItem {
                label: escape_dbusmenu_label(&self.labels.quit),
                activate: Box::new(|tray: &mut Self| tray.trigger_quit()),
                ..ksni::menu::StandardItem::default()
            }),
        ]
    }
}

pub(crate) fn dispatch_quick_ask(
    engine: &InProcessEngine,
    apps: &AttachedApps,
    token: Option<String>,
) {
    if apps.any() {
        engine.emit_window_action("quick_ask".to_owned(), token);
        return;
    }
    launch_sibling_ui(&["--quick-ask"], token.as_deref());
}

fn dispatch_open(engine: &InProcessEngine, apps: &AttachedApps, token: Option<String>) {
    if apps.any() {
        engine.emit_window_action("open".to_owned(), token);
        return;
    }
    launch_sibling_ui(&[], token.as_deref());
}

/// Launches the sibling `bistre_app` binary next to `bistre-daemon` when the user clicks Open
/// or Quick Ask while no Flutter window is attached.
fn launch_sibling_ui(args: &[&str], activation_token: Option<&str>) {
    let Ok(exe) = std::env::current_exe() else {
        tracing::warn!("could not resolve bistre-daemon executable path for tray open");
        return;
    };
    let Some(dir) = exe.parent() else {
        return;
    };
    let candidate = dir.join("bistre_app");
    let is_regular_file = std::fs::File::open(&candidate)
        .and_then(|f| f.metadata())
        .is_ok_and(|m| m.is_file());
    if !is_regular_file {
        tracing::warn!(
            path = %candidate.display(),
            "sibling bistre_app binary not found for tray open"
        );
        return;
    }
    let mut extra_env: Vec<(&str, &str)> = Vec::new();
    if let Some(token) = activation_token.filter(|t| !t.trim().is_empty()) {
        extra_env.push(("XDG_ACTIVATION_TOKEN", token));
    }
    let os_args: Vec<&std::ffi::OsStr> = args.iter().map(std::ffi::OsStr::new).collect();
    if let Err(err) =
        bistre_core::process_util::spawn_detached_with_env(&candidate, &os_args, &extra_env)
    {
        tracing::warn!(error = %err, "failed to launch bistre_app from Linux tray");
    }
}

fn is_sandboxed() -> bool {
    std::env::var_os("FLATPAK_ID").is_some()
        || std::env::var_os("SNAP").is_some()
        || std::fs::symlink_metadata("/.flatpak-info").is_ok()
}

struct TrayRuntime {
    tray_id: String,
    engine: Arc<InProcessEngine>,
    apps: Arc<AttachedApps>,
    shutdown: Arc<watch::Sender<bool>>,
    tray_active: Arc<AtomicBool>,
}

/// Spawns the event-driven Linux tray lifecycle manager. Reacts immediately whenever Flutter
/// updates `settings.ui_prefs` or `settings.tray_labels` in `kv_meta`, and unregisters cleanly
/// when `tray_stop` fires.
pub(crate) fn spawn_linux_tray_task(
    tray_id: String,
    engine: Arc<InProcessEngine>,
    apps: Arc<AttachedApps>,
    shutdown: Arc<watch::Sender<bool>>,
    tray_stop: Arc<Notify>,
    tray_active: Arc<AtomicBool>,
) -> tokio::task::JoinHandle<()> {
    let runtime = TrayRuntime {
        tray_id,
        engine,
        apps,
        shutdown,
        tray_active,
    };
    tokio::spawn(async move {
        let config_changed = runtime.engine.tray_config_changed();
        let mut handle: Option<ksni::Handle<BistreTray>> = None;

        loop {
            let eng = Arc::clone(&runtime.engine);
            let (want, labels) = match tokio::task::spawn_blocking(move || {
                (tray_enabled_in_storage(&eng), tray_labels_in_storage(&eng))
            })
            .await
            {
                Ok(pair) => pair,
                Err(err) => {
                    tracing::warn!(error = %err, "tray config blocking read failed");
                    (false, TrayLabels::default())
                }
            };
            reconcile_tray(&runtime, want, labels, &mut handle).await;

            tokio::select! {
                () = config_changed.notified() => {}
                () = tray_stop.notified() => break,
            }
        }

        if let Some(h) = handle.take() {
            h.shutdown().await;
        }
        runtime.tray_active.store(false, Ordering::Relaxed);
    })
}

async fn reconcile_tray(
    runtime: &TrayRuntime,
    want: bool,
    labels: TrayLabels,
    handle: &mut Option<ksni::Handle<BistreTray>>,
) {
    if !want {
        if let Some(h) = handle.take() {
            h.shutdown().await;
        }
        runtime.tray_active.store(false, Ordering::Relaxed);
        return;
    }

    if let Some(existing) = handle.as_ref() {
        if !existing.is_closed() {
            let _updated = existing
                .update(|tray: &mut BistreTray| {
                    tray.labels = labels;
                })
                .await;
            runtime.tray_active.store(true, Ordering::Relaxed);
            return;
        }
        *handle = None;
    }

    let tray = BistreTray::new(
        runtime.tray_id.clone(),
        labels,
        Arc::clone(&runtime.engine),
        Arc::clone(&runtime.apps),
        Arc::clone(&runtime.shutdown),
    );
    match tray.disable_dbus_name(is_sandboxed()).spawn().await {
        Ok(h) => {
            *handle = Some(h);
            runtime.tray_active.store(true, Ordering::Relaxed);
            tracing::info!("Linux StatusNotifierItem tray active");
        }
        Err(err) => {
            runtime.tray_active.store(false, Ordering::Relaxed);
            tracing::warn!(error = %err, "Linux system tray unavailable on this session");
        }
    }
}
