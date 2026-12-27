//! IPC hardening, canonical endpoint parity, non-replaying mutating RPCs, protocol version
//! mismatch rejection, attachment import confinement, and data-wipe completion tests
//! (`D3-05`, `D5-2`, `D5-6`).

use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use bistre_protocol::{
    BistreError, BistreResult, DaemonRpcRequest, DaemonRpcResponse, DiagnosticKey,
    IPC_PROTOCOL_VERSION, ThreadMode,
};
use tempfile::tempdir;
use tokio::task::JoinHandle;

use crate::daemon_serve::{AttachedApps, serve_ipc_connection};
use crate::engine_rpc::LocalIpcEngine;
use crate::ipc_client::{daemon_ipc_endpoint, read_ipc_frame, write_ipc_frame};
use crate::{EngineClient, InProcessEngine, VaultKey};
use bistre_ipc_client::DaemonRelauncher;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn test_engine(dir: &Path) -> BistreResult<Arc<InProcessEngine>> {
    InProcessEngine::open(dir, Some(VaultKey::generate()?))
}

#[cfg(windows)]
fn unique_endpoint(_dir: &Path) -> String {
    let id = uuid::Uuid::now_v7().simple();
    format!(r"\\.\pipe\bistre-hardening-{id}")
}

#[cfg(unix)]
fn unique_endpoint(dir: &Path) -> String {
    let id = uuid::Uuid::now_v7().simple();
    format!("{}/h-{id}.sock", dir.display())
}

/// Removes a test Unix socket and any `bistre-*` runtime directory created for it.
#[cfg(unix)]
pub(super) fn cleanup_unix_test_socket(endpoint: &str) {
    let sock_path = Path::new(endpoint);
    if let Err(err) = crate::ipc_client::remove_unix_socket_if_socket(sock_path) {
        tracing::debug!(diagnostic = %err, "skipped test socket unlink");
    }
    if let Some(parent) = sock_path.parent()
        && parent
            .file_name()
            .and_then(std::ffi::OsStr::to_str)
            .is_some_and(|name| name.starts_with("bistre-"))
        && let Err(err) = std::fs::remove_dir(parent)
    {
        tracing::debug!(error = %err, "skipped test socket dir cleanup");
    }
}

/// Handle to a test IPC server that deterministically drains all accepted connection tasks on `stop()`.
pub(super) struct TestIpcServer {
    stop_tx: tokio::sync::watch::Sender<bool>,
    task: JoinHandle<()>,
}

impl TestIpcServer {
    pub(super) async fn stop(self) {
        self.stop_tx.send_replace(true);
        if self.task.await.is_err() {
            tracing::debug!("test IPC server task ended with join error");
        }
    }

    pub(super) fn abort(&self) {
        self.stop_tx.send_replace(true);
        self.task.abort();
    }
}

