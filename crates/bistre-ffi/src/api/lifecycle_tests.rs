//! Deterministic unit tests for generation-cancelled event streams, pre-install
//! health verification, and isolated retirement errors during `init_runtime`.

use std::sync::atomic::Ordering;
use std::time::Duration;

use crate::api::{init_runtime_with, pump_event_stream, shutdown_runtime, unsubscribe_events};
use crate::state::{
    ActiveEngine, OpenedEngine, TEST_ENGINE_SERIAL_LOCK, TestEngineStub, current_engine,
    current_event_stream,
};

fn opened_stub(stub: std::sync::Arc<TestEngineStub>) -> OpenedEngine {
    OpenedEngine {
        engine: ActiveEngine::TestStub(stub),
        #[cfg(all(any(windows, target_os = "linux"), feature = "in-process-engine"))]
        writer_lock: None,
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn superseding_subscribe_terminates_previous_task_without_new_events()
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
async fn failed_health_check_leaves_engine_uninitialized_and_shuts_down_candidate()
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
