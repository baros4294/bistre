//! Pure-Rust Linux `StatusNotifierItem` system tray (`ksni 0.3.8`) inside `bistre-daemon` (ADR-0003).
//!
//! Zero C/GTK dependencies; works across Wayland (GNOME `AppIndicator`, KDE Plasma, sway/waybar,
//! COSMIC) and X11. Respects `settings.ui_prefs` (`systemTrayEnabled`) and `settings.tray_labels`
//! live without restarting the daemon, and passes Wayland XDG activation tokens on window focus.

#![cfg(target_os = "linux")]

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU8, Ordering};
use std::time::Duration;

use bistre_core::{InProcessEngine, daemon_serve::AttachedApps};
use ksni::TrayMethods;
use tokio::sync::watch;

const WATCHER_UNREGISTERED: u8 = 0;
const WATCHER_ONLINE: u8 = 1;
const WATCHER_OFFLINE: u8 = 2;
const TRAY_QUIT_DETACH_TIMEOUT: Duration = Duration::from_secs(5);

fn set_tray_active(tx: &watch::Sender<bool>, active: bool) {
    tx.send_if_modified(|cur| std::mem::replace(cur, active) != active);
}

use crate::tray_config::{
    TrayLabels, escape_dbusmenu_label, fallback_argb32_icon_24, tray_enabled_in_storage,
    tray_labels_in_storage,
};

struct BistreTray {
    runtime: Arc<TrayRuntime>,
    labels: TrayLabels,
    watcher_state: Arc<AtomicU8>,
}

impl BistreTray {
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
        let rt = Arc::clone(&self.runtime);
        if !rt.apps.any() {
            if rt.shutdown.send(true).is_err() {
                tracing::debug!("shutdown receiver already dropped");
            }
        } else if !rt.quit_in_progress.swap(true, Ordering::AcqRel) {
            rt.engine.emit_window_action("quit".to_owned(), None);
            tokio::spawn(async move {
                let deadline = tokio::time::Instant::now() + rt.quit_detach_timeout;
                loop {
                    let notified = rt.apps.changed().notified();
                    tokio::pin!(notified);
                    notified.as_mut().enable();
                    if !rt.apps.any() || tokio::time::timeout_at(deadline, notified).await.is_err()
                    {
                        break;
                    }
                }
                if rt.apps.any() {
                    tracing::warn!("attached UI did not detach before tray quit timeout");
                }
                if rt.shutdown.send(true).is_err() {
                    tracing::debug!("shutdown receiver already dropped");
                }
            });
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
        let (width, height, data) = fallback_argb32_icon_24();
        vec![ksni::Icon {
            width,
            height,
            data,
        }]
    }

    fn activate(&mut self, _x: i32, _y: i32) {
        self.trigger_action("open", &[]);
    }

    fn watcher_online(&self) {
        self.watcher_state.store(WATCHER_ONLINE, Ordering::SeqCst);
        set_tray_active(&self.runtime.tray_active, true);
        tracing::info!("Linux StatusNotifierWatcher online; tray active");
    }