/// Spawns a test IPC server backed by `engine`, optionally counting accepted connections.
pub(super) fn spawn_counting_test_server(
    engine: Arc<InProcessEngine>,
    endpoint: &str,
    apps: Arc<AttachedApps>,
    accepted: Option<Arc<AtomicUsize>>,
) -> BistreResult<TestIpcServer> {
    let ep = endpoint.to_owned();
    let (stop_tx, mut stop_rx) = tokio::sync::watch::channel(false);
    #[cfg(windows)]
    {
        use tokio::net::windows::named_pipe::ServerOptions;
        let mut opts = ServerOptions::new();
        opts.first_pipe_instance(true).reject_remote_clients(true);
        let mut server = opts
            .create(&ep)
            .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable))?;
        opts.first_pipe_instance(false);
        let task = crate::task_spawn::spawn_erased(async move {
            let mut conns = crate::task_spawn::ErasedJoinSet::new();
            loop {
                let connected = tokio::select! {
                    biased;
                    _ = stop_rx.wait_for(|v| *v) => break,
                    res = server.connect() => res,
                };
                if connected.is_err() {
                    break;
                }
                if let Some(counter) = &accepted {
                    counter.fetch_add(1, Ordering::Relaxed);
                }
                let Ok(next) = opts.create(&ep) else {
                    break;
                };
                let conn = std::mem::replace(&mut server, next);
                let eng = Arc::clone(&engine);
                let apps = Arc::clone(&apps);
                conns.spawn(async move {
                    serve_ipc_connection(eng.as_ref(), conn, &apps).await;
                });
            }
            drop(server);
            conns.shutdown().await;
        });
        Ok(TestIpcServer { stop_tx, task })
    }
    #[cfg(unix)]
    {
        crate::ipc_client::prepare_unix_socket_dir(&ep)?;
        let listener = tokio::net::UnixListener::bind(&ep)
            .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable))?;
        let task = crate::task_spawn::spawn_erased(async move {
            let mut conns = crate::task_spawn::ErasedJoinSet::new();
            loop {
                let accepted_stream = tokio::select! {
                    biased;
                    _ = stop_rx.wait_for(|v| *v) => break,
                    res = listener.accept() => res,
                };
                let Ok((stream, _)) = accepted_stream else {
                    break;
                };
                if let Some(counter) = &accepted {
                    counter.fetch_add(1, Ordering::Relaxed);
                }
                let eng = Arc::clone(&engine);
                let apps = Arc::clone(&apps);
                conns.spawn(async move {
                    serve_ipc_connection(eng.as_ref(), stream, &apps).await;
                });
            }
            drop(listener);
            conns.shutdown().await;
        });
        Ok(TestIpcServer { stop_tx, task })
    }
}

fn spawn_test_server(
    engine: Arc<InProcessEngine>,
    endpoint: &str,
    apps: Arc<AttachedApps>,
) -> BistreResult<TestIpcServer> {
    spawn_counting_test_server(engine, endpoint, apps, None)
}

/// Spawns a server that handles `subscribe_events` normally, but drops the transport mid-flight
/// immediately after receiving any `send_and_stream_reply` request (incrementing `seen`).
fn spawn_drop_mutating_server(
    engine: Arc<InProcessEngine>,
    endpoint: &str,
    seen: Arc<AtomicUsize>,
) -> BistreResult<JoinHandle<()>> {
    let ep = endpoint.to_owned();
    let apps = Arc::new(AttachedApps::default());
    #[cfg(windows)]
    {
        use tokio::net::windows::named_pipe::ServerOptions;
        let mut opts = ServerOptions::new();
        opts.first_pipe_instance(true).reject_remote_clients(true);
        let mut server = opts
            .create(&ep)
            .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable))?;
        opts.first_pipe_instance(false);
        Ok(crate::task_spawn::spawn_erased(async move {
            loop {
                if server.connect().await.is_err() {
                    return;
                }
                let Ok(next) = opts.create(&ep) else {
                    return;
                };
                let mut conn = std::mem::replace(&mut server, next);
                let eng = Arc::clone(&engine);
                let apps = Arc::clone(&apps);
                let seen = Arc::clone(&seen);
                crate::task_spawn::spawn_erased(async move {
                    handle_drop_on_mutating(&eng, &mut conn, &apps, &seen).await;
                });
            }
        }))
    }
    #[cfg(unix)]
    {
        crate::ipc_client::prepare_unix_socket_dir(&ep)?;
        let listener = tokio::net::UnixListener::bind(&ep)
            .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable))?;
        Ok(crate::task_spawn::spawn_erased(async move {
            while let Ok((mut stream, _)) = listener.accept().await {
                let eng = Arc::clone(&engine);
                let apps = Arc::clone(&apps);
                let seen = Arc::clone(&seen);
                crate::task_spawn::spawn_erased(async move {
                    handle_drop_on_mutating(&eng, &mut stream, &apps, &seen).await;
                });
            }
        }))
    }
}

