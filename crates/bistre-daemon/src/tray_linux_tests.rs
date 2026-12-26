use std::sync::Mutex;
use std::sync::atomic::AtomicBool;

use bistre_core::VaultKey;
use bistre_core::daemon_serve::serve_ipc_connection;
use bistre_core::ipc_client::{daemon_ipc_endpoint, read_ipc_frame, write_ipc_frame};
use bistre_protocol::{
    DaemonEventFrame, DaemonRpcRequest, DaemonRpcResponse, EngineEvent, IPC_PROTOCOL_VERSION,
    ThreadMode, lock_or_recover,
};
use ksni::Tray as _;

use super::*;
use crate::ipc_server::{remove_stale_socket, spawn_ipc_server_task};

type TestResult = Result<(), Box<dyn std::error::Error>>;
type TestRuntime = (
    Arc<TrayRuntime>,
    watch::Receiver<bool>,
    watch::Receiver<bool>,
);

fn test_runtime_with_timeout(
    dir: &std::path::Path,
    quit_detach_timeout: Duration,
) -> Result<TestRuntime, Box<dyn std::error::Error>> {
    let engine = InProcessEngine::open(dir, Some(VaultKey::generate()?))?;
    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let (tray_tx, tray_rx) = watch::channel(false);
    Ok((
        Arc::new(TrayRuntime {
            tray_id: "dev.bistre.test".to_owned(),
            engine,
            apps: Arc::new(AttachedApps::default()),
            shutdown: Arc::new(shutdown_tx),
            tray_active: Arc::new(tray_tx),
            quit_in_progress: AtomicBool::new(false),
            quit_detach_timeout,
        }),
        shutdown_rx,
        tray_rx,
    ))
}

fn test_runtime(dir: &std::path::Path) -> Result<TestRuntime, Box<dyn std::error::Error>> {
    test_runtime_with_timeout(dir, TRAY_QUIT_DETACH_TIMEOUT)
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

    fn spawn_tray(
        &self,
        labels: TrayLabels,
        _watcher_state: Arc<AtomicU8>,
    ) -> impl Future<Output = Result<Self::Handle, String>> {
        if self.fail_spawn.load(Ordering::SeqCst) {
            return std::future::ready(Err("dbus unavailable".to_owned()));
        }
        lock_or_recover(&self.spawns, "spawns").push(labels);
        std::future::ready(Ok(()))
    }

    fn is_open(&self, _handle: &Self::Handle) -> bool {
        !self.handle_closed.load(Ordering::SeqCst)
    }

    fn update_labels(
        &self,
        _handle: &Self::Handle,
        labels: TrayLabels,
    ) -> impl Future<Output = ()> {
        lock_or_recover(&self.updates, "updates").push(labels);
        std::future::ready(())
    }

    fn shutdown_handle(&self, _handle: Self::Handle) -> impl Future<Output = ()> {
        self.shutdowns.store(true, Ordering::SeqCst);
        std::future::ready(())
    }
}

fn test_tray(runtime: &Arc<TrayRuntime>, labels: TrayLabels) -> BistreTray {
    BistreTray {
        runtime: Arc::clone(runtime),
        labels,
        watcher_state: Arc::new(AtomicU8::new(WATCHER_UNREGISTERED)),
    }
}

async fn subscribe_on<S>(stream: &mut S) -> TestResult
where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin,
{
    let req = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 1,
        method: "subscribe_events".to_owned(),
        params: serde_json::value::to_raw_value(&serde_json::json!([0]))?,
    };
    write_ipc_frame(stream, &req).await?;
    let ready: DaemonEventFrame = read_ipc_frame(stream).await?;
    assert!(ready.event.is_none());
    Ok(())
}

async fn attach_duplex_client(
    rt: &TrayRuntime,
) -> Result<(tokio::io::DuplexStream, tokio::task::JoinHandle<()>), Box<dyn std::error::Error>> {
    let (mut client, server) = tokio::io::duplex(4096);
    let (eng, apps) = (Arc::clone(&rt.engine), Arc::clone(&rt.apps));
    let task = tokio::spawn(async move { serve_ipc_connection(eng.as_ref(), server, &apps).await });
    subscribe_on(&mut client).await?;
    assert!(rt.apps.any());
    Ok((client, task))
}

