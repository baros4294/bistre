use std::sync::Mutex;

use bistre_core::VaultKey;
use bistre_core::daemon_serve::serve_ipc_connection;
use bistre_core::ipc_client::{read_ipc_frame, write_ipc_frame};
use bistre_protocol::{
    DaemonEventFrame, DaemonRpcRequest, EngineEvent, IPC_PROTOCOL_VERSION, lock_or_recover,
};
use ksni::Tray as _;

use super::*;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn test_runtime(
    dir: &std::path::Path,
) -> Result<(Arc<TrayRuntime>, watch::Receiver<bool>), Box<dyn std::error::Error>> {
    let engine = InProcessEngine::open(dir, Some(VaultKey::generate()?))?;
    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    Ok((
        Arc::new(TrayRuntime {
            tray_id: "dev.bistre.test".to_owned(),
            engine,
            apps: Arc::new(AttachedApps::default()),
            shutdown: Arc::new(shutdown_tx),
            tray_active: Arc::new(AtomicBool::new(false)),
        }),
        shutdown_rx,
    ))
}

#[derive(Default)]
struct MockTrayBackend {
    fail_spawn: AtomicBool,
    spawns: Arc<Mutex<Vec<TrayLabels>>>,
    handle_closed: Arc<AtomicBool>,
    updates: Arc<Mutex<Vec<TrayLabels>>>,
    shutdowns: Arc<AtomicBool>,
}

impl TrayBackend for MockTrayBackend {
    type Handle = ();

    fn spawn_tray(&self, labels: TrayLabels) -> impl Future<Output = Result<Self::Handle, String>> {
        if self.fail_spawn.load(Ordering::SeqCst) {
            return std::future::ready(Err("dbus unavailable".to_owned()));
        }
        lock_or_recover(&self.spawns, "spawns").push(labels);
        std::future::ready(Ok(()))
    }

    fn update_if_open(
        &self,
        _handle: &Self::Handle,
        labels: TrayLabels,
    ) -> impl Future<Output = bool> {
        if self.handle_closed.load(Ordering::SeqCst) {
            return std::future::ready(false);
        }
        lock_or_recover(&self.updates, "updates").push(labels);
        std::future::ready(true)
    }

    fn shutdown_handle(&self, _handle: Self::Handle) -> impl Future<Output = ()> {
        self.shutdowns.store(true, Ordering::SeqCst);
        std::future::ready(())
    }
}

#[tokio::test]
async fn bistre_tray_metadata_menu_and_actions_dispatch_when_attached() -> TestResult {
    let dir = tempfile::tempdir()?;
    let (runtime, shutdown_rx) = test_runtime(dir.path())?;
    let mut rx = runtime.engine.subscribe_events();

    // Attach a live IPC event subscriber so `runtime.apps.any()` is true.
    let (mut client, server) = tokio::io::duplex(4096);
    let eng = Arc::clone(&runtime.engine);
    let apps = Arc::clone(&runtime.apps);
    let attach_task = tokio::spawn(async move {
        serve_ipc_connection(eng.as_ref(), server, &apps).await;
    });
    let sub_req = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 1,
        method: "subscribe_events".to_owned(),
        params: serde_json::json!([0]),
    };
    write_ipc_frame(&mut client, &sub_req).await?;
    let ready: DaemonEventFrame = read_ipc_frame(&mut client).await?;
    assert!(ready.event.is_none());
    assert!(runtime.apps.any());

    let tray = BistreTray::from_runtime(
        &runtime,
        TrayLabels {
            quick_ask: "Quick_Ask".to_owned(),
            open: "Open".to_owned(),
            quit: "Quit".to_owned(),
        },
    );
    assert_eq!(tray.id(), "dev.bistre.test");
    assert_eq!(tray.title(), "Bistre");
    assert_eq!(tray.icon_name(), "bistre");
    assert_eq!(tray.icon_pixmap().len(), 1);
    assert!(tray.watcher_offline(ksni::OfflineReason::No));
    assert_eq!(tray.menu().len(), 3);

    dispatch_quick_ask(&runtime.engine, &runtime.apps, Some("tok-1".to_owned()));
    let ev = tokio::time::timeout(Duration::from_secs(2), rx.recv()).await??;
    assert_eq!(
        ev,
        EngineEvent::WindowActionRequested {
            action: "quick_ask".to_owned(),
            activation_token: Some("tok-1".to_owned()),
        }
    );

    tray.trigger_quit();
    let quit_ev = tokio::time::timeout(Duration::from_secs(2), rx.recv()).await??;
    assert_eq!(
        quit_ev,
        EngineEvent::WindowActionRequested {
            action: "quit".to_owned(),
            activation_token: None,
        }
    );
    assert!(*shutdown_rx.borrow());
    drop(client);
    attach_task.await?;
    Ok(())
}

#[tokio::test]
async fn reconcile_tray_spawns_updates_respawns_on_close_and_shuts_down() -> TestResult {
    let dir = tempfile::tempdir()?;
    let (runtime, _shutdown_rx) = test_runtime(dir.path())?;
    let backend = MockTrayBackend::default();
    let mut handle = None;

    let active = &runtime.tray_active;
    reconcile_tray_with(&backend, active, true, TrayLabels::default(), &mut handle).await;
    assert!(active.load(Ordering::SeqCst));
    assert!(handle.is_some());

    let updated = TrayLabels {
        quick_ask: "Ask".to_owned(),
        open: "Show".to_owned(),
        quit: "Exit".to_owned(),
    };
    reconcile_tray_with(&backend, active, true, updated.clone(), &mut handle).await;
    assert_eq!(lock_or_recover(&backend.spawns, "spawns").len(), 1);
    assert_eq!(lock_or_recover(&backend.updates, "updates").len(), 1);

    backend.handle_closed.store(true, Ordering::SeqCst);
    reconcile_tray_with(&backend, active, true, updated, &mut handle).await;
    assert_eq!(lock_or_recover(&backend.spawns, "spawns").len(), 2);

    reconcile_tray_with(&backend, active, false, TrayLabels::default(), &mut handle).await;
    assert!(!active.load(Ordering::SeqCst));
    assert!(handle.is_none());
    assert!(backend.shutdowns.load(Ordering::SeqCst));

    backend.fail_spawn.store(true, Ordering::SeqCst);
    reconcile_tray_with(&backend, active, true, TrayLabels::default(), &mut handle).await;
    assert!(!active.load(Ordering::SeqCst));
    assert!(handle.is_none());
    Ok(())
}