async fn handle_drop_on_mutating<S>(
    engine: &Arc<InProcessEngine>,
    stream: &mut S,
    apps: &AttachedApps,
    seen: &AtomicUsize,
) where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send,
{
    let Ok(req) = read_ipc_frame::<_, DaemonRpcRequest>(stream).await else {
        return;
    };
    if req.method == "send_and_stream_reply" {
        seen.fetch_add(1, Ordering::SeqCst);
        // Drop stream immediately without replying: simulates daemon crash mid-mutating-RPC.
        return;
    }
    if req.method == crate::engine_rpc::SUBSCRIBE_EVENTS {
        let ready = bistre_protocol::DaemonEventFrame {
            protocol_version: IPC_PROTOCOL_VERSION,
            daemon_epoch: 1,
            cursor: 0,
            event: None,
        };
        if write_ipc_frame(stream, &ready).await.is_ok() {
            tokio::time::sleep(Duration::from_secs(30)).await;
        }
        return;
    }
    apps.touch_activity();
    let resp =
        match crate::engine_rpc::dispatch_engine_rpc(engine.as_ref(), &req.method, &req.params)
            .await
        {
            Ok(payload) => DaemonRpcResponse::ok_json(req.request_id, payload),
            Err(err) => DaemonRpcResponse::from_error(req.request_id, err),
        };
    if write_ipc_frame(stream, &resp).await.is_err() {
        tracing::debug!("test server reply failed");
    }
}

/// Req #5 & `D3-05`: Out-of-root imported `attachments` paths are rejected fail-closed and roll
/// back the entire atomic archive import.
#[test]
fn out_of_root_imported_attachments_paths_are_rejected_atomically() -> TestResult {
    let dir = tempdir()?;
    let storage = bistre_storage::StorageHandle::open(dir.path().join("bistre.sqlite"))?;
    let initial_threads = storage.list_threads(None)?.len();

    for evil_path in [
        "attachments/../vault.bin",
        "/etc/passwd",
        "attachments/sub/nested.png",
        r"\\server\share\leak.png",
    ] {
        let archive = serde_json::json!({
            "format_version": 2,
            "exported_at_ms": 1,
            "threads": [
                {
                    "title": "Clean first thread",
                    "mode": "act",
                    "topic": "general",
                    "is_pinned": false,
                    "nodes": [{ "id": "n1", "parent_id": null, "role": "user", "content": "hi" }]
                },
                {
                    "title": "Malicious second thread",
                    "mode": "act",
                    "topic": "general",
                    "is_pinned": false,
                    "nodes": [{
                        "id": "n2",
                        "parent_id": null,
                        "role": "user",
                        "content": "look",
                        "provider_meta_json": serde_json::json!({
                            "attachments": [{
                                "id": "a1",
                                "name": "evil.bin",
                                "mime_type": "application/octet-stream",
                                "blob_rel_path": evil_path,
                                "size_bytes": 4,
                                "blake3_hex": "00"
                            }]
                        }).to_string()
                    }]
                }
            ]
        })
        .to_string();
        let err = crate::storage_files::import_threads_json(&storage, &archive)
            .err()
            .ok_or("expected attachment path denial")?;
        assert_eq!(err.key, DiagnosticKey::ToolPathDenied);
        assert_eq!(
            err.detail_code.as_deref(),
            Some("import_attachment_path_denied")
        );
        // Atomic rollback: even the valid first thread must not have been committed.
        assert_eq!(storage.list_threads(None)?.len(), initial_threads);
    }
    Ok(())
}

/// Req #6 & `D5-2`: Canonical IPC endpoint hash matches identically across trailing slashes,
/// `.` / `..` segments, and relative paths.
#[test]
fn canonical_ipc_endpoint_matches_across_path_variants() -> TestResult {
    let dir = tempdir()?;
    let base = daemon_ipc_endpoint(dir.path());
    let with_dot = daemon_ipc_endpoint(&dir.path().join("."));
    let with_parent = daemon_ipc_endpoint(&dir.path().join("child").join(".."));
    let with_slash_str = format!("{}/", dir.path().display());
    let with_slash = daemon_ipc_endpoint(Path::new(&with_slash_str));

    assert_eq!(base, with_dot);
    assert_eq!(base, with_parent);
    assert_eq!(base, with_slash);
    Ok(())
}

