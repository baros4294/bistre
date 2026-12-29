use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use bistre_protocol::{
    AppHealthSnapshot, BistreError, DaemonEventFrame, DaemonRpcRequest, DaemonRpcResponse,
    DiagnosticKey, EngineEvent, IPC_PROTOCOL_VERSION,
};
use tempfile::tempdir;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::{Notify, broadcast, watch};

use super::{
    FollowConfig, MAX_RELAUNCHES, RelaunchCoordinator, SupervisorTimings, follow_events,
    subscribe_events,
};
use crate::DaemonRelauncher;
use crate::client::{DAEMON_VERSION_PROBE, read_ipc_frame, write_ipc_frame};
use crate::{CORE_VERSION, SUBSCRIBE_EVENTS};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn fast_test_timings() -> SupervisorTimings {
    SupervisorTimings {
        fast_delays: vec![Duration::from_millis(5), Duration::from_millis(5)],
        slow_initial: Duration::from_millis(15),
        slow_max: Duration::from_millis(60),
    }
}

#[cfg(unix)]
fn unique_endpoint(dir: &std::path::Path, tag: &str) -> String {
    format!("{}/{tag}.sock", dir.display())
}

#[cfg(windows)]
fn unique_endpoint(_dir: &std::path::Path, tag: &str) -> String {
    let id = uuid::Uuid::now_v7().simple();
    format!(r"\\.\pipe\bistre-relaunch-{tag}-{id}")
}

#[cfg(unix)]
fn remove_socket_if_present(endpoint: &str) -> std::io::Result<()> {
    match std::fs::remove_file(endpoint) {
        Ok(()) => Ok(()),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(err) => Err(err),
    }
}

struct MockDaemonHandle {
    stop_tx: watch::Sender<bool>,
    task: tokio::task::JoinHandle<()>,
    #[cfg(unix)]
    endpoint: String,
}

impl MockDaemonHandle {
    async fn stop(self) -> std::io::Result<()> {
        self.stop_tx.send_replace(true);
        if self.task.await.is_err() {
            tracing::debug!("mock daemon task ended with join error");
        }
        #[cfg(unix)]
        remove_socket_if_present(&self.endpoint)?;
        Ok(())
    }
}

async fn handle_mock_connection<S>(
    mut stream: S,
    observed_cursors: Arc<parking_lot::Mutex<Vec<Option<u64>>>>,
    sub_count: Arc<AtomicUsize>,
    drop_first_sub: bool,
) where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let Ok(req) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
        return;
    };
    if req.method == DAEMON_VERSION_PROBE {
        let snap = AppHealthSnapshot {
            core_version: CORE_VERSION.to_owned(),
            schema_version: 1,
            wal_mode_active: true,
            thread_count: 0,
            node_count: 0,
            active_runs: 0,
            status_key: DiagnosticKey::Ok,
            vault_state: bistre_protocol::VaultState::Unlocked,
            vault_detail: None,
        };
        let Ok(payload) = serde_json::value::to_raw_value(&serde_json::json!({
            "protocol_version": IPC_PROTOCOL_VERSION,
            "core_version": CORE_VERSION,
            "health": snap,
        })) else {
            return;
        };
        let resp = DaemonRpcResponse::ok_json(req.request_id, payload);
        if let Err(err) = write_ipc_frame(&mut stream, &resp).await {
            tracing::debug!(diagnostic = %err, "mock version probe write failed");
        }
        return;
    }
    if req.method == SUBSCRIBE_EVENTS {
        let after: Option<u64> =
            match bistre_protocol::EventStreamCursor::decode_subscribe_params(&req.params) {
                Ok(Some(cursor)) => Some(cursor.cursor),
                Ok(None) | Err(_) => None,
            };
        observed_cursors.lock().push(after);
        let idx = sub_count.fetch_add(1, Ordering::SeqCst);
        let cursor = if idx == 0 { 7 } else { 8 };
        let frame = DaemonEventFrame {
            protocol_version: IPC_PROTOCOL_VERSION,
            daemon_epoch: 1,
            cursor,
            event: Some(EngineEvent::DraftSaved {
                thread_id: format!("t-{idx}"),
                updated_at_ms: i64::try_from(cursor).unwrap_or(0),
            }),
        };
        if let Err(err) = write_ipc_frame(&mut stream, &frame).await {
            tracing::debug!(diagnostic = %err, "mock event write failed");
            return;
        }
        if idx == 0 && drop_first_sub {
            return;
        }
        std::future::pending::<()>().await;
    }
}

