//! Tests for the lock-coupled upgrade protocol, semver skew guard, and mux recovery.

use crate::handshake::{DaemonVersionRelation, compare_daemon_version};

#[cfg(unix)]
use std::path::PathBuf;
#[cfg(unix)]
use std::sync::Arc;
#[cfg(unix)]
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
#[cfg(unix)]
use std::time::{Duration, Instant};

#[cfg(unix)]
use bistre_protocol::{
    AppHealthSnapshot, BistreError, DaemonRpcRequest, DaemonRpcResponse, DiagnosticKey,
    IPC_PROTOCOL_VERSION,
};
#[cfg(unix)]
use tempfile::tempdir;
#[cfg(unix)]
use tokio::sync::Notify;

#[cfg(unix)]
use crate::CORE_VERSION;
#[cfg(unix)]
use crate::client::{
    DAEMON_SHUTDOWN, DAEMON_VERSION_PROBE, IPC_MUX_OPEN, prepare_unix_socket_dir,
    probe_daemon_alive, read_ipc_frame, write_ipc_frame,
};
#[cfg(unix)]
use crate::handshake::probe_handshake;
#[cfg(unix)]
use crate::locks::{
    DAEMON_DOWNGRADE_BLOCKED, DAEMON_VERSION_UNPARSEABLE, WriterLock, probe_daemon_health,
};
#[cfg(unix)]
use crate::pool::{IpcMuxPool, PersistentFrameReader};
#[cfg(unix)]
use crate::raw_client::spawn_daemon_with_retry;
#[cfg(unix)]
use crate::relaunch::RelaunchCoordinator;

#[cfg(unix)]
type TestResult = Result<(), Box<dyn std::error::Error>>;

#[cfg(unix)]
fn sample_health(core_version: &str) -> AppHealthSnapshot {
    AppHealthSnapshot {
        core_version: core_version.to_owned(),
        schema_version: 6,
        wal_mode_active: true,
        thread_count: 0,
        node_count: 0,
        active_runs: 0,
        status_key: DiagnosticKey::Ok,
        vault_state: bistre_protocol::VaultState::Unlocked,
        vault_detail: None,
    }
}

#[test]
fn compare_daemon_version_orders_protocol_semver() {
    assert_eq!(
        compare_daemon_version(1, "2.7.0", 1, "2.7.0"),
        DaemonVersionRelation::Compatible
    );
    assert_eq!(
        compare_daemon_version(1, "2.6.9", 1, "2.7.0"),
        DaemonVersionRelation::DaemonOlder
    );
    assert_eq!(
        compare_daemon_version(1, "2.7.0-beta.1", 1, "2.7.0"),
        DaemonVersionRelation::DaemonOlder
    );
    assert_eq!(
        compare_daemon_version(1, "2.7.1", 1, "2.7.0"),
        DaemonVersionRelation::DaemonNewer
    );
    assert_eq!(
        compare_daemon_version(0, "99.0.0", 1, "2.7.0"),
        DaemonVersionRelation::DaemonOlder
    );
    assert_eq!(
        compare_daemon_version(2, "0.1.0", 1, "2.7.0"),
        DaemonVersionRelation::DaemonNewer
    );
    assert_eq!(
        compare_daemon_version(1, "not-semver", 1, "2.7.0"),
        DaemonVersionRelation::Unparseable
    );
}

#[cfg(unix)]
struct MockDaemonOpts {
    protocol_version: u32,
    core_version: String,
    drain_delay: Duration,
    hold_lock: Option<PathBuf>,
    reject_mux: bool,
}

#[cfg(unix)]
struct MockDaemonHandle {
    shutdowns: Arc<AtomicUsize>,
    mux_opens: Arc<AtomicUsize>,
    stop: Arc<Notify>,
    task: tokio::task::JoinHandle<()>,
}

#[cfg(unix)]
impl MockDaemonHandle {
    fn abort(self) {
        self.stop.notify_waiters();
        self.task.abort();
    }
}

