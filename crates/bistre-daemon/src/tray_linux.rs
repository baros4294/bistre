//! Pure-Rust Linux `StatusNotifierItem` system tray (`ksni 0.3.8`) inside `bistre-daemon` (ADR-0003).
//!
//! Zero C/GTK dependencies; works across Wayland (GNOME `AppIndicator`, KDE Plasma, sway/waybar,
//! COSMIC) and X11. Respects `settings.ui_prefs` (`systemTrayEnabled`) and `settings.tray_labels`
//! live without restarting the daemon, and passes Wayland XDG activation tokens on window focus.

#![cfg(target_os = "linux")]

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use bistre_core::{InProcessEngine, daemon_serve::AttachedApps};
use ksni::TrayMethods;
use tokio::sync::{Notify, watch};

use crate::tray_config::{
    TrayLabels, escape_dbusmenu_label, fallback_argb32_icon_24, tray_enabled_in_storage,
    tray_labels_in_storage,
};

struct BistreTray {
    runtime: Arc<TrayRuntime>,
    labels: TrayLabels,
    icon_pixmap: Vec<ksni::Icon>,
}

impl BistreTray {
    fn from_runtime(runtime: &Arc<TrayRuntime>, labels: TrayLabels) -> Self {
        let (width, height, data) = fallback_argb32_icon_24();
        Self {
            runtime: Arc::clone(runtime),
            labels,
            icon_pixmap: vec![ksni::Icon {
                width,
                height,
                data,
            }],
        }
    }

    fn trigger_action(&self, action: &'static str, args: &'static [&'static str]) {
        let rt = &self.runtime;
        if let Some(tok) = ksni::current_xdg_activation_token() {
            return dispatch_window_action(&rt.engine, &rt.apps, action, args, Some(tok));
        }
        // KDE Plasma may deliver the Wayland activation token right after the D-Bus callback;
        // wait 1 ms asynchronously without blocking a runtime worker thread.
        let rt = Arc::clone(rt);
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(1)).await;
            let tok = ksni::current_xdg_activation_token();
            dispatch_window_action(&rt.engine, &rt.apps, action, args, tok);
        });
    }

    fn trigger_quit(&self) {
        self.runtime
            .engine
            .emit_window_action("quit".to_owned(), None);
        if self.runtime.shutdown.send(true).is_err() {
            tracing::debug!("shutdown receiver already dropped");
        }
    }
}

fn standard_menu_item(label: &str, activate: fn(&mut BistreTray)) -> ksni::MenuItem<BistreTray> {
    ksni::MenuItem::Standard(ksni::menu::StandardItem {
        label: escape_dbusmenu_label(label),
        activate: Box::new(activate),
        ..ksni::menu::StandardItem::default()
    })
}

impl ksni::Tray for BistreTray {
    fn id(&self) -> String {
        self.runtime.tray_id.clone()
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
        self.trigger_action("open", &[]);
    }

    fn watcher_offline(&self, _reason: ksni::OfflineReason) -> bool {
        // Keep waiting for StatusNotifierWatcher (panel restart or slow desktop boot).
        true
    }

    fn menu(&self) -> Vec<ksni::MenuItem<Self>> {
        vec![
            standard_menu_item(&self.labels.quick_ask, |t| {
                t.trigger_action("quick_ask", &["--quick-ask"]);
            }),
            standard_menu_item(&self.labels.open, |t| t.trigger_action("open", &[])),
            standard_menu_item(&self.labels.quit, |t| t.trigger_quit()),
        ]
    }
}

pub(crate) fn dispatch_quick_ask(
    engine: &InProcessEngine,
    apps: &AttachedApps,
    token: Option<String>,
) {
    dispatch_window_action(engine, apps, "quick_ask", &["--quick-ask"], token);
}

fn dispatch_window_action(
    engine: &InProcessEngine,
    apps: &AttachedApps,
    action: &str,
    args: &[&str],
    token: Option<String>,
) {
    if apps.any() {
        engine.emit_window_action(action.to_owned(), token);
        return;
    }
    launch_sibling_ui(args, token.as_deref());
}