fn serve_mock_daemon(
    endpoint: &str,
    observed_cursors: Arc<parking_lot::Mutex<Vec<Option<u64>>>>,
    drop_first_sub: bool,
) -> Result<MockDaemonHandle, Box<dyn std::error::Error>> {
    let sub_count = Arc::new(AtomicUsize::new(0));
    let (stop_tx, mut stop_rx) = watch::channel(false);
    #[cfg(unix)]
    {
        crate::client::prepare_unix_socket_dir(endpoint)?;
        remove_socket_if_present(endpoint)?;
        let listener = tokio::net::UnixListener::bind(endpoint)?;
        let ep = endpoint.to_owned();
        let task = crate::task_spawn::spawn_erased(async move {
            let mut conns = Vec::new();
            loop {
                let accepted = tokio::select! {
                    biased;
                    _ = stop_rx.wait_for(|v| *v) => break,
                    res = listener.accept() => res,
                };
                let Ok((stream, _)) = accepted else {
                    break;
                };
                let cursors = Arc::clone(&observed_cursors);
                let subs = Arc::clone(&sub_count);
                conns.push(crate::task_spawn::spawn_erased(handle_mock_connection(
                    stream,
                    cursors,
                    subs,
                    drop_first_sub,
                )));
            }
            drop(listener);
            for handle in conns {
                handle.abort();
                drop(handle.await);
            }
        });
        Ok(MockDaemonHandle {
            stop_tx,
            task,
            endpoint: ep,
        })
    }
    #[cfg(windows)]
    {
        use tokio::net::windows::named_pipe::ServerOptions;
        let ep = endpoint.to_owned();
        let mut opts = ServerOptions::new();
        opts.first_pipe_instance(true).reject_remote_clients(true);
        let mut server = opts.create(&ep)?;
        opts.first_pipe_instance(false);
        let task = crate::task_spawn::spawn_erased(async move {
            let mut conns = Vec::new();
            loop {
                let connected = tokio::select! {
                    biased;
                    _ = stop_rx.wait_for(|v| *v) => break,
                    res = server.connect() => res,
                };
                if connected.is_err() {
                    break;
                }
                let Ok(next) = opts.create(&ep) else {
                    break;
                };
                let conn = std::mem::replace(&mut server, next);
                let cursors = Arc::clone(&observed_cursors);
                let subs = Arc::clone(&sub_count);
                conns.push(crate::task_spawn::spawn_erased(handle_mock_connection(
                    conn,
                    cursors,
                    subs,
                    drop_first_sub,
                )));
            }
            drop(server);
            for handle in conns {
                handle.abort();
                drop(handle.await);
            }
        });
        Ok(MockDaemonHandle { stop_tx, task })
    }
}

#[tokio::test]
async fn relaunch_reset_budget_clears_open_circuit() -> TestResult {
    let dir = tempdir()?;
    let endpoint = format!("{}/missing.sock", dir.path().display());
    let coordinator = RelaunchCoordinator::default();
    let launches = Arc::new(AtomicUsize::new(0));
    let launches_clone = Arc::clone(&launches);
    let relaunch: DaemonRelauncher = Arc::new(move || {
        launches_clone.fetch_add(1, Ordering::SeqCst);
        Err(BistreError::with_detail(
            DiagnosticKey::DaemonUnavailable,
            "spawn_failed",
        ))
    });

    for _ in 0..MAX_RELAUNCHES {
        let Err(err) = coordinator
            .ensure_daemon_ready(&endpoint, None, Some(&relaunch))
            .await
        else {
            return Err("relaunch failure should propagate".into());
        };
        assert_eq!(err.detail_code.as_deref(), Some("spawn_failed"));
    }
    let Err(tripped) = coordinator
        .ensure_daemon_ready(&endpoint, None, Some(&relaunch))
        .await
    else {
        return Err("circuit breaker should open after MAX_RELAUNCHES".into());
    };
    assert_eq!(
        tripped.detail_code.as_deref(),
        Some("relaunch_circuit_open")
    );
    assert_eq!(launches.load(Ordering::SeqCst), MAX_RELAUNCHES);

    coordinator.reset_budget();
    let Err(after_reset) = coordinator
        .ensure_daemon_ready(&endpoint, None, Some(&relaunch))
        .await
    else {
        return Err("budget reset should allow relaunch attempt again".into());
    };
    assert_eq!(after_reset.detail_code.as_deref(), Some("spawn_failed"));
    assert_eq!(launches.load(Ordering::SeqCst), MAX_RELAUNCHES + 1);
    Ok(())
}