#[cfg(unix)]
struct MockConnCtx {
    proto: u32,
    core: String,
    reject_mux: bool,
    shutdowns: Arc<AtomicUsize>,
    mux_opens: Arc<AtomicUsize>,
    stop: Arc<Notify>,
}

#[cfg(unix)]
fn spawn_mock_daemon(
    endpoint: &str,
    opts: MockDaemonOpts,
) -> Result<MockDaemonHandle, Box<dyn std::error::Error>> {
    prepare_unix_socket_dir(endpoint)?;
    let listener = tokio::net::UnixListener::bind(endpoint)?;
    let lock = match opts.hold_lock {
        Some(ref dir) => WriterLock::try_acquire(dir)?,
        None => None,
    };
    let shutdowns = Arc::new(AtomicUsize::new(0));
    let mux_opens = Arc::new(AtomicUsize::new(0));
    let stop = Arc::new(Notify::new());
    let ep = endpoint.to_owned();
    let ctx = Arc::new(MockConnCtx {
        proto: opts.protocol_version,
        core: opts.core_version,
        reject_mux: opts.reject_mux,
        shutdowns: Arc::clone(&shutdowns),
        mux_opens: Arc::clone(&mux_opens),
        stop: Arc::clone(&stop),
    });

    let task = crate::task_spawn::spawn_erased(async move {
        let mut held_lock = lock;
        loop {
            let accepted = tokio::select! {
                res = listener.accept() => res,
                () = ctx.stop.notified() => break,
            };
            let Ok((mut stream, _)) = accepted else {
                break;
            };
            let conn_ctx = Arc::clone(&ctx);
            crate::task_spawn::spawn_erased(async move {
                handle_mock_conn(&mut stream, &conn_ctx).await;
            });
        }
        drop(listener);
        if let Err(err) = crate::client::remove_unix_socket_if_socket(std::path::Path::new(&ep)) {
            tracing::debug!(diagnostic = %err, "mock socket cleanup skipped");
        }
        if !opts.drain_delay.is_zero() {
            tokio::time::sleep(opts.drain_delay).await;
        }
        drop(held_lock.take());
    });
    Ok(MockDaemonHandle {
        shutdowns,
        mux_opens,
        stop,
        task,
    })
}

#[cfg(unix)]
async fn write_mock_reply(stream: &mut tokio::net::UnixStream, resp: &DaemonRpcResponse) {
    if let Err(err) = write_ipc_frame(stream, resp).await {
        tracing::debug!(diagnostic = %err, "mock reply write failed");
    }
}

#[cfg(unix)]
async fn handle_mock_mux(stream: &mut tokio::net::UnixStream, req_id: u64, ctx: &MockConnCtx) {
    if ctx.reject_mux {
        let resp = DaemonRpcResponse {
            protocol_version: ctx.proto,
            request_id: req_id,
            payload: Box::default(),
            error: Some(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "unknown_rpc_method",
            )),
            binary_payload: None,
        };
        write_mock_reply(stream, &resp).await;
        return;
    }
    ctx.mux_opens.fetch_add(1, Ordering::SeqCst);
    let ack = DaemonRpcResponse {
        protocol_version: ctx.proto,
        request_id: req_id,
        payload: serde_json::value::to_raw_value(&true).unwrap_or_else(|_| Box::default()),
        error: None,
        binary_payload: None,
    };
    if write_ipc_frame(stream, &ack).await.is_err() {
        return;
    }
    let mut reader = PersistentFrameReader::default();
    while let Ok(Some(mux_req)) = reader.read_next::<_, DaemonRpcRequest>(stream).await {
        let reply = DaemonRpcResponse {
            protocol_version: ctx.proto,
            request_id: mux_req.request_id,
            payload: serde_json::value::to_raw_value(&serde_json::json!({ "ok": true }))
                .unwrap_or_else(|_| Box::default()),
            error: None,
            binary_payload: None,
        };
        if write_ipc_frame(stream, &reply).await.is_err() {
            break;
        }
    }
}