/// Req #8 (`D5-6`): Concurrent callers trigger a single-flight daemon spawn (not a
/// thundering herd) across repeated crash/relaunch rounds.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn single_flight_relaunch_spawns_daemon_once_across_concurrent_callers() -> TestResult {
    let dir = tempdir()?;
    let engine = test_engine(dir.path())?;
    let apps = Arc::new(AttachedApps::default());

    for _round in 0..3_usize {
        let endpoint = unique_endpoint(dir.path());
        let initial_server = spawn_test_server(Arc::clone(&engine), &endpoint, Arc::clone(&apps))?;
        let spawn_count = Arc::new(AtomicUsize::new(0));
        let spawned_handle: Arc<std::sync::Mutex<Option<TestIpcServer>>> =
            Arc::new(std::sync::Mutex::new(None));
        let relaunch: DaemonRelauncher = {
            let count = Arc::clone(&spawn_count);
            let eng = Arc::clone(&engine);
            let ep = endpoint.clone();
            let apps = Arc::clone(&apps);
            let slot = Arc::clone(&spawned_handle);
            Arc::new(move || {
                count.fetch_add(1, Ordering::SeqCst);
                #[cfg(unix)]
                if std::fs::symlink_metadata(&ep).is_ok()
                    && let Err(err) = std::fs::remove_file(&ep)
                {
                    tracing::debug!(error = %err, "stale test socket already removed");
                }
                let h = spawn_test_server(Arc::clone(&eng), &ep, Arc::clone(&apps))?;
                *bistre_protocol::lock_or_recover(&slot, "relaunch_slot") = Some(h);
                Ok(())
            })
        };

        let ipc = LocalIpcEngine::connect(endpoint.clone(), Some(relaunch)).await?;
        initial_server.stop().await;
        #[cfg(unix)]
        if std::fs::symlink_metadata(&endpoint).is_ok() {
            std::fs::remove_file(&endpoint)?;
        }

        let mut handles = Vec::new();
        for _ in 0..6 {
            let client = Arc::clone(&ipc);
            handles.push(crate::task_spawn::spawn_erased_value(async move {
                client.health().await
            }));
        }
        for h in handles {
            let res = h.await??;
            assert_eq!(res.core_version, crate::CORE_VERSION);
        }
        assert_eq!(
            spawn_count.load(Ordering::SeqCst),
            1,
            "single-flight mutex must spawn daemon exactly once across concurrent callers"
        );
        ipc.shutdown().await?;
        let spawned = bistre_protocol::lock_or_recover(&spawned_handle, "relaunch_slot").take();
        if let Some(h) = spawned {
            h.stop().await;
        }
    }
    Ok(())
}

/// Req #8 (`D5-6`): A mutating `send_and_stream_reply` RPC is NEVER auto-replayed across a
/// dropped transport or failover.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn mutating_rpc_is_never_replayed_on_dropped_transport() -> TestResult {
    let drop_dir = tempdir()?;
    let drop_engine = test_engine(drop_dir.path())?;
    let thread = drop_engine
        .create_thread(None, "Mutate".to_owned(), ThreadMode::Act, None, None)
        .await?;
    let drop_ep = unique_endpoint(drop_dir.path());
    let seen = Arc::new(AtomicUsize::new(0));
    let drop_server =
        spawn_drop_mutating_server(Arc::clone(&drop_engine), &drop_ep, Arc::clone(&seen))?;

    let ipc =
        LocalIpcEngine::connect_with_failover(drop_ep, drop_dir.path().to_path_buf(), None).await?;
    let err = ipc
        .send_and_stream_reply(thread.id.clone(), None, "Do not duplicate spend".to_owned())
        .await
        .err()
        .ok_or("expected interrupted mutating RPC")?;
    assert_eq!(err.key, DiagnosticKey::RunInterrupted);
    assert_eq!(
        err.detail_code.as_deref(),
        Some("ipc_mutating_rpc_interrupted")
    );
    assert_eq!(
        seen.load(Ordering::SeqCst),
        1,
        "mutating RPC must never be auto-replayed"
    );
    ipc.shutdown().await?;
    drop_server.abort();
    Ok(())
}