#[tokio::test]
async fn supervisor_restores_cursor_replay_slow_backoff() -> TestResult {
    let dir = tempdir()?;
    let endpoint = unique_endpoint(dir.path(), "slow-probe");
    let cursors = Arc::new(parking_lot::Mutex::new(Vec::new()));
    let server = serve_mock_daemon(&endpoint, Arc::clone(&cursors), true)?;
    let first = subscribe_events(&endpoint, None).await?;

    let (tx, mut rx) = broadcast::channel(32);
    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let follower = crate::task_spawn::spawn_erased(follow_events(
        first,
        FollowConfig {
            endpoint: endpoint.clone(),
            data_dir: None,
            tx,
            sequenced_tx: None,
            relaunch: None,
            coordinator: Arc::new(RelaunchCoordinator::default()),
            on_failover: None,
            shutdown_rx,
            reconnect_wake: None,
            timings: fast_test_timings(),
        },
    ));

    // Receive initial event from cursor 7, then take daemon offline so fast reconnect exhausts.
    let initial = tokio::time::timeout(Duration::from_secs(2), rx.recv()).await??;
    assert!(matches!(initial, EngineEvent::DraftSaved { .. }));
    server.stop().await?;

    let disconnected = tokio::time::timeout(Duration::from_secs(2), rx.recv()).await??;
    assert_eq!(
        disconnected,
        EngineEvent::DiagnosticRaised {
            key: DiagnosticKey::DaemonDisconnected,
            detail_code: Some("daemon_lost".to_owned()),
        }
    );

    // Restart daemon while supervisor is in slow capped backoff probing.
    let server2 = serve_mock_daemon(&endpoint, Arc::clone(&cursors), false)?;
    let restored = tokio::time::timeout(Duration::from_secs(2), rx.recv()).await??;
    assert_eq!(restored, EngineEvent::EventStreamRestored);

    let replayed = tokio::time::timeout(Duration::from_secs(2), rx.recv()).await??;
    assert!(matches!(replayed, EngineEvent::DraftSaved { .. }));
    assert_eq!(*cursors.lock(), vec![None, Some(7)]);

    shutdown_tx.send(true)?;
    tokio::time::timeout(Duration::from_secs(1), follower).await??;
    server2.stop().await?;
    Ok(())
}

