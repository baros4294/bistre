use super::*;

use std::sync::Arc;
use std::time::{Duration, Instant};

use bistre_core::InProcessEngine;
use bistre_core::daemon_serve::AttachedApps;
use bistre_core::ipc_client::daemon_ipc_endpoint;
use tokio::sync::watch;

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[tokio::test]
async fn accept_backoff_cancels_immediately_on_stop_signal() {
    let (stop_tx, mut stop_rx) = watch::channel(None);
    let mut backoff = AcceptBackoff { failures: 5 };
    let started = Instant::now();
    let handle = tokio::spawn(async move { backoff.wait_or_stop(&mut stop_rx).await });
    tokio::time::sleep(Duration::from_millis(20)).await;
    stop_tx.send_replace(Some(crate::ShutdownBudget::normal()));
    let continued = handle.await.is_ok_and(|v| v);
    assert!(!continued, "backoff must abort when stop_rx fires");
    assert!(
        started.elapsed() < Duration::from_millis(500),
        "backoff did not cancel promptly on stop"
    );
}

#[test]
fn urgent_windows_session_budget_reserves_wal_window_inside_four_seconds() {
    let urgent = crate::ShutdownBudget::urgent_windows_session();
    let normal = crate::ShutdownBudget::normal();
    assert!(
        urgent.remaining() <= crate::WIN32_ENDSESSION_BUDGET,
        "urgent total must fit within 4s WM_ENDSESSION wait"
    );
    assert!(
        urgent.ipc_drain_timeout() <= Duration::from_secs(2),
        "urgent IPC drain must leave >= 2s for engine.shutdown() WAL checkpoint"
    );
    assert!(
        urgent.ipc_task_timeout() < Duration::from_millis(2_500),
        "urgent IPC task cap must finish well before 4s drain_done_rx deadline"
    );
    assert!(
        normal.ipc_drain_timeout() > urgent.ipc_drain_timeout(),
        "normal shutdown must retain longer IPC drain grace than urgent logoff"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn urgent_session_shutdown_caps_ipc_drain_and_completes_wal_checkpoint_before_4s()
-> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), None)?;
    let thread = engine.storage().create_thread(
        None,
        "Urgent logoff checkpoint",
        bistre_protocol::ThreadMode::Act,
        None,
        None,
    )?;
    engine.storage().append_node(
        thread.id.clone(),
        None,
        bistre_protocol::NodeRole::User,
        "wal_must_flush_before_endsession".to_owned(),
        None,
    )?;

    // Saturate all 64 slots with held permits to simulate busy connections during WM_ENDSESSION.
    let slots = Arc::new(tokio::sync::Semaphore::new(MAX_IPC_CONNECTIONS));
    let mut held = Vec::with_capacity(MAX_IPC_CONNECTIONS);
    for _ in 0..MAX_IPC_CONNECTIONS {
        held.push(Arc::clone(&slots).acquire_owned().await?);
    }

    let started = Instant::now();
    let urgent_budget = crate::ShutdownBudget::urgent_windows_session();
    drain_ipc_slots(&slots, urgent_budget.ipc_drain_timeout()).await;
    engine.shutdown().await?;
    let elapsed = started.elapsed();
    drop(held);

    assert!(
        elapsed < crate::WIN32_ENDSESSION_BUDGET,
        "urgent drain + engine.shutdown() took {elapsed:?}, exceeding 4s WM_ENDSESSION budget"
    );
    let wal_len = std::fs::metadata(dir.path().join("bistre.sqlite-wal")).map_or(0, |m| m.len());
    assert_eq!(
        wal_len, 0,
        "SQLite WAL must be truncated before WM_ENDSESSION ends"
    );
    Ok(())
}

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn saturated_unix_ipc_exits_accept_loop_without_blocking_on_acquire_owned() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), None)?;
    let endpoint = daemon_ipc_endpoint(dir.path());
    let apps = Arc::new(AttachedApps::default());
    let (shutdown_tx, _shutdown_rx) = watch::channel(false);

    let (stop_tx, ready_rx, ipc_task) = spawn_ipc_server_task(
        Arc::clone(&engine),
        endpoint.clone(),
        apps,
        Arc::new(shutdown_tx),
    );
    ready_rx.await?;

    // Saturate all 64 IPC slots with idle open connections, plus one extra queued client.
    let mut clients = Vec::with_capacity(MAX_IPC_CONNECTIONS + 1);
    for _ in 0..=MAX_IPC_CONNECTIONS {
        clients.push(tokio::net::UnixStream::connect(&endpoint).await?);
    }
    tokio::time::sleep(Duration::from_millis(50)).await;

    let started = Instant::now();
    stop_tx.send_replace(Some(crate::ShutdownBudget::with_total(
        Duration::from_millis(400),
        Duration::from_millis(200),
    )));
    let joined = tokio::time::timeout(Duration::from_secs(2), ipc_task).await;
    drop(clients);
    remove_stale_socket(Path::new(&endpoint));
    engine.shutdown().await?;

    assert!(
        joined.is_ok(),
        "saturated serve_unix_domain_socket stalled on acquire_owned"
    );
    assert!(
        started.elapsed() < Duration::from_secs(2),
        "saturated Unix IPC shutdown took {:?}",
        started.elapsed()
    );
    Ok(())
}

#[cfg(windows)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn saturated_windows_ipc_exits_accept_loop_without_blocking_on_acquire_owned() -> TestResult {
    use tokio::net::windows::named_pipe::ClientOptions;

    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), None)?;
    let endpoint = daemon_ipc_endpoint(dir.path());
    let apps = Arc::new(AttachedApps::default());
    let (shutdown_tx, _shutdown_rx) = watch::channel(false);

    let (stop_tx, ready_rx, ipc_task) = spawn_ipc_server_task(
        Arc::clone(&engine),
        endpoint.clone(),
        apps,
        Arc::new(shutdown_tx),
    );
    ready_rx.await?;

    let mut clients = Vec::with_capacity(MAX_IPC_CONNECTIONS);
    for _ in 0..MAX_IPC_CONNECTIONS {
        let mut tries = 0_u32;
        clients.push(loop {
            match ClientOptions::new().open(&endpoint) {
                Ok(c) => break c,
                Err(e) if e.raw_os_error() == Some(231) && tries < 100 => {
                    tries += 1;
                    tokio::time::sleep(Duration::from_millis(10)).await;
                }
                Err(e) => return Err(e.into()),
            }
        });
    }
    tokio::time::sleep(Duration::from_millis(100)).await;

    let started = Instant::now();
    stop_tx.send_replace(Some(crate::ShutdownBudget::with_total(
        Duration::from_millis(400),
        Duration::from_millis(200),
    )));
    let joined = tokio::time::timeout(Duration::from_secs(2), ipc_task).await;
    drop(clients);
    engine.shutdown().await?;

    assert!(
        joined.is_ok(),
        "saturated serve_windows_named_pipe stalled on acquire_owned"
    );
    assert!(
        started.elapsed() < Duration::from_secs(2),
        "saturated Windows IPC shutdown took {:?}",
        started.elapsed()
    );
    Ok(())
}
