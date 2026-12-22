use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
#[cfg(unix)]
use std::time::{Duration, Instant};

#[cfg(unix)]
use bistre_protocol::{
    AppHealthSnapshot, DaemonEventFrame, DaemonRpcRequest, DaemonRpcResponse, EngineEvent,
    IPC_PROTOCOL_VERSION,
};
use bistre_protocol::{BistreError, DiagnosticKey};
use tempfile::tempdir;
#[cfg(unix)]
use tokio::sync::{Notify, broadcast, watch};

#[cfg(unix)]
use super::{FollowConfig, SupervisorTimings, follow_events, subscribe_events};
use super::{MAX_RELAUNCHES, RelaunchCoordinator};
use crate::DaemonRelauncher;
#[cfg(unix)]
use crate::client::{prepare_unix_socket_dir, read_ipc_frame, write_ipc_frame};
#[cfg(unix)]
use crate::{CORE_VERSION, SUBSCRIBE_EVENTS};

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[cfg(unix)]
fn fast_test_timings() -> SupervisorTimings {
    SupervisorTimings {
        fast_delays: vec![Duration::from_millis(5), Duration::from_millis(5)],
        slow_initial: Duration::from_millis(15),
        slow_max: Duration::from_millis(60),
    }
}

#[cfg(unix)]
fn unique_socket(dir: &std::path::Path, tag: &str) -> String {
    format!("{}/{tag}.sock", dir.display())
}

#[cfg(unix)]
fn remove_socket_if_present(endpoint: &str) -> std::io::Result<()> {
    match std::fs::remove_file(endpoint) {
        Ok(()) => Ok(()),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(err) => Err(err),
    }
}

#[cfg(unix)]
fn serve_mock_daemon(
    endpoint: &str,
    observed_cursors: Arc<parking_lot::Mutex<Vec<Option<u64>>>>,
    drop_first_sub: bool,
) -> Result<tokio::task::JoinHandle<()>, Box<dyn std::error::Error>> {
    prepare_unix_socket_dir(endpoint)?;
    remove_socket_if_present(endpoint)?;
    let listener = tokio::net::UnixListener::bind(endpoint)?;
    let sub_count = Arc::new(AtomicUsize::new(0));
    Ok(tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let cursors = Arc::clone(&observed_cursors);
            let subs = Arc::clone(&sub_count);
            tokio::spawn(async move {
                let Ok(req) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
                    return;
                };
                if req.method == "health" {
                    let snap = AppHealthSnapshot {
                        core_version: CORE_VERSION.to_owned(),
                        schema_version: 6,
                        wal_mode_active: true,
                        thread_count: 0,
                        node_count: 0,
                        active_runs: 0,
                        status_key: DiagnosticKey::Ok,
                        vault_state: bistre_protocol::VaultState::Unlocked,
                        vault_detail: None,
                    };
                    let Ok(payload) = serde_json::to_value(snap) else {
                        return;
                    };
                    let resp = DaemonRpcResponse {
                        protocol_version: IPC_PROTOCOL_VERSION,
                        request_id: req.request_id,
                        payload,
                        error: None,
                    };
                    if let Err(err) = write_ipc_frame(&mut stream, &resp).await {
                        tracing::debug!(diagnostic = %err, "mock health write failed");
                    }
                    return;
                }
                if req.method == SUBSCRIBE_EVENTS {
                    let after: Option<u64> = req
                        .params
                        .as_array()
                        .and_then(|arr| arr.first())
                        .and_then(serde_json::Value::as_u64);
                    cursors.lock().push(after);
                    let idx = subs.fetch_add(1, Ordering::SeqCst);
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
            });
        }
    }))
}

#[tokio::test]
async fn relaunch_coordinator_reset_budget_clears_open_circuit() -> TestResult {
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

#[cfg(unix)]
#[tokio::test]
async fn supervisor_emits_disconnected_then_restores_with_cursor_replay_in_slow_backoff()
-> TestResult {
    let dir = tempdir()?;
    let endpoint = unique_socket(dir.path(), "slow-probe");
    let cursors = Arc::new(parking_lot::Mutex::new(Vec::new()));
    let server = serve_mock_daemon(&endpoint, Arc::clone(&cursors), true)?;
    let first = subscribe_events(&endpoint, None).await?;

    let (tx, mut rx) = broadcast::channel(32);
    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let follower = tokio::spawn(follow_events(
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
    server.abort();
    remove_socket_if_present(&endpoint)?;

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
    server2.abort();
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn supervisor_manual_wake_interrupts_slow_backoff_and_respects_prompt_shutdown() -> TestResult
{
    let dir = tempdir()?;
    let endpoint = unique_socket(dir.path(), "manual-wake");
    let cursors = Arc::new(parking_lot::Mutex::new(Vec::new()));
    let server = serve_mock_daemon(&endpoint, Arc::clone(&cursors), true)?;
    let first = subscribe_events(&endpoint, None).await?;

    let (tx, mut rx) = broadcast::channel(32);
    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let wake = Arc::new(Notify::new());
    let follower = tokio::spawn(follow_events(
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
    server.abort();
    remove_socket_if_present(&endpoint)?;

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
    server2.abort();
    Ok(())
}

#[cfg(unix)]
async fn serve_unknown_and_sequenced_frames(listener: tokio::net::UnixListener) {
    let Ok((mut stream, _)) = listener.accept().await else {
        return;
    };
    let Ok(req) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
        return;
    };
    if req.method != SUBSCRIBE_EVENTS {
        return;
    }
    let frames = [
        serde_json::json!({
            "protocol_version": IPC_PROTOCOL_VERSION,
            "daemon_epoch": 42,
            "cursor": 10,
            "event": { "kind": "future_event_variant", "foo": "bar" }
        }),
        serde_json::json!({
            "protocol_version": IPC_PROTOCOL_VERSION,
            "daemon_epoch": 42,
            "cursor": 11,
            "event": {
                "kind": "subagent_mailbox_updated",
                "thread_id": "t1",
                "sub_run_id": "sub-1",
                "seq": 3,
                "sender": "parent",
                "delivery_mode": "queued",
                "consumed": false
            }
        }),
        serde_json::json!({
            "protocol_version": IPC_PROTOCOL_VERSION,
            "daemon_epoch": 42,
            "cursor": 11,
            "event": {
                "kind": "thinking_delta",
                "thread_id": "t1",
                "node_id": "n1",
                "delta": "step"
            }
        }),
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
async fn forward_frames_survives_unknown_event_and_preserves_envelope_metadata() -> TestResult {
    let dir = tempdir()?;
    let endpoint = unique_socket(dir.path(), "unknown-event-envelope");
    let listener = tokio::net::UnixListener::bind(&endpoint)?;
    let server = tokio::spawn(serve_unknown_and_sequenced_frames(listener));

    let first = subscribe_events(&endpoint, None).await?;
    let (tx, mut rx) = broadcast::channel(16);
    let (sequenced_tx, mut seq_rx) = broadcast::channel(16);
    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let follower = tokio::spawn(follow_events(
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