#[tokio::test]
async fn supervisor_manual_wake_interrupts_slow_backoff() -> TestResult {
    let dir = tempdir()?;
    let endpoint = unique_endpoint(dir.path(), "manual-wake");
    let cursors = Arc::new(parking_lot::Mutex::new(Vec::new()));
    let server = serve_mock_daemon(&endpoint, Arc::clone(&cursors), true)?;
    let first = subscribe_events(&endpoint, None).await?;

    let (tx, mut rx) = broadcast::channel(32);
    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let wake = Arc::new(Notify::new());
    let follower = crate::task_spawn::spawn_erased(follow_events(
        first,
        FollowConfig {
            endpoint: endpoint.clone(),
            data_dir: None,
            tx,
            sequenced_tx: None,
            relaunch: None,
            coordinator: Arc::new(RelaunchCoordinator::default()),
            on_failover: None,
            shutdown_rx,
            reconnect_wake: Some(Arc::clone(&wake)),
            timings: SupervisorTimings {
                fast_delays: vec![Duration::from_millis(5)],
                slow_initial: Duration::from_secs(30),
                slow_max: Duration::from_secs(30),
            },
        },
    ));

    let initial = tokio::time::timeout(Duration::from_secs(2), rx.recv()).await??;
    assert!(matches!(initial, EngineEvent::DraftSaved { .. }));
    server.stop().await?;

    let disconnected = tokio::time::timeout(Duration::from_secs(2), rx.recv()).await??;
    assert!(matches!(
        disconnected,
        EngineEvent::DiagnosticRaised {
            key: DiagnosticKey::DaemonDisconnected,
            ..
        }
    ));

    // Bring daemon back and wake immediately instead of waiting 30s.
    let started = Instant::now();
    let server2 = serve_mock_daemon(&endpoint, Arc::clone(&cursors), false)?;
    wake.notify_one();
    let restored = tokio::time::timeout(Duration::from_secs(2), rx.recv()).await??;
    assert_eq!(restored, EngineEvent::EventStreamRestored);
    assert!(started.elapsed() < Duration::from_secs(2));

    shutdown_tx.send(true)?;
    tokio::time::timeout(Duration::from_secs(1), follower).await??;
    server2.stop().await?;
    Ok(())
}

#[cfg(unix)]
async fn serve_unknown_sequenced_frames(listener: tokio::net::UnixListener) {
    let Ok((mut stream, _)) = listener.accept().await else {
        return;
    };
    let Ok(req) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
        return;
    };
    if req.method != SUBSCRIBE_EVENTS {
        return;
    }
    // Send an unknown future binary event opcode (0x42) followed by a cold JSON-fallback event
    // and a hot binary ThinkingDelta event.
    let mut unknown_frame = Vec::new();
    unknown_frame.push(0x42);
    unknown_frame.extend_from_slice(&IPC_PROTOCOL_VERSION.to_le_bytes());
    unknown_frame.extend_from_slice(&42_u64.to_le_bytes());
    unknown_frame.extend_from_slice(&10_u64.to_le_bytes());
    unknown_frame.extend_from_slice(b"future_payload");
    if crate::framing::write_raw_ipc_frame(&mut stream, &unknown_frame)
        .await
        .is_err()
    {
        return;
    }
    let frames = [
        DaemonEventFrame {
            protocol_version: IPC_PROTOCOL_VERSION,
            daemon_epoch: 42,
            cursor: 11,
            event: Some(EngineEvent::SubagentMailboxUpdated {
                thread_id: "t1".to_owned(),
                sub_run_id: "sub-1".to_owned(),
                seq: 3,
                sender: "parent".to_owned(),
                delivery_mode: "queued".to_owned(),
                consumed: false,
            }),
        },
        DaemonEventFrame {
            protocol_version: IPC_PROTOCOL_VERSION,
            daemon_epoch: 42,
            cursor: 11,
            event: Some(EngineEvent::ThinkingDelta {
                thread_id: "t1".to_owned(),
                node_id: "n1".to_owned(),
                delta: "step".to_owned(),
            }),
        },
    ];
    for frame in frames {
        if write_ipc_frame(&mut stream, &frame).await.is_err() {
            return;
        }
    }
    std::future::pending::<()>().await;
}