#[cfg(unix)]
async fn handle_mock_conn(stream: &mut tokio::net::UnixStream, ctx: &MockConnCtx) {
    let Ok(req) = read_ipc_frame::<_, DaemonRpcRequest>(stream).await else {
        return;
    };
    if req.method == DAEMON_SHUTDOWN {
        ctx.shutdowns.fetch_add(1, Ordering::SeqCst);
        let resp = DaemonRpcResponse {
            protocol_version: ctx.proto,
            request_id: req.request_id,
            payload: serde_json::value::to_raw_value(&serde_json::json!({ "shutting_down": true }))
                .unwrap_or_else(|_| Box::default()),
            error: None,
            binary_payload: None,
        };
        write_mock_reply(stream, &resp).await;
        ctx.stop.notify_waiters();
        return;
    }
    if req.method == DAEMON_VERSION_PROBE {
        let resp = DaemonRpcResponse {
            protocol_version: ctx.proto,
            request_id: req.request_id,
            payload: serde_json::value::to_raw_value(&serde_json::json!({
                "protocol_version": ctx.proto,
                "core_version": ctx.core,
                "health": sample_health(&ctx.core),
            }))
            .unwrap_or_else(|_| Box::default()),
            error: None,
            binary_payload: None,
        };
        write_mock_reply(stream, &resp).await;
        return;
    }
    if req.protocol_version != ctx.proto {
        let err = BistreError::with_detail(
            DiagnosticKey::DaemonUnavailable,
            format!(
                "ipc_protocol_mismatch:client={};server={}",
                req.protocol_version, ctx.proto
            ),
        );
        let resp = DaemonRpcResponse {
            protocol_version: ctx.proto,
            request_id: req.request_id,
            payload: Box::default(),
            error: Some(err),
            binary_payload: None,
        };
        write_mock_reply(stream, &resp).await;
        return;
    }
    if req.method == IPC_MUX_OPEN {
        handle_mock_mux(stream, req.request_id, ctx).await;
        return;
    }
    let payload = if req.method == "health" {
        serde_json::value::to_raw_value(&sample_health(&ctx.core))
            .unwrap_or_else(|_| Box::default())
    } else {
        serde_json::value::to_raw_value(&serde_json::json!({ "ok": true }))
            .unwrap_or_else(|_| Box::default())
    };
    let resp = DaemonRpcResponse {
        protocol_version: ctx.proto,
        request_id: req.request_id,
        payload,
        error: None,
        binary_payload: None,
    };
    write_mock_reply(stream, &resp).await;
}