    fn watcher_offline(&self, _reason: ksni::OfflineReason) -> bool {
        self.watcher_state.store(WATCHER_OFFLINE, Ordering::SeqCst);
        set_tray_active(&self.runtime.tray_active, false);
        tracing::debug!("Linux StatusNotifierWatcher offline; tray inactive");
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

pub(crate) fn dispatch_quick_ask(e: &InProcessEngine, a: &AttachedApps, tok: Option<String>) {
    dispatch_window_action(e, a, "quick_ask", &["--quick-ask"], tok);
}

fn dispatch_window_action(
    e: &InProcessEngine,
    a: &AttachedApps,
    act: &str,
    args: &[&str],
    tok: Option<String>,
) {
    if a.any() {
        e.emit_window_action(act.to_owned(), tok);
    } else {
        launch_sibling_ui(args, tok.as_deref());
    }
}

/// Launches the sibling `bistre_app` binary next to `bistre-daemon` when the user clicks Open
/// or Quick Ask while no Flutter window is attached.
fn launch_sibling_ui(args: &[&str], activation_token: Option<&str>) {
    let Some(candidate) =
        std::env::current_exe().map_or(None, |exe| exe.parent().map(|dir| dir.join("bistre_app")))
    else {
        return tracing::warn!("could not resolve bistre-daemon executable path for tray open");
    };
    if !std::fs::metadata(&candidate).is_ok_and(|m| m.is_file()) {
        return tracing::warn!(path = %candidate.display(), "sibling bistre_app binary not found");
    }
    let extra_env = activation_token
        .filter(|t| !t.trim().is_empty())
        .map(|t| [("XDG_ACTIVATION_TOKEN", t)]);
    let os_args: Vec<_> = args.iter().map(std::ffi::OsStr::new).collect();
    if let Err(err) = bistre_core::process_util::spawn_detached_with_env(
        &candidate,
        &os_args,
        extra_env.as_ref().map_or(&[], <[_; 1]>::as_slice),
    ) {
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
    tray_active: Arc<watch::Sender<bool>>,
    quit_in_progress: AtomicBool,
    quit_detach_timeout: Duration,
}

/// Spawns the event-driven Linux tray lifecycle manager. Reacts immediately whenever Flutter
/// updates `settings.ui_prefs` or `settings.tray_labels` in `kv_meta`, and unregisters cleanly
/// when `stop` transitions to `true`.
pub(crate) fn spawn_linux_tray_task(
    tray_id: String,
    engine: Arc<InProcessEngine>,
    apps: Arc<AttachedApps>,
    shutdown: Arc<watch::Sender<bool>>,
    mut stop: watch::Receiver<bool>,
    tray_active: Arc<watch::Sender<bool>>,
) -> tokio::task::JoinHandle<()> {
    let rt = Arc::new(TrayRuntime {
        tray_id,
        engine,
        apps,
        shutdown,
        tray_active,
        quit_in_progress: AtomicBool::new(false),
        quit_detach_timeout: TRAY_QUIT_DETACH_TIMEOUT,
    });
    tokio::spawn(async move {
        let changed = rt.engine.tray_config_changed();
        let (backend, active, mut handle) = (KsniBackend(Arc::clone(&rt)), &rt.tray_active, None);
        while !*stop.borrow() {
            let eng = Arc::clone(&rt.engine);
            let read = tokio::task::spawn_blocking(move || {
                tray_enabled_in_storage(&eng).then(|| tray_labels_in_storage(&eng))
            });
            let Some(res) = crate::race_stop(&mut stop, read).await else {
                break;
            };
            let labels = res.unwrap_or_else(|e| {
                tracing::warn!(error = %e, "tray config blocking read failed");
                None
            });
            reconcile_tray_with(&backend, active, labels, &mut handle, &mut stop).await;
            let Some(()) = crate::race_stop(&mut stop, changed.notified()).await else {
                break;
            };
        }
        reconcile_tray_with(&backend, active, None, &mut handle, &mut stop).await;
    })
}

trait TrayBackend: Send + Sync {
    type Handle: Send;
    fn spawn_tray(
        &self,
        l: TrayLabels,
        ws: Arc<AtomicU8>,
    ) -> impl Future<Output = Result<Self::Handle, String>> + Send;
    fn is_open(&self, h: &Self::Handle) -> bool;
    fn update_labels(&self, h: &Self::Handle, l: TrayLabels) -> impl Future<Output = ()> + Send;
    fn shutdown_handle(&self, h: Self::Handle) -> impl Future<Output = ()> + Send;
}

struct KsniBackend(Arc<TrayRuntime>);

impl TrayBackend for KsniBackend {
    type Handle = ksni::Handle<BistreTray>;
    async fn spawn_tray(
        &self,
        labels: TrayLabels,
        watcher_state: Arc<AtomicU8>,
    ) -> Result<Self::Handle, String> {
        BistreTray {
            runtime: Arc::clone(&self.0),
            labels,
            watcher_state,
        }
        .disable_dbus_name(is_sandboxed())
        .assume_sni_available(true)
        .spawn()
        .await
        .map_err(|e| e.to_string())
    }
    fn is_open(&self, h: &Self::Handle) -> bool {
        !h.is_closed()
    }
    async fn update_labels(&self, h: &Self::Handle, l: TrayLabels) {
        let _updated = h.update(|t| t.labels = l).await;
    }
    async fn shutdown_handle(&self, h: Self::Handle) {
        h.shutdown().await;
    }
}

fn mark_initial_online_if_not_offline(ws: &AtomicU8, tray_active: &watch::Sender<bool>) {
    use Ordering::SeqCst;
    if ws
        .compare_exchange(WATCHER_UNREGISTERED, WATCHER_ONLINE, SeqCst, SeqCst)
        .is_ok()
    {
        set_tray_active(tray_active, true);
        tracing::info!("Linux StatusNotifierItem tray active");
    }
}

async fn reconcile_tray_with<B: TrayBackend>(
    backend: &B,
    active: &watch::Sender<bool>,
    labels: Option<TrayLabels>,
    handle: &mut Option<B::Handle>,
    stop: &mut watch::Receiver<bool>,
) {
    let Some(labels) = labels else {
        if let Some(h) = handle.take() {
            backend.shutdown_handle(h).await;
        }
        return set_tray_active(active, false);
    };
    if let Some(existing) = handle.as_ref() {
        if backend.is_open(existing) {
            let _updated = crate::race_stop(stop, backend.update_labels(existing, labels)).await;
            return;
        }
        *handle = None;
        set_tray_active(active, false);
    }
    let ws = Arc::new(AtomicU8::new(WATCHER_UNREGISTERED));
    match crate::race_stop(stop, backend.spawn_tray(labels, Arc::clone(&ws))).await {
        Some(Ok(h)) => {
            *handle = Some(h);
            mark_initial_online_if_not_offline(&ws, active);
        }
        Some(Err(err)) => {
            tracing::warn!(error = %err, "Linux system tray unavailable on this session");
            set_tray_active(active, false);
        }
        None => {}
    }
}

#[cfg(test)]
#[path = "tray_linux_tests.rs"]
mod tests;
