//! Deterministic unit tests for generation-cancelled event streams, pre-install
//! health verification, and isolated retirement errors during `init_runtime`.

use std::sync::atomic::Ordering;
use std::time::Duration;

use crate::api::{
    init_and_boot_snapshot_bin_with, init_runtime_with, pump_event_stream, shutdown_runtime,
    unsubscribe_events,
};
use crate::state::{
    ActiveEngine, OpenedEngine, TEST_ENGINE_SERIAL_LOCK, TestEngineStub, current_engine,
    current_event_stream, store_prewarmed_boot_for_test, try_take_ready_prewarmed_boot_snapshot,
};

fn opened_stub(stub: std::sync::Arc<TestEngineStub>) -> OpenedEngine {
    OpenedEngine {
        engine: ActiveEngine::TestStub(stub),
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn superseding_subscribe_terminates_previous_task_without_new()
-> Result<(), Box<dyn std::error::Error>> {
    let _lock = TEST_ENGINE_SERIAL_LOCK.lock().await;
    let stub = TestEngineStub::new(false, false);
    init_runtime_with(|| async { Ok(opened_stub(std::sync::Arc::clone(&stub))) }).await?;

    let first_stream = current_event_stream()?;
    let first_gen = first_stream.generation;
    let (seen_tx, mut seen_rx) = tokio::sync::mpsc::channel(4);
    let first_task = crate::api::runtime_handler::spawn_erased_test(async move {
        pump_event_stream(first_stream, |frame| seen_tx.try_send(frame.kind).is_ok()).await;
    });
    stub.events_tx
        .send(bistre_protocol::EngineEvent::ThinkingDelta {
            thread_id: "t1".to_owned(),
            node_id: "n1".to_owned(),
            delta: "ok".to_owned(),
        })?;
    let received = tokio::time::timeout(Duration::from_millis(250), seen_rx.recv()).await?;
    assert_eq!(received, Some(1));
    assert!(!first_task.is_finished());

    let second_stream = current_event_stream()?;
    assert!(second_stream.generation > first_gen);
    let exited = tokio::time::timeout(Duration::from_millis(250), first_task).await;
    assert!(exited.is_ok());

    shutdown_runtime().await?;
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn explicit_unsubscribe_terminates_active_task_without_new_events()
-> Result<(), Box<dyn std::error::Error>> {
    let _lock = TEST_ENGINE_SERIAL_LOCK.lock().await;
    let stub = TestEngineStub::new(false, false);
    init_runtime_with(|| async { Ok(opened_stub(std::sync::Arc::clone(&stub))) }).await?;

    let stream = current_event_stream()?;
    let (seen_tx, mut seen_rx) = tokio::sync::mpsc::channel(4);
    let task = crate::api::runtime_handler::spawn_erased_test(async move {
        pump_event_stream(stream, |frame| seen_tx.try_send(frame.kind).is_ok()).await;
    });
    stub.events_tx
        .send(bistre_protocol::EngineEvent::ThinkingDelta {
            thread_id: "t1".to_owned(),
            node_id: "n1".to_owned(),
            delta: "ok".to_owned(),
        })?;
    let received = tokio::time::timeout(Duration::from_millis(250), seen_rx.recv()).await?;
    assert_eq!(received, Some(1));
    assert!(!task.is_finished());

    unsubscribe_events()?;
    let exited = tokio::time::timeout(Duration::from_millis(250), task).await;
    assert!(exited.is_ok());

    shutdown_runtime().await?;
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn failed_health_check_leaves_engine_uninitialized_shuts_down()
-> Result<(), Box<dyn std::error::Error>> {
    let _lock = TEST_ENGINE_SERIAL_LOCK.lock().await;
    let failing = TestEngineStub::new(true, false);

    let err = init_runtime_with(|| async { Ok(opened_stub(std::sync::Arc::clone(&failing))) })
        .await
        .err();
    assert_eq!(
        err.as_deref(),
        Some("diag.internal.error:forced_health_failure")
    );
    assert_eq!(failing.shutdown_calls.load(Ordering::SeqCst), 1);
    assert_eq!(
        current_engine().err().as_deref(),
        Some("diag.runtime.not_initialized")
    );
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn retirement_failure_during_init_does_not_block_fresh_engine()
-> Result<(), Box<dyn std::error::Error>> {
    let _lock = TEST_ENGINE_SERIAL_LOCK.lock().await;
    let dying = TestEngineStub::new(false, true);
    let fresh = TestEngineStub::new(false, false);

    init_runtime_with(|| async { Ok(opened_stub(std::sync::Arc::clone(&dying))) }).await?;
    let health =
        init_runtime_with(|| async { Ok(opened_stub(std::sync::Arc::clone(&fresh))) }).await?;

    assert_eq!(dying.shutdown_calls.load(Ordering::SeqCst), 1);
    assert!(health.contains("diag.ok"));
    assert!(current_engine().is_ok());

    shutdown_runtime().await?;
    assert_eq!(fresh.shutdown_calls.load(Ordering::SeqCst), 1);
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn prewarmed_boot_snapshot_consumed_once_second_boot_falls_back()
-> Result<(), Box<dyn std::error::Error>> {
    let _lock = TEST_ENGINE_SERIAL_LOCK.lock().await;
    let prewarmed_stub = TestEngineStub::new(false, false);
    let fresh_stub = TestEngineStub::new(false, false);
    let (tx, rx) = tokio::sync::oneshot::channel();
    tx.send(Ok((
        opened_stub(std::sync::Arc::clone(&prewarmed_stub)),
        vec![1, 2, 3],
    )))
    .map_err(|_| "oneshot send failed")?;
    store_prewarmed_boot_for_test("/tmp/bistre-prewarm-a".to_owned(), 24, rx);

    let fresh_calls = std::sync::atomic::AtomicUsize::new(0);
    let first = init_and_boot_snapshot_bin_with("/tmp/bistre-prewarm-a", false, 24, || {
        fresh_calls.fetch_add(1, Ordering::SeqCst);
        let stub = std::sync::Arc::clone(&fresh_stub);
        async move { Ok((opened_stub(stub), vec![9, 8])) }
    })
    .await?;
    assert_eq!(first, vec![1, 2, 3]);
    assert_eq!(fresh_calls.load(Ordering::SeqCst), 0);

    let second = init_and_boot_snapshot_bin_with("/tmp/bistre-prewarm-a", false, 24, || {
        fresh_calls.fetch_add(1, Ordering::SeqCst);
        let stub = std::sync::Arc::clone(&fresh_stub);
        async move { Ok((opened_stub(stub), vec![9, 8])) }
    })
    .await?;
    assert_eq!(second, vec![9, 8]);
    assert_eq!(fresh_calls.load(Ordering::SeqCst), 1);
    assert_eq!(prewarmed_stub.shutdown_calls.load(Ordering::SeqCst), 1);

    shutdown_runtime().await?;
    assert_eq!(fresh_stub.shutdown_calls.load(Ordering::SeqCst), 1);
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn mismatched_prewarmed_boot_snapshot_is_discarded_falls_back_fresh()
-> Result<(), Box<dyn std::error::Error>> {
    let _lock = TEST_ENGINE_SERIAL_LOCK.lock().await;
    let stale_stub = TestEngineStub::new(false, false);
    let fresh_stub = TestEngineStub::new(false, false);
    let (tx, rx) = tokio::sync::oneshot::channel();
    tx.send(Ok((
        opened_stub(std::sync::Arc::clone(&stale_stub)),
        vec![1, 2, 3],
    )))
    .map_err(|_| "oneshot send failed")?;
    store_prewarmed_boot_for_test("/tmp/bistre-prewarm-a".to_owned(), 24, rx);

    let fresh_calls = std::sync::atomic::AtomicUsize::new(0);
    let bytes = init_and_boot_snapshot_bin_with("/tmp/bistre-prewarm-b", false, 24, || {
        fresh_calls.fetch_add(1, Ordering::SeqCst);
        let stub = std::sync::Arc::clone(&fresh_stub);
        async move { Ok((opened_stub(stub), vec![7, 6])) }
    })
    .await?;
    assert_eq!(bytes, vec![7, 6]);
    assert_eq!(fresh_calls.load(Ordering::SeqCst), 1);
    assert_eq!(stale_stub.shutdown_calls.load(Ordering::SeqCst), 1);

    shutdown_runtime().await?;
    assert_eq!(fresh_stub.shutdown_calls.load(Ordering::SeqCst), 1);
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn try_take_ready_prewarmed_consumes_ready_slot() -> Result<(), Box<dyn std::error::Error>> {
    let _lock = TEST_ENGINE_SERIAL_LOCK.lock().await;
    shutdown_runtime().await?;
    let stub = TestEngineStub::new(false, false);
    let (tx, rx) = tokio::sync::oneshot::channel();
    store_prewarmed_boot_for_test("/tmp/bistre-prewarm-sync".to_owned(), 24, rx);

    // Still in flight: returns None without consuming the pending slot.
    assert_eq!(
        try_take_ready_prewarmed_boot_snapshot("/tmp/bistre-prewarm-sync", 24),
        None
    );

    tx.send(Ok((
        opened_stub(std::sync::Arc::clone(&stub)),
        vec![4, 5, 6],
    )))
    .map_err(|_| "oneshot send failed")?;

    // Mismatched path leaves the ready slot intact.
    assert_eq!(
        try_take_ready_prewarmed_boot_snapshot("/tmp/other", 24),
        None
    );

    // Matching path consumes once and installs the engine synchronously.
    assert_eq!(
        try_take_ready_prewarmed_boot_snapshot("/tmp/bistre-prewarm-sync", 24),
        Some(vec![4, 5, 6])
    );
    assert!(current_engine().is_ok());
    assert_eq!(
        try_take_ready_prewarmed_boot_snapshot("/tmp/bistre-prewarm-sync", 24),
        None
    );

    shutdown_runtime().await?;
    assert_eq!(stub.shutdown_calls.load(Ordering::SeqCst), 1);
    Ok(())
}