#[tokio::test]
async fn bistre_tray_metadata_menu_actions_dispatch() -> TestResult {
    let dir = tempfile::tempdir()?;
    let (runtime, mut shutdown_rx, _tray_rx) = test_runtime(dir.path())?;
    let mut rx = runtime.engine.subscribe_events();
    let (client, attach_task) = attach_duplex_client(&runtime).await?;

    let mut tray = test_tray(
        &runtime,
        TrayLabels {
            open: "Open".to_owned(),
            quit: "Quit".to_owned(),
        },
    );
    assert_eq!(
        (
            tray.id().as_str(),
            tray.title().as_str(),
            tray.icon_name().as_str()
        ),
        ("dev.bistre.test", "Bistre", "bistre")
    );
    let menu = tray.menu();
    assert_eq!((tray.icon_pixmap().len(), menu.len()), (1, 2));
    let labels: Vec<&str> = menu
        .iter()
        .filter_map(|item| match item {
            ksni::MenuItem::Standard(s) => Some(s.label.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(labels, vec!["Open", "Quit"]);
    assert!(tray.watcher_offline(ksni::OfflineReason::No));

    dispatch_window_action(
        &runtime.engine,
        &runtime.apps,
        "open",
        &[],
        Some("tok-1".to_owned()),
    );
    let ev = tokio::time::timeout(Duration::from_secs(2), rx.recv()).await??;
    assert_eq!(
        ev,
        EngineEvent::WindowActionRequested {
            action: "open".to_owned(),
            activation_token: Some("tok-1".to_owned()),
        }
    );

    tray.activate(0, 0);
    let activate_ev = tokio::time::timeout(Duration::from_secs(2), rx.recv()).await??;
    assert_eq!(
        activate_ev,
        EngineEvent::WindowActionRequested {
            action: "open".to_owned(),
            activation_token: None,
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
    assert!(!*shutdown_rx.borrow());
    tray.trigger_quit();
    assert!(rx.try_recv().is_err());

    drop(client);
    attach_task.await?;
    tokio::time::timeout(Duration::from_secs(2), shutdown_rx.wait_for(|&s| s)).await??;
    assert!(*shutdown_rx.borrow());
    Ok(())
}

#[tokio::test]
async fn trigger_quit_headless_signals_shutdown() -> TestResult {
    let dir = tempfile::tempdir()?;
    let (runtime, shutdown_rx, _tray_rx) = test_runtime(dir.path())?;
    assert!(!runtime.apps.any());
    test_tray(&runtime, TrayLabels::default()).trigger_quit();
    assert!(*shutdown_rx.borrow());
    Ok(())
}

#[tokio::test]
async fn trigger_quit_hung_client_timeout() -> TestResult {
    let dir = tempfile::tempdir()?;
    let (runtime, mut shutdown_rx, _tray_rx) =
        test_runtime_with_timeout(dir.path(), Duration::from_millis(80))?;
    let mut rx = runtime.engine.subscribe_events();
    let (client, attach_task) = attach_duplex_client(&runtime).await?;

    test_tray(&runtime, TrayLabels::default()).trigger_quit();
    let quit_ev = tokio::time::timeout(Duration::from_secs(2), rx.recv()).await??;
    assert_eq!(
        quit_ev,
        EngineEvent::WindowActionRequested {
            action: "quit".to_owned(),
            activation_token: None,
        }
    );
    assert!(!*shutdown_rx.borrow());
    tokio::time::timeout(Duration::from_secs(2), shutdown_rx.wait_for(|&s| s)).await??;
    assert!(*shutdown_rx.borrow() && runtime.apps.any());

    drop(client);
    attach_task.await?;
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn live_daemon_flushes_after_tray_quit() -> TestResult {
    let dir = tempfile::tempdir()?;
    let (runtime, mut shutdown_rx, _tray_rx) = test_runtime(dir.path())?;
    let thread = runtime.engine.storage().create_thread(
        None,
        "Tray quit flush",
        ThreadMode::Act,
        None,
        None,
    )?;
    let endpoint = daemon_ipc_endpoint(dir.path());
    let (ipc_stop_tx, ready_rx, ipc_task) = spawn_ipc_server_task(
        Arc::clone(&runtime.engine),
        endpoint.clone(),
        Arc::clone(&runtime.apps),
        Arc::clone(&runtime.shutdown),
    );
    ready_rx.await?;

    let mut sub_client = tokio::net::UnixStream::connect(&endpoint).await?;
    subscribe_on(&mut sub_client).await?;
    assert!(runtime.apps.any());

    test_tray(&runtime, TrayLabels::default()).trigger_quit();
    let quit_frame: DaemonEventFrame =
        tokio::time::timeout(Duration::from_secs(2), read_ipc_frame(&mut sub_client)).await??;
    assert_eq!(
        quit_frame.event,
        Some(EngineEvent::WindowActionRequested {
            action: "quit".to_owned(),
            activation_token: None,
        })
    );
    assert!(!*shutdown_rx.borrow());

    let mut write_client = tokio::net::UnixStream::connect(&endpoint).await?;
    let save_req = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 2,
        method: "save_draft".to_owned(),
        params: serde_json::value::to_raw_value(&serde_json::json!([
            thread.id,
            "unsaved draft before quit"
        ]))?,
    };
    write_ipc_frame(&mut write_client, &save_req).await?;
    let resp: DaemonRpcResponse =
        tokio::time::timeout(Duration::from_secs(2), read_ipc_frame(&mut write_client)).await??;
    assert!(resp.error.is_none());
    drop(write_client);

    drop(sub_client);
    tokio::time::timeout(Duration::from_secs(2), shutdown_rx.wait_for(|&s| s)).await??;
    assert!(*shutdown_rx.borrow());

    ipc_stop_tx.send_replace(Some(crate::ShutdownBudget::normal()));
    tokio::time::timeout(Duration::from_secs(2), ipc_task).await???;
    remove_stale_socket(std::path::Path::new(&endpoint));
    assert_eq!(
        runtime
            .engine
            .storage()
            .load_draft(&thread.id)?
            .map(|d| d.text)
            .as_deref(),
        Some("unsaved draft before quit")
    );
    runtime.engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn watcher_callbacks_toggle_tray_active() -> TestResult {
    let dir = tempfile::tempdir()?;
    let (runtime, _shutdown_rx, mut tray_rx) = test_runtime(dir.path())?;
    let watcher_state = Arc::new(AtomicU8::new(WATCHER_UNREGISTERED));
    let tray = BistreTray {
        runtime: Arc::clone(&runtime),
        labels: TrayLabels::default(),
        watcher_state: Arc::clone(&watcher_state),
    };

    // If ksni reports watcher offline during spawn, initial registration must stay false.
    assert!(tray.watcher_offline(ksni::OfflineReason::No));
    mark_initial_online_if_not_offline(&watcher_state, &runtime.tray_active);
    assert!(!*tray_rx.borrow());

    // When a panel later appears, watcher_online flips tray_active to true and notifies.
    tray.watcher_online();
    tray_rx.changed().await?;
    assert!(*tray_rx.borrow());

    // When the panel goes away, watcher_offline flips tray_active to false and returns true.
    assert!(tray.watcher_offline(ksni::OfflineReason::No));
    tray_rx.changed().await?;
    assert!(!*tray_rx.borrow());
    Ok(())
}

#[tokio::test]
async fn reconcile_tray_lifecycle_transitions() -> TestResult {
    let dir = tempfile::tempdir()?;
    let (runtime, _shutdown_rx, tray_rx) = test_runtime(dir.path())?;
    let (_stop_tx, mut stop_rx) = watch::channel(false);
    let backend = MockTrayBackend::default();
    let mut handle = None;
    let active = &runtime.tray_active;

    reconcile_tray_with(
        &backend,
        active,
        Some(TrayLabels::default()),
        &mut handle,
        &mut stop_rx,
    )
    .await;
    assert!(*tray_rx.borrow() && handle.is_some());

    let updated = TrayLabels {
        open: "Show".to_owned(),
        quit: "Exit".to_owned(),
    };
    reconcile_tray_with(
        &backend,
        active,
        Some(updated.clone()),
        &mut handle,
        &mut stop_rx,
    )
    .await;
    assert_eq!(lock_or_recover(&backend.spawns, "spawns").len(), 1);
    assert_eq!(lock_or_recover(&backend.updates, "updates").len(), 1);

    backend.handle_closed.store(true, Ordering::SeqCst);
    reconcile_tray_with(&backend, active, Some(updated), &mut handle, &mut stop_rx).await;
    assert_eq!(lock_or_recover(&backend.spawns, "spawns").len(), 2);

    reconcile_tray_with(&backend, active, None, &mut handle, &mut stop_rx).await;
    assert!(!*tray_rx.borrow() && handle.is_none() && backend.shutdowns.load(Ordering::SeqCst));

    backend.fail_spawn.store(true, Ordering::SeqCst);
    reconcile_tray_with(
        &backend,
        active,
        Some(TrayLabels::default()),
        &mut handle,
        &mut stop_rx,
    )
    .await;
    assert!(!*tray_rx.borrow() && handle.is_none());
    Ok(())
}

#[tokio::test]
async fn pre_cancelled_watch_exits_tray_task() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), Some(VaultKey::generate()?))?;
    let (shutdown_tx, _shutdown_rx) = watch::channel(false);
    let (stop_tx, stop_rx) = watch::channel(true);
    let (tray_tx, tray_rx) = watch::channel(false);
    let task = spawn_linux_tray_task(
        "bistre-test".to_owned(),
        engine,
        Arc::new(AttachedApps::default()),
        Arc::new(shutdown_tx),
        stop_rx,
        Arc::new(tray_tx),
    );
    tokio::time::timeout(Duration::from_millis(200), task).await??;
    assert!(!*tray_rx.borrow());
    drop(stop_tx);
    Ok(())
}