/// AC1: Simulated semver upgrade where old daemon drains for 3s before unlocking `daemon.lock`;
/// `probe_daemon_health` waits for lock release and the new daemon connects on spawn attempt 1.
#[cfg(unix)]
#[tokio::test]
async fn semver_upgrade_waits_lock_connects_spawn() -> TestResult {
    let dir = tempdir()?;
    let endpoint = format!("{}/upgrade-drain.sock", dir.path().display());
    let old = spawn_mock_daemon(
        &endpoint,
        MockDaemonOpts {
            protocol_version: IPC_PROTOCOL_VERSION,
            core_version: "0.1.0".to_owned(),
            drain_delay: Duration::from_secs(3),
            hold_lock: Some(dir.path().to_path_buf()),
            reject_mux: false,
        },
    )?;

    let started = Instant::now();
    let settled = probe_daemon_health(&endpoint, dir.path()).await?;
    assert!(settled.is_none());
    assert!(
        started.elapsed() >= Duration::from_millis(2_800),
        "must wait for 3s drain + WriterLock release, elapsed {:?}",
        started.elapsed()
    );
    assert_eq!(old.shutdowns.load(Ordering::SeqCst), 1);

    // Spawn the upgraded daemon once: daemon.lock is already free so attempt 1 succeeds.
    let spawns = Arc::new(AtomicUsize::new(0));
    let new_handle = Arc::new(parking_lot::Mutex::new(None));
    let ep_clone = endpoint.clone();
    let dir_clone = dir.path().to_path_buf();
    let spawns_clone = Arc::clone(&spawns);
    let handle_clone = Arc::clone(&new_handle);
    let health = spawn_daemon_with_retry(
        &endpoint,
        dir.path(),
        Duration::from_secs(2),
        Duration::from_millis(500),
        move || -> Result<(), String> {
            spawns_clone.fetch_add(1, Ordering::SeqCst);
            let h = spawn_mock_daemon(
                &ep_clone,
                MockDaemonOpts {
                    protocol_version: IPC_PROTOCOL_VERSION,
                    core_version: CORE_VERSION.to_owned(),
                    drain_delay: Duration::ZERO,
                    hold_lock: Some(dir_clone.clone()),
                    reject_mux: false,
                },
            )
            .map_err(|e| e.to_string())?;
            *handle_clone.lock() = Some(h);
            Ok(())
        },
    )
    .await;
    assert!(health.is_some());
    assert_eq!(spawns.load(Ordering::SeqCst), 1);
    if let Some(h) = new_handle.lock().take() {
        h.abort();
    }
    old.abort();
    Ok(())
}

/// AC2: Simulated `IPC_PROTOCOL_VERSION` bump: `probe_handshake` reads older daemon's version,
/// `probe_daemon_alive` reports alive until shutdown, and `stop_outdated_daemon` waits for lock.
#[cfg(unix)]
#[tokio::test]
async fn protocol_bump_probes_waits_for_lock() -> TestResult {
    let dir = tempdir()?;
    let endpoint = format!("{}/proto-bump.sock", dir.path().display());
    let old_proto = IPC_PROTOCOL_VERSION.saturating_sub(1);
    let old = spawn_mock_daemon(
        &endpoint,
        MockDaemonOpts {
            protocol_version: old_proto,
            core_version: "1.0.0".to_owned(),
            drain_delay: Duration::from_millis(250),
            hold_lock: Some(dir.path().to_path_buf()),
            reject_mux: false,
        },
    )?;

    let hs = probe_handshake(&endpoint).await?;
    assert_eq!(hs.protocol_version, old_proto);
    assert_eq!(hs.core_version, "1.0.0");
    assert!(
        probe_daemon_alive(&endpoint).await,
        "protocol-mismatch reply must count as daemon alive"
    );

    let started = Instant::now();
    let settled = probe_daemon_health(&endpoint, dir.path()).await?;
    assert!(settled.is_none());
    assert!(started.elapsed() >= Duration::from_millis(200));
    assert!(!probe_daemon_alive(&endpoint).await);
    assert!(WriterLock::try_acquire(dir.path())?.is_some());
    old.abort();
    Ok(())
}

/// AC3: Older client connecting to a newer daemon (higher semver or higher protocol) leaves the
/// newer daemon running and returns `daemon_downgrade_blocked`; unparseable versions fail closed.
#[cfg(unix)]
#[tokio::test]
async fn newer_unparseable_daemon_never_stopped() -> TestResult {
    let cases = [
        (IPC_PROTOCOL_VERSION, "99.0.0", DAEMON_DOWNGRADE_BLOCKED),
        (IPC_PROTOCOL_VERSION + 1, "0.1.0", DAEMON_DOWNGRADE_BLOCKED),
        (
            IPC_PROTOCOL_VERSION,
            "not-a-semver",
            DAEMON_VERSION_UNPARSEABLE,
        ),
    ];
    for (idx, (proto, core, expected_detail)) in cases.into_iter().enumerate() {
        let dir = tempdir()?;
        let endpoint = format!("{}/guard-{idx}.sock", dir.path().display());
        let daemon = spawn_mock_daemon(
            &endpoint,
            MockDaemonOpts {
                protocol_version: proto,
                core_version: core.to_owned(),
                drain_delay: Duration::ZERO,
                hold_lock: None,
                reject_mux: false,
            },
        )?;
        let Err(err) = probe_daemon_health(&endpoint, dir.path()).await else {
            daemon.abort();
            return Err(format!("case {idx} should fail closed").into());
        };
        assert_eq!(err.detail_code.as_deref(), Some(expected_detail));
        assert_eq!(daemon.shutdowns.load(Ordering::SeqCst), 0);
        assert!(probe_daemon_alive(&endpoint).await);
        daemon.abort();
    }
    Ok(())
}