// &: Mismatched wire `protocol_version` is rejected fail-fast and unary RPCs
/// refresh `AttachedApps::last_activity_ms()` while waking all concurrent waiters.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn protocol_version_mismatch_fails_fast_and_attached_apps_wakes_all_waiters() -> TestResult {
    let dir = tempdir()?;
    let engine = test_engine(dir.path())?;
    let apps = Arc::new(AttachedApps::default());

    let n1 = apps.changed().notified();
    let n2 = apps.changed().notified();
    tokio::pin!(n1);
    tokio::pin!(n2);
    assert!(!n1.as_mut().enable());
    assert!(!n2.as_mut().enable());
    assert_eq!(apps.last_activity_ms(), 0);

    let (mut client, server) = tokio::io::duplex(4096);
    let eng_srv = Arc::clone(&engine);
    let apps_srv = Arc::clone(&apps);
    let srv_task = crate::task_spawn::spawn_erased(async move {
        serve_ipc_connection(eng_srv.as_ref(), server, &apps_srv).await;
    });
    // Send a legacy protocol_version (0) request: server must reject immediately.
    let bad_req = DaemonRpcRequest {
        protocol_version: 0,
        request_id: 42,
        method: "health".to_owned(),
        params: Box::default(),
        binary_body: None,
    };
    write_ipc_frame(&mut client, &bad_req).await?;
    let resp: DaemonRpcResponse = read_ipc_frame(&mut client).await?;
    assert_eq!(resp.protocol_version, IPC_PROTOCOL_VERSION);
    let err = resp.error.ok_or("expected protocol mismatch error")?;
    assert_eq!(err.key, DiagnosticKey::DaemonUnavailable);
    assert!(
        err.detail_code
            .as_deref()
            .is_some_and(|d| d.starts_with("ipc_protocol_mismatch"))
    );
    srv_task.await?;

    // Non-probe unary RPC refreshes last_activity_ms and wakes BOTH waiting tasks via notify_waiters().
    let (mut c2, s2) = tokio::io::duplex(4096);
    let eng_srv2 = Arc::clone(&engine);
    let apps_srv2 = Arc::clone(&apps);
    let srv_task2 = crate::task_spawn::spawn_erased(async move {
        serve_ipc_connection(eng_srv2.as_ref(), s2, &apps_srv2).await;
    });
    let good_req = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 43,
        method: "list_threads".to_owned(),
        params: serde_json::value::to_raw_value(&serde_json::json!([null]))?,
        binary_body: None,
    };
    write_ipc_frame(&mut c2, &good_req).await?;
    let good_resp: DaemonRpcResponse = read_ipc_frame(&mut c2).await?;
    assert!(good_resp.error.is_none());
    srv_task2.await?;

    assert!(apps.last_activity_ms() > 0);
    tokio::time::timeout(Duration::from_secs(2), n1).await?;
    tokio::time::timeout(Duration::from_secs(2), n2).await?;
    Ok(())
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn linux_pdeathsig_installs_from_non_main_thread() -> TestResult {
    use std::os::unix::process::ExitStatusExt;

    let handle = std::thread::spawn(|| {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()?;
        rt.block_on(async {
            let mut cmd = crate::process_util::no_window_command("/bin/sh");
            cmd.args(["-c", "sleep 30"]);
            crate::process_util::spawn_contained(&mut cmd)
        })
    });
    let (mut child, _guard) = handle.join().map_err(|_| "spawner thread panicked")??;
    // The spawning thread has exited, so PR_SET_PDEATHSIG(SIGKILL) must reap the child.
    let status = tokio::time::timeout(Duration::from_secs(5), child.wait()).await??;
    assert_eq!(status.signal(), Some(9), "expected SIGKILL, got {status:?}");
    Ok(())
}