#[cfg(unix)]
#[tokio::test]
async fn forward_frames_survives_unknown_event() -> TestResult {
    let dir = tempdir()?;
    let endpoint = unique_endpoint(dir.path(), "unknown-event-envelope");
    let listener = tokio::net::UnixListener::bind(&endpoint)?;
    let server = crate::task_spawn::spawn_erased(serve_unknown_sequenced_frames(listener));

    let first = subscribe_events(&endpoint, None).await?;
    let (tx, mut rx) = broadcast::channel(16);
    let (sequenced_tx, mut seq_rx) = broadcast::channel(16);
    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let follower = crate::task_spawn::spawn_erased(follow_events(
        first,
        FollowConfig {
            endpoint: endpoint.clone(),
            data_dir: None,
            tx,
            sequenced_tx: Some(sequenced_tx),
            relaunch: None,
            coordinator: Arc::new(RelaunchCoordinator::default()),
            on_failover: None,
            shutdown_rx,
            reconnect_wake: None,
            timings: fast_test_timings(),
        },
    ));

    let first_seq = tokio::time::timeout(Duration::from_secs(2), seq_rx.recv()).await??;
    assert_eq!(first_seq.daemon_epoch, Some(42));
    assert_eq!(first_seq.event_seq, Some(11));
    assert!(matches!(
        first_seq.event,
        EngineEvent::SubagentMailboxUpdated { seq: 3, .. }
    ));

    let second_seq = tokio::time::timeout(Duration::from_secs(2), seq_rx.recv()).await??;
    assert_eq!(second_seq.daemon_epoch, Some(42));
    assert_eq!(second_seq.event_seq, None);
    assert!(matches!(
        second_seq.event,
        EngineEvent::ThinkingDelta { .. }
    ));

    let plain = tokio::time::timeout(Duration::from_secs(2), rx.recv()).await??;
    assert!(matches!(plain, EngineEvent::SubagentMailboxUpdated { .. }));

    shutdown_tx.send(true)?;
    tokio::time::timeout(Duration::from_secs(1), follower).await??;
    server.abort();
    Ok(())
}

#[cfg(unix)]
fn mock_draft_frame(daemon_epoch: u64, cursor: u64, thread_id: &str, ts: i64) -> DaemonEventFrame {
    DaemonEventFrame::from_cursor(
        bistre_protocol::EventStreamCursor::new(daemon_epoch, cursor),
        Some(EngineEvent::DraftSaved {
            thread_id: thread_id.to_owned(),
            updated_at_ms: ts,
        }),
    )
}

#[cfg(unix)]
async fn serve_epoch_swap_frames(
    listener: tokio::net::UnixListener,
    observed: Arc<parking_lot::Mutex<Vec<Option<bistre_protocol::EventStreamCursor>>>>,
) {
    let mut sub_idx = 0_usize;
    while let Ok((mut stream, _)) = listener.accept().await {
        let Ok(req) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
            continue;
        };
        if req.method == DAEMON_VERSION_PROBE {
            let snap = AppHealthSnapshot {
                core_version: CORE_VERSION.to_owned(),
                schema_version: 1,
                wal_mode_active: true,
                thread_count: 0,
                node_count: 0,
                active_runs: 0,
                status_key: DiagnosticKey::Ok,
                vault_state: bistre_protocol::VaultState::Unlocked,
                vault_detail: None,
            };
            let Ok(payload) = serde_json::value::to_raw_value(&serde_json::json!({
                "protocol_version": IPC_PROTOCOL_VERSION,
                "core_version": CORE_VERSION,
                "health": snap,
            })) else {
                continue;
            };
            let resp = DaemonRpcResponse::ok_json(req.request_id, payload);
            if write_ipc_frame(&mut stream, &resp).await.is_err() {
                tracing::debug!("epoch swap mock version probe write failed");
            }
            continue;
        }
        if req.method != SUBSCRIBE_EVENTS {
            continue;
        }
        if let Ok(parsed) = bistre_protocol::EventStreamCursor::decode_subscribe_params(&req.params)
        {
            observed.lock().push(parsed);
        }
        let frames = if sub_idx == 0 {
            vec![
                mock_draft_frame(10, 10, "old", 1),
                mock_draft_frame(11, 1, "new", 2),
            ]
        } else {
            vec![mock_draft_frame(11, 2, "after", 3)]
        };
        sub_idx += 1;
        for frame in frames {
            if write_ipc_frame(&mut stream, &frame).await.is_err() {
                break;
            }
        }
        if sub_idx > 1 {
            std::future::pending::<()>().await;
        }
    }
}