/// AC4: Mid-session version mismatch: `RelaunchCoordinator::ensure_daemon_ready` settles the old
/// daemon before spawning and succeeds in one attempt without tripping `relaunch_circuit_open`.
#[cfg(unix)]
#[tokio::test]
async fn relaunch_settles_old_daemon_before_spawn() -> TestResult {
    let dir = tempdir()?;
    let endpoint = format!("{}/mid-session.sock", dir.path().display());
    let old = spawn_mock_daemon(
        &endpoint,
        MockDaemonOpts {
            protocol_version: IPC_PROTOCOL_VERSION,
            core_version: "0.1.0".to_owned(),
            drain_delay: Duration::from_millis(150),
            hold_lock: Some(dir.path().to_path_buf()),
            reject_mux: false,
        },
    )?;

    let coordinator = RelaunchCoordinator::default();
    let spawns = Arc::new(AtomicUsize::new(0));
    let lock_was_free = Arc::new(AtomicBool::new(false));
    let new_handle = Arc::new(parking_lot::Mutex::new(None));
    let ep_c = endpoint.clone();
    let dir_c = dir.path().to_path_buf();
    let spawns_c = Arc::clone(&spawns);
    let free_c = Arc::clone(&lock_was_free);
    let handle_c = Arc::clone(&new_handle);
    let relaunch: crate::DaemonRelauncher = Arc::new(move || {
        spawns_c.fetch_add(1, Ordering::SeqCst);
        let free = WriterLock::try_acquire(&dir_c)?.is_some();
        free_c.store(free, Ordering::SeqCst);
        let h = spawn_mock_daemon(
            &ep_c,
            MockDaemonOpts {
                protocol_version: IPC_PROTOCOL_VERSION,
                core_version: CORE_VERSION.to_owned(),
                drain_delay: Duration::ZERO,
                hold_lock: Some(dir_c.clone()),
                reject_mux: false,
            },
        )
        .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "spawn"))?;
        *handle_c.lock() = Some(h);
        Ok(())
    });

    let ready = coordinator
        .ensure_daemon_ready(&endpoint, Some(dir.path()), Some(&relaunch))
        .await?;
    assert!(ready);
    assert_eq!(old.shutdowns.load(Ordering::SeqCst), 1);
    assert_eq!(spawns.load(Ordering::SeqCst), 1);
    assert!(lock_was_free.load(Ordering::SeqCst));
    if let Some(h) = new_handle.lock().take() {
        h.abort();
    }
    old.abort();
    Ok(())
}