/// Launches the sibling `bistre_app` binary next to `bistre-daemon` when the user clicks Open
/// or Quick Ask while no Flutter window is attached.
fn launch_sibling_ui(args: &[&str], activation_token: Option<&str>) {
    let Ok(exe) = std::env::current_exe() else {
        tracing::warn!("could not resolve bistre-daemon executable path for tray open");
        return;
    };
    let Some(candidate) = exe.parent().map(|dir| dir.join("bistre_app")) else {
        return;
    };
    if !std::fs::File::open(&candidate)
        .and_then(|f| f.metadata())
        .is_ok_and(|m| m.is_file())
    {
        tracing::warn!(path = %candidate.display(), "sibling bistre_app binary not found");
        return;
    }
    let extra_env: Vec<_> = activation_token
        .filter(|t| !t.trim().is_empty())
        .map(|t| ("XDG_ACTIVATION_TOKEN", t))
        .into_iter()
        .collect();
    let os_args: Vec<_> = args.iter().map(std::ffi::OsStr::new).collect();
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
    let runtime = Arc::new(TrayRuntime {
        tray_id,
        engine,
        apps,
        shutdown,
        tray_active,
    });
    tokio::spawn(async move {
        let config_changed = runtime.engine.tray_config_changed();
        let backend = KsniBackend(Arc::clone(&runtime));
        let mut handle = None;

        loop {
            let eng = Arc::clone(&runtime.engine);
            let (want, labels) = tokio::task::spawn_blocking(move || {
                (tray_enabled_in_storage(&eng), tray_labels_in_storage(&eng))
            })
            .await
            .unwrap_or_else(|err| {
                tracing::warn!(error = %err, "tray config blocking read failed");
                (false, TrayLabels::default())
            });
            reconcile_tray_with(&backend, &runtime.tray_active, want, labels, &mut handle).await;
            tokio::select! {
                () = config_changed.notified() => {}
                () = tray_stop.notified() => break,
            }
        }
        reconcile_tray_with(
            &backend,
            &runtime.tray_active,
            false,
            TrayLabels::default(),
            &mut handle,
        )
        .await;
    })
}

trait TrayBackend: Send + Sync {
    type Handle: Send;
    fn spawn_tray(
        &self,
        labels: TrayLabels,
    ) -> impl Future<Output = Result<Self::Handle, String>> + Send;
    fn update_if_open(
        &self,
        h: &Self::Handle,
        labels: TrayLabels,
    ) -> impl Future<Output = bool> + Send;
    fn shutdown_handle(&self, h: Self::Handle) -> impl Future<Output = ()> + Send;
}

struct KsniBackend(Arc<TrayRuntime>);

impl TrayBackend for KsniBackend {
    type Handle = ksni::Handle<BistreTray>;
    async fn spawn_tray(&self, labels: TrayLabels) -> Result<Self::Handle, String> {
        BistreTray::from_runtime(&self.0, labels)
            .disable_dbus_name(is_sandboxed())
            .spawn()
            .await
            .map_err(|err| err.to_string())
    }
    async fn update_if_open(&self, h: &Self::Handle, labels: TrayLabels) -> bool {
        if h.is_closed() {
            return false;
        }
        let _updated = h.update(|tray| tray.labels = labels).await;
        true
    }
    async fn shutdown_handle(&self, h: Self::Handle) {
        h.shutdown().await;
    }
}

async fn reconcile_tray_with<B: TrayBackend>(
    backend: &B,
    tray_active: &AtomicBool,
    want: bool,
    labels: TrayLabels,
    handle: &mut Option<B::Handle>,
) {
    if !want {
        if let Some(h) = handle.take() {
            backend.shutdown_handle(h).await;
        }
        return tray_active.store(false, Ordering::Relaxed);
    }
    if let Some(existing) = handle.as_ref() {
        if backend.update_if_open(existing, labels.clone()).await {
            return tray_active.store(true, Ordering::Relaxed);
        }
        *handle = None;
    }
    let active = match backend.spawn_tray(labels).await {
        Ok(h) => {
            *handle = Some(h);
            tracing::info!("Linux StatusNotifierItem tray active");
            true
        }
        Err(err) => {
            tracing::warn!(error = %err, "Linux system tray unavailable on this session");
            false
        }
    };
    tray_active.store(active, Ordering::Relaxed);
}

#[cfg(test)]
#[path = "tray_linux_tests.rs"]
mod tests;