#[cfg(unix)]
#[tokio::test]
async fn forward_frames_resets_on_epoch() -> TestResult {
    let dir = tempdir()?;
    let endpoint = unique_endpoint(dir.path(), "epoch-swap");
    let listener = tokio::net::UnixListener::bind(&endpoint)?;
    let observed = Arc::new(parking_lot::Mutex::new(Vec::new()));
    let server =
        crate::task_spawn::spawn_erased(serve_epoch_swap_frames(listener, Arc::clone(&observed)));

    let first = subscribe_events(&endpoint, None).await?;
    let (tx, _rx) = broadcast::channel(16);
    let (seq_tx, mut seq_rx) = broadcast::channel(16);
    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let follower = crate::task_spawn::spawn_erased(follow_events(
        first,
        FollowConfig {
            endpoint: endpoint.clone(),
            data_dir: None,
            tx,
            sequenced_tx: Some(seq_tx),
            relaunch: None,
            coordinator: Arc::new(RelaunchCoordinator::default()),
            on_failover: None,
            shutdown_rx,
            reconnect_wake: None,
            timings: fast_test_timings(),
        },
    ));

    let mut received = Vec::new();
    for _ in 0..4 {
        let ev = tokio::time::timeout(Duration::from_secs(2), seq_rx.recv()).await??;
        if let EngineEvent::DraftSaved { thread_id, .. } = ev.event {
            received.push((thread_id, ev.daemon_epoch, ev.event_seq));
        }
    }
    assert_eq!(
        received,
        vec![
            ("old".to_owned(), Some(10), Some(10)),
            ("new".to_owned(), Some(11), Some(1)),
            ("after".to_owned(), Some(11), Some(2)),
        ]
    );
    assert_eq!(
        observed.lock().as_slice(),
        &[None, Some(bistre_protocol::EventStreamCursor::new(11, 1)),]
    );

    shutdown_tx.send(true)?;
    tokio::time::timeout(Duration::from_secs(1), follower).await??;
    server.abort();
    Ok(())
}

#[test]
fn emit_both_delivers_sequenced_when_plain_has_no_receivers() -> TestResult {
    let tx = broadcast::Sender::<EngineEvent>::new(4);
    let (seq_tx, mut seq_rx) = broadcast::channel(4);
    assert_eq!(tx.receiver_count(), 0);
    assert_eq!(seq_tx.receiver_count(), 1);

    super::emit_both(
        &tx,
        Some(&seq_tx),
        Some(7),
        Some(42),
        EngineEvent::DraftSaved {
            thread_id: "t-seq".to_owned(),
            updated_at_ms: 123,
        },
    );
    let got = seq_rx.try_recv()?;
    assert_eq!(got.daemon_epoch, Some(7));
    assert_eq!(got.event_seq, Some(42));
    assert!(matches!(
        got.event,
        EngineEvent::DraftSaved { ref thread_id, .. } if thread_id == "t-seq"
    ));
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn ensure_daemon_ready_coalesces_concurrent_callers_across_relaunch_rounds() -> TestResult {
    let dir = tempdir()?;
    let endpoint = unique_endpoint(dir.path(), "coalesce-rounds");
    let coordinator = Arc::new(RelaunchCoordinator::default());
    let launches = Arc::new(AtomicUsize::new(0));
    let active_server: Arc<parking_lot::Mutex<Option<MockDaemonHandle>>> =
        Arc::new(parking_lot::Mutex::new(None));
    let cursors = Arc::new(parking_lot::Mutex::new(Vec::new()));

    let relaunch: DaemonRelauncher = {
        let ep = endpoint.clone();
        let launches = Arc::clone(&launches);
        let slot = Arc::clone(&active_server);
        let cursors = Arc::clone(&cursors);
        Arc::new(move || {
            launches.fetch_add(1, Ordering::SeqCst);
            let handle = serve_mock_daemon(&ep, Arc::clone(&cursors), false)
                .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable))?;
            *slot.lock() = Some(handle);
            Ok(())
        })
    };

    for round in 1..=MAX_RELAUNCHES {
        let barrier = Arc::new(tokio::sync::Barrier::new(8));
        let mut tasks = Vec::new();
        for _ in 0..8 {
            let coord = Arc::clone(&coordinator);
            let ep = endpoint.clone();
            let relaunch_cb = Arc::clone(&relaunch);
            let gate = Arc::clone(&barrier);
            tasks.push(crate::task_spawn::spawn_erased_value(async move {
                gate.wait().await;
                coord
                    .ensure_daemon_ready(&ep, None, Some(&relaunch_cb))
                    .await
            }));
        }
        for task in tasks {
            let ready = task.await??;
            assert!(ready, "every concurrent caller must observe ready daemon");
        }
        assert_eq!(
            launches.load(Ordering::SeqCst),
            round,
            "concurrent callers must coalesce onto one launch per round"
        );
        assert!(
            coordinator.daemon_generation() >= u64::try_from(round)?,
            "daemon_generation must advance monotonically on each relaunch round"
        );
        let server = active_server.lock().take();
        if let Some(handle) = server {
            handle.stop().await?;
        }
    }
    Ok(())
}