/// AC5: After `IpcMuxPool` falls back to `SingleShot` on `unknown_rpc_method` and the daemon
/// upgrades, the next pool connection clears `mux_unsupported` and upgrades to `Mux`.
#[cfg(unix)]
#[tokio::test]
async fn mux_pool_resets_unsupported_after_relaunch() -> TestResult {
    let dir = tempdir()?;
    let endpoint = format!("{}/mux-upgrade.sock", dir.path().display());
    let old = spawn_mock_daemon(
        &endpoint,
        MockDaemonOpts {
            protocol_version: IPC_PROTOCOL_VERSION,
            core_version: "0.1.0".to_owned(),
            drain_delay: Duration::ZERO,
            hold_lock: None,
            reject_mux: true,
        },
    )?;

    let pool = IpcMuxPool::new(endpoint.clone());
    let coordinator = RelaunchCoordinator::default();
    let req1 = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 1,
        method: "list_threads".to_owned(),
        params: Box::default(),
        binary_body: None,
    };
    let resp1 = pool
        .call(req1, Duration::from_secs(2), &coordinator, None, None)
        .await
        .map_err(|e| format!("call 1 failed: {e:?}"))?;
    assert!(resp1.error.is_none());

    // Stop the legacy daemon and relaunch a mux-capable daemon via RelaunchCoordinator.
    old.abort();
    let new_handle = Arc::new(parking_lot::Mutex::new(None));
    let mux_opens_slot = Arc::new(parking_lot::Mutex::new(None));
    let ep_c = endpoint.clone();
    let handle_c = Arc::clone(&new_handle);
    let mux_c = Arc::clone(&mux_opens_slot);
    let relaunch: crate::DaemonRelauncher = Arc::new(move || {
        let h = spawn_mock_daemon(
            &ep_c,
            MockDaemonOpts {
                protocol_version: IPC_PROTOCOL_VERSION,
                core_version: CORE_VERSION.to_owned(),
                drain_delay: Duration::ZERO,
                hold_lock: None,
                reject_mux: false,
            },
        )
        .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "spawn"))?;
        *mux_c.lock() = Some(Arc::clone(&h.mux_opens));
        *handle_c.lock() = Some(h);
        Ok(())
    });

    for id in [2_u64, 3_u64] {
        let req = DaemonRpcRequest {
            protocol_version: IPC_PROTOCOL_VERSION,
            request_id: id,
            method: "list_threads".to_owned(),
            params: Box::default(),
            binary_body: None,
        };
        let resp = pool
            .call(
                req,
                Duration::from_secs(2),
                &coordinator,
                None,
                Some(&relaunch),
            )
            .await
            .map_err(|e| format!("call {id} failed: {e:?}"))?;
        assert!(resp.error.is_none());
    }
    let mux_opens = mux_opens_slot
        .lock()
        .as_ref()
        .map_or(0, |c| c.load(Ordering::SeqCst));
    assert_eq!(
        mux_opens, 1,
        "upgraded daemon must re-negotiate IPC_MUX_OPEN once and reuse mux"
    );
    pool.close_now();
    if let Some(h) = new_handle.lock().take() {
        h.abort();
    }
    Ok(())
}

/// Req 6: `spawn_daemon_with_retry` performs one bounded retry when attempt 1 loses a brief
/// `daemon.lock` contention race and the lock clears immediately afterward.
#[cfg(unix)]
#[tokio::test]
async fn spawn_daemon_retry_recovers_lock_race() -> TestResult {
    let dir = tempdir()?;
    let endpoint = format!("{}/retry-race.sock", dir.path().display());
    let spawns = Arc::new(AtomicUsize::new(0));
    let new_handle = Arc::new(parking_lot::Mutex::new(None));
    let ep_c = endpoint.clone();
    let dir_c = dir.path().to_path_buf();
    let spawns_c = Arc::clone(&spawns);
    let handle_c = Arc::clone(&new_handle);

    let health = spawn_daemon_with_retry(
        &endpoint,
        dir.path(),
        Duration::from_millis(80),
        Duration::from_millis(200),
        move || -> Result<(), String> {
            let n = spawns_c.fetch_add(1, Ordering::SeqCst);
            if n == 0 {
                // Simulate first spawned daemon exiting early due to brief lock contention.
                return Ok(());
            }
            let h = spawn_mock_daemon(
                &ep_c,
                MockDaemonOpts {
                    protocol_version: IPC_PROTOCOL_VERSION,
                    core_version: CORE_VERSION.to_owned(),
                    drain_delay: Duration::ZERO,
                    hold_lock: Some(dir_c.clone()),
                    reject_mux: false,
                },
            )
            .map_err(|e| e.to_string())?;
            *handle_c.lock() = Some(h);
            Ok(())
        },
    )
    .await;
    assert!(health.is_some());
    assert_eq!(spawns.load(Ordering::SeqCst), 2);
    if let Some(h) = new_handle.lock().take() {
        h.abort();
    }
    Ok(())
}