/// While an app event stream is attached (`apps.any() == true`), bursts of non-health unary RPCs
/// advance `last_activity_ms()` without waking `apps.changed()` waiters.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn attached_unary_rpc_burst_advances_activity_without_waking_waiters() -> TestResult {
    let dir = tempdir()?;
    let engine = test_engine(dir.path())?;
    let apps = Arc::new(AttachedApps::default());

    let (mut ev_client, ev_server) = tokio::io::duplex(4096);
    let eng_ev = Arc::clone(&engine);
    let apps_ev = Arc::clone(&apps);
    let ev_task = crate::task_spawn::spawn_erased(async move {
        serve_ipc_connection(eng_ev.as_ref(), ev_server, &apps_ev).await;
    });
    let sub_req = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 1,
        method: crate::engine_rpc::SUBSCRIBE_EVENTS.to_owned(),
        params: serde_json::value::to_raw_value(&serde_json::json!([0]))?,
        binary_body: None,
    };
    write_ipc_frame(&mut ev_client, &sub_req).await?;
    let ready: bistre_protocol::DaemonEventFrame = read_ipc_frame(&mut ev_client).await?;
    assert!(ready.event.is_none());
    assert!(apps.any());

    let initial_activity = apps.last_activity_ms();
    assert!(initial_activity > 0);
    tokio::time::sleep(Duration::from_millis(5)).await;

    let notified = apps.changed().notified();
    tokio::pin!(notified);
    assert!(!notified.as_mut().enable());

    let (mut mux_client, mux_server) = tokio::io::duplex(64 * 1024);
    let eng_mux = Arc::clone(&engine);
    let apps_mux = Arc::clone(&apps);
    let mux_task = crate::task_spawn::spawn_erased(async move {
        serve_ipc_connection(eng_mux.as_ref(), mux_server, &apps_mux).await;
    });
    let open_req = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 2,
        method: crate::ipc_client::IPC_MUX_OPEN.to_owned(),
        params: Box::default(),
        binary_body: None,
    };
    write_ipc_frame(&mut mux_client, &open_req).await?;
    let ack: DaemonRpcResponse = read_ipc_frame(&mut mux_client).await?;
    assert!(ack.error.is_none());

    for i in 0_u64..100 {
        let req = DaemonRpcRequest {
            protocol_version: IPC_PROTOCOL_VERSION,
            request_id: 100 + i,
            method: "list_threads".to_owned(),
            params: serde_json::value::to_raw_value(&serde_json::json!([null]))?,
            binary_body: None,
        };
        write_ipc_frame(&mut mux_client, &req).await?;
        let resp: DaemonRpcResponse = read_ipc_frame(&mut mux_client).await?;
        assert!(resp.error.is_none());
    }
    drop(mux_client);
    mux_task.await?;

    assert!(apps.last_activity_ms() > initial_activity);
    assert!(
        tokio::time::timeout(Duration::from_millis(50), &mut notified)
            .await
            .is_err(),
        "attached unary RPC burst must not wake apps.changed() waiters"
    );

    drop(ev_client);
    ev_task.await?;
    assert!(!apps.any());
    tokio::time::timeout(Duration::from_secs(1), notified).await?;
    Ok(())
}

/// Protocol-agnostic `daemon_version_probe` answers across protocol skew without resetting the
/// daemon's idle activity timer.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn version_probe_answers_across_protocol_skew_without_touching_idle_timer() -> TestResult {
    let dir = tempdir()?;
    let engine = test_engine(dir.path())?;
    let apps = Arc::new(AttachedApps::default());

    let (mut client, server) = tokio::io::duplex(4096);
    let eng_srv = Arc::clone(&engine);
    let apps_srv = Arc::clone(&apps);
    let srv_task = crate::task_spawn::spawn_erased(async move {
        serve_ipc_connection(eng_srv.as_ref(), server, &apps_srv).await;
    });
    let probe_req = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION.saturating_add(99),
        request_id: 77,
        method: crate::ipc_client::DAEMON_VERSION_PROBE.to_owned(),
        params: Box::default(),
        binary_body: None,
    };
    write_ipc_frame(&mut client, &probe_req).await?;
    let resp: DaemonRpcResponse = read_ipc_frame(&mut client).await?;
    srv_task.await?;

    assert!(resp.error.is_none());
    assert_eq!(resp.protocol_version, IPC_PROTOCOL_VERSION);
    let payload: serde_json::Value = serde_json::from_str(resp.payload.get())?;
    assert_eq!(
        payload
            .get("protocol_version")
            .and_then(serde_json::Value::as_u64),
        Some(u64::from(IPC_PROTOCOL_VERSION))
    );
    assert_eq!(
        payload
            .get("core_version")
            .and_then(serde_json::Value::as_str),
        Some(env!("CARGO_PKG_VERSION"))
    );
    assert!(payload.get("health").is_some_and(|v| !v.is_null()));
    assert_eq!(apps.last_activity_ms(), 0);
    Ok(())
}