#[test]
fn supervisor_timings_clamps_zero_and_inverted_slow_bounds() {
    let timings = SupervisorTimings {
        fast_delays: Vec::new(),
        slow_initial: Duration::ZERO,
        slow_max: Duration::ZERO,
    };
    let (initial, max) = timings.clamped_slow_bounds();
    assert!(initial >= Duration::from_millis(1));
    assert!(max >= initial);

    let inverted = SupervisorTimings {
        fast_delays: Vec::new(),
        slow_initial: Duration::from_secs(5),
        slow_max: Duration::from_secs(1),
    };
    let (inv_initial, inv_max) = inverted.clamped_slow_bounds();
    assert_eq!(inv_initial, Duration::from_secs(5));
    assert_eq!(inv_max, Duration::from_secs(5));
}

#[tokio::test]
async fn coordinator_is_circuit_open_tracks_budget_and_reset() -> TestResult {
    let dir = tempdir()?;
    let endpoint = format!("{}/circuit-check.sock", dir.path().display());
    let coordinator = RelaunchCoordinator::default();
    let relaunch: DaemonRelauncher = Arc::new(|| {
        Err(BistreError::with_detail(
            DiagnosticKey::DaemonUnavailable,
            "spawn_failed",
        ))
    });
    assert!(!coordinator.is_circuit_open());
    for _ in 0..MAX_RELAUNCHES {
        let res = coordinator
            .ensure_daemon_ready(&endpoint, None, Some(&relaunch))
            .await;
        assert!(res.is_err());
    }
    assert!(coordinator.is_circuit_open());
    coordinator.reset_budget();
    assert!(!coordinator.is_circuit_open());
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn forward_frames_fails_closed_on_protocol_version_mismatch() -> TestResult {
    let dir = tempdir()?;
    let endpoint = unique_endpoint(dir.path(), "proto-mismatch-frame");
    let listener = tokio::net::UnixListener::bind(&endpoint)?;
    let server = crate::task_spawn::spawn_erased(async move {
        let Ok((mut stream, _)) = listener.accept().await else {
            return;
        };
        let Ok(req) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
            return;
        };
        if req.method != SUBSCRIBE_EVENTS {
            return;
        }
        let bad_frame = DaemonEventFrame {
            protocol_version: IPC_PROTOCOL_VERSION + 1,
            daemon_epoch: 1,
            cursor: 1,
            event: Some(EngineEvent::DraftSaved {
                thread_id: "bad".to_owned(),
                updated_at_ms: 1,
            }),
        };
        drop(write_ipc_frame(&mut stream, &bad_frame).await);
    });

    let first = subscribe_events(&endpoint, None).await?;
    let (tx, mut rx) = broadcast::channel(8);
    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let follower = crate::task_spawn::spawn_erased(follow_events(
        first,
        FollowConfig {
            endpoint: endpoint.clone(),
            data_dir: None,
            tx,
            sequenced_tx: None,
            relaunch: None,
            coordinator: Arc::new(RelaunchCoordinator::default()),
            on_failover: None,
            shutdown_rx,
            reconnect_wake: None,
            timings: fast_test_timings(),
        },
    ));

    let disconnected = tokio::time::timeout(Duration::from_secs(2), rx.recv()).await??;
    assert_eq!(
        disconnected,
        EngineEvent::DiagnosticRaised {
            key: DiagnosticKey::DaemonDisconnected,
            detail_code: Some("daemon_lost".to_owned()),
        }
    );
    shutdown_tx.send(true)?;
    tokio::time::timeout(Duration::from_secs(1), follower).await??;
    server.abort();
    Ok(())
}