/// When the Unix IPC socket path is already occupied by a non-socket file, `spawn_daemon_with_retry`
/// must return `None` immediately without spawning or waiting through `start_wait`.
#[cfg(unix)]
#[tokio::test]
async fn spawn_retry_skips_blocked_unix_socket() -> TestResult {
    use std::io::Write as _;

    let dir = tempdir()?;
    let blocking_path = dir.path().join("d.sock");
    let mut blocker = std::fs::File::create(&blocking_path)?;
    blocker.write_all(b"not-a-socket")?;
    drop(blocker);

    let endpoint = blocking_path.to_string_lossy().into_owned();
    let spawns = Arc::new(AtomicUsize::new(0));
    let spawns_c = Arc::clone(&spawns);
    let start_wait = Duration::from_secs(5);
    let started = Instant::now();

    let health = spawn_daemon_with_retry(
        &endpoint,
        dir.path(),
        start_wait,
        Duration::from_secs(1),
        move || -> Result<(), String> {
            spawns_c.fetch_add(1, Ordering::SeqCst);
            Ok(())
        },
    )
    .await;

    let elapsed = started.elapsed();
    assert!(health.is_none());
    assert_eq!(
        spawns.load(Ordering::SeqCst),
        0,
        "must not spawn daemon when socket path is blocked by a non-socket file"
    );
    assert!(
        elapsed < Duration::from_secs(1),
        "blocked socket path must fail fast well under start_wait ({start_wait:?}), took {elapsed:?}"
    );
    assert_eq!(
        bistre_protocol::read_bounded_bytes(&blocking_path, 16 * 1024 * 1024)?,
        b"not-a-socket"
    );
    Ok(())
}

/// `probe_handshake` uses `daemon_version_probe` exclusively and fails closed when a peer rejects
/// `daemon_version_probe` with `unknown_rpc_method` instead of falling back to legacy `"health"`.
#[cfg(unix)]
#[tokio::test]
async fn probe_handshake_does_not_fallback_to_legacy_health() -> TestResult {
    let dir = tempdir()?;
    let endpoint = format!("{}/no-legacy-health.sock", dir.path().display());
    prepare_unix_socket_dir(&endpoint)?;
    let listener = tokio::net::UnixListener::bind(&endpoint)?;
    let health_calls = Arc::new(AtomicUsize::new(0));
    let health_calls_c = Arc::clone(&health_calls);
    let server = crate::task_spawn::spawn_erased(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let Ok(req) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
                continue;
            };
            let resp = if req.method == "health" {
                health_calls_c.fetch_add(1, Ordering::SeqCst);
                DaemonRpcResponse {
                    protocol_version: IPC_PROTOCOL_VERSION,
                    request_id: req.request_id,
                    payload: serde_json::value::to_raw_value(&sample_health(CORE_VERSION))
                        .unwrap_or_else(|_| Box::default()),
                    error: None,
                    binary_payload: None,
                }
            } else {
                DaemonRpcResponse {
                    protocol_version: IPC_PROTOCOL_VERSION,
                    request_id: req.request_id,
                    payload: Box::default(),
                    error: Some(BistreError::with_detail(
                        DiagnosticKey::InvalidInput,
                        "unknown_rpc_method",
                    )),
                    binary_payload: None,
                }
            };
            write_mock_reply(&mut stream, &resp).await;
        }
    });

    let err = probe_handshake(&endpoint)
        .await
        .err()
        .ok_or("expected unknown_rpc_method error without legacy health fallback")?;
    assert_eq!(err.detail_code.as_deref(), Some("unknown_rpc_method"));
    assert_eq!(health_calls.load(Ordering::SeqCst), 0);
    server.abort();
    Ok(())
}
