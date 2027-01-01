//! Unit tests and structural SLOC budget checks for `engine::agent`.

use std::path::Path;

use super::run_guard::ActiveRunGuard;
use super::*;

#[tokio::test]
async fn discover_load_skill_body_confines_thread_roots() -> Result<(), Box<dyn std::error::Error>>
{
    let data = tempfile::tempdir()?;
    let ws1 = tempfile::tempdir()?;
    let ws2 = tempfile::tempdir()?;
    let outside = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        data.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;

    let app_skill_dir = data.path().join("skills").join("app-notes");
    std::fs::create_dir_all(&app_skill_dir)?;
    let app_skill_file = app_skill_dir.join("SKILL.md");
    bistre_protocol::atomic_write_bytes(
        &app_skill_file,
        b"---\nname: app-notes\ndescription: App notes\n---\nApp changelog body.",
    )?;

    let outside_skill = outside.path().join("SKILL.md");
    bistre_protocol::atomic_write_bytes(&outside_skill, b"Should never load")?;

    let app_path = app_skill_file.to_string_lossy().into_owned();
    let outside_path = outside_skill.to_string_lossy().into_owned();

    // App skill discovers and loads even when no workspace root is mounted.
    let discovered_no_ws = engine.discover_skills(None).await?;
    assert!(discovered_no_ws.iter().any(|s| s.name == "app-notes"));
    let app_body = engine.load_skill_body(None, app_path).await?;
    assert!(app_body.contains("App changelog body."));

    // Outside path is rejected with ToolPathDenied even with no workspace root.
    let err_outside = engine
        .load_skill_body(None, outside_path.clone())
        .await
        .map_err(|e| e.key);
    assert_eq!(
        err_outside,
        Err(bistre_protocol::DiagnosticKey::ToolPathDenied)
    );

    // Mounting primary + secondary workspace roots discovers and loads both.
    let ws2_skill_dir = ws2.path().join(".agents").join("skills").join("ws2-check");
    std::fs::create_dir_all(&ws2_skill_dir)?;
    let ws2_skill_file = ws2_skill_dir.join("SKILL.md");
    bistre_protocol::atomic_write_bytes(
        &ws2_skill_file,
        b"---\nname: ws2-check\ndescription: Secondary\n---\nSecondary workspace body.",
    )?;
    engine
        .set_kv_meta(
            "agent.workspace_root".to_owned(),
            ws1.path().display().to_string(),
        )
        .await?;
    engine
        .set_kv_meta(
            "agent.workspace_folders".to_owned(),
            serde_json::to_string(&[ws1.path(), ws2.path()])?,
        )
        .await?;

    let discovered_ws = engine.discover_skills(None).await?;
    assert!(discovered_ws.iter().any(|s| s.name == "ws2-check"));
    let ws2_body = engine
        .load_skill_body(None, ws2_skill_file.to_string_lossy().into_owned())
        .await?;
    assert!(ws2_body.contains("Secondary workspace body."));
    assert_eq!(
        engine
            .load_skill_body(None, outside_path)
            .await
            .map_err(|e| e.key),
        Err(bistre_protocol::DiagnosticKey::ToolPathDenied)
    );
    Ok(())
}

#[tokio::test]
async fn spawn_stream_rolls_back_setup_error() -> Result<(), Box<dyn std::error::Error>> {
    let data = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        data.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let provider = engine
        .create_provider(
            "Mock".to_owned(),
            bistre_protocol::ProviderDialect::OpenAi,
            "http://127.0.0.1:1/v1".to_owned(),
            "test-chat-model".to_owned(),
            "openai".to_owned(),
            String::new(),
            Some("sk-test".to_owned()),
        )
        .await?;
    let thread = engine.storage.create_thread(
        None,
        "spawn-rollback",
        bistre_protocol::ThreadMode::Act,
        Some(&provider.id),
        Some("test-chat-model"),
    )?;
    let user_node = engine.storage.append_node(
        thread.id.clone(),
        None,
        bistre_protocol::NodeRole::User,
        "hello".to_owned(),
        None,
    )?;
    let turn = engine.prepare_thread_turn(&thread.id, (None, None))?;
    let active_before = engine.active_runs.load(std::sync::atomic::Ordering::SeqCst);

    engine.http.set_fail_get_for_test(true);
    let err = engine
        .spawn_prepared_stream(turn, user_node.id, agent::RunApprovalPolicy::INTERACTIVE)
        .err()
        .ok_or("expected spawn_prepared_stream failure")?;
    assert_eq!(
        engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
        active_before
    );
    assert!(engine.run_registry.is_empty());
    let runs = engine
        .storage
        .list_agent_runs(Some(&thread.id), false, 10)?;
    assert_eq!(runs.len(), 1);
    let run = runs.first().ok_or("missing agent_runs row")?;
    assert_eq!(run.status, bistre_protocol::RunStatus::Failed);
    assert_eq!(run.error_key.as_deref(), Some(err.key.as_key()));
    Ok(())
}

fn setup_guard_test_run(
    engine: &InProcessEngine,
    title: &str,
    node_id: &str,
) -> Result<(String, String, Box<ActiveRunGuard>), Box<dyn std::error::Error>> {
    let thread =
        engine
            .storage
            .create_thread(None, title, bistre_protocol::ThreadMode::Act, None, None)?;
    let run = engine
        .storage
        .create_agent_run(crate::CreateAgentRunParams {
            thread_id: thread.id.clone(),
            parent_run_id: None,
            root_node_id: None,
            mode: bistre_protocol::ThreadMode::Act,
            max_steps: 4,
            unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
            worktree_path: None,
        })?;
    let run_id = run.id.clone();
    let permit = engine.try_acquire_maintenance_read("test_guard")?;
    let guard = engine.acquire_active_run_guard(
        (&thread.id, &thread.title),
        run,
        node_id.to_owned(),
        permit,
    )?;
    Ok((thread.id, run_id, guard))
}

fn has_run_finished_event(
    rx: &mut crate::EngineEventReceiver,
    thread_id: &str,
    node_id: &str,
    cancelled: bool,
    failed: bool,
) -> bool {
    let mut matched = false;
    while let Ok(ev) = rx.try_recv() {
        if matches!(
            ev,
            EngineEvent::RunFinished {
                thread_id: ref tid,
                node_id: ref nid,
                cancelled: c,
                failed: f,
            } if tid == thread_id && nid == node_id && c == cancelled && f == failed
        ) {
            matched = true;
        }
    }
    matched
}

#[tokio::test]
async fn active_run_guard_unregisters_on_drop() -> Result<(), Box<dyn std::error::Error>> {
    let data = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        data.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let mut events_rx = engine.subscribe_events();
    let (thread_id, run_id, guard) = setup_guard_test_run(&engine, "guard-drop", "node-drop")?;
    let mut done_rx = engine
        .run_registry
        .done_receiver(&thread_id)
        .ok_or("missing done_rx")?;
    assert_eq!(
        engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
        1
    );
    drop(guard);
    done_rx.wait_for(|d| *d).await?;

    assert_eq!(
        engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
        0
    );
    assert!(engine.run_registry.is_empty());
    assert!(engine.live_worker_threads().is_empty());
    assert!(has_run_finished_event(
        &mut events_rx,
        &thread_id,
        "node-drop",
        false,
        true
    ));
    let stored = engine
        .storage
        .get_agent_run(&run_id)?
        .ok_or("missing agent_run row")?;
    assert_eq!(stored.status, bistre_protocol::RunStatus::Failed);
    assert_eq!(engine.clean_unused_storage_files().await?, 0);
    Ok(())
}

#[tokio::test]
async fn active_run_guard_finish_cleans_up() -> Result<(), Box<dyn std::error::Error>> {
    let data = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        data.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let mut events_rx = engine.subscribe_events();
    let (thread_id, run_id, guard) = setup_guard_test_run(&engine, "guard-finish", "node-fin")?;
    crate::run_machine::transitions::transition_agent_run(
        &engine.storage,
        &run_id,
        crate::AgentRunUpdate {
            status: Some(bistre_protocol::RunStatus::Completed),
            ..crate::AgentRunUpdate::default()
        },
    )?;
    (*guard)
        .finish(crate::engine_runs::RunExitOutcome::new(
            "node-final".to_owned(),
            false,
            false,
        ))
        .await;

    assert_eq!(
        engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
        0
    );
    assert!(engine.run_registry.is_empty());
    assert!(has_run_finished_event(
        &mut events_rx,
        &thread_id,
        "node-final",
        false,
        false
    ));
    let stored = engine
        .storage
        .get_agent_run(&run_id)?
        .ok_or("missing agent_run row")?;
    assert_eq!(stored.status, bistre_protocol::RunStatus::Completed);
    Ok(())
}

#[tokio::test]
async fn active_run_guard_finish_reconciles_running_error_to_failed()
-> Result<(), Box<dyn std::error::Error>> {
    let data = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        data.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let mut events_rx = engine.subscribe_events();
    let (thread_id, run_id, guard) = setup_guard_test_run(&engine, "guard-err", "node-err")?;

    // Simulates load_run_startup_state / run_effect_loop returning an error without
    // transitioning agent_runs out of Running before ActiveRunGuard::finish runs.
    (*guard)
        .finish(crate::engine_runs::RunExitOutcome::failed_with_key(
            "node-err".to_owned(),
            bistre_protocol::DiagnosticKey::ProviderStreamInterrupted,
        ))
        .await;

    assert_eq!(
        engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
        0
    );
    assert!(engine.run_registry.is_empty());
    assert!(has_run_finished_event(
        &mut events_rx,
        &thread_id,
        "node-err",
        false,
        true
    ));
    let stored = engine
        .storage
        .get_agent_run(&run_id)?
        .ok_or("missing agent_run row")?;
    assert_eq!(stored.status, bistre_protocol::RunStatus::Failed);
    assert_eq!(
        stored.error_key.as_deref(),
        Some(bistre_protocol::DiagnosticKey::ProviderStreamInterrupted.as_key())
    );

    // Finishing while still Running without an explicit error_key falls back to RunInterrupted.
    let (tid2, rid2, guard2) = setup_guard_test_run(&engine, "guard-fallback", "node-fb")?;
    (*guard2)
        .finish(crate::engine_runs::RunExitOutcome::new(
            "node-fb".to_owned(),
            false,
            false,
        ))
        .await;
    let stored2 = engine
        .storage
        .get_agent_run(&rid2)?
        .ok_or("missing fallback agent_run row")?;
    assert_eq!(stored2.status, bistre_protocol::RunStatus::Failed);
    assert_eq!(
        stored2.error_key.as_deref(),
        Some(bistre_protocol::DiagnosticKey::RunInterrupted.as_key())
    );
    assert!(has_run_finished_event(
        &mut events_rx,
        &tid2,
        "node-fb",
        false,
        true
    ));
    Ok(())
}

#[tokio::test]
async fn active_run_guard_finish_preserves_terminal_parked_statuses()
-> Result<(), Box<dyn std::error::Error>> {
    let data = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        data.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let statuses = [
        bistre_protocol::RunStatus::Completed,
        bistre_protocol::RunStatus::Incomplete,
        bistre_protocol::RunStatus::Failed,
        bistre_protocol::RunStatus::Cancelled,
        bistre_protocol::RunStatus::WaitingApproval,
        bistre_protocol::RunStatus::SleepPaused,
        bistre_protocol::RunStatus::BackoffWait,
    ];
    for expected in statuses {
        let label = format!("finish-{}", expected.as_str());
        let (_thread_id, run_id, guard) = setup_guard_test_run(&engine, &label, &label)?;
        crate::run_machine::transitions::transition_agent_run(
            &engine.storage,
            &run_id,
            crate::AgentRunUpdate {
                status: Some(expected),
                ..crate::AgentRunUpdate::default()
            },
        )?;
        (*guard)
            .finish(crate::engine_runs::RunExitOutcome::new(label, false, false))
            .await;
        let stored = engine
            .storage
            .get_agent_run(&run_id)?
            .ok_or("missing agent_run row")?;
        assert_eq!(stored.status, expected);
    }
    assert!(engine.run_registry.is_empty());
    assert_eq!(
        engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
        0
    );
    Ok(())
}

#[tokio::test]
async fn active_run_guard_panic_cleans_up() -> Result<(), Box<dyn std::error::Error>> {
    let data = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        data.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let mut events_rx = engine.subscribe_events();
    let (thread_id, run_id, guard) = setup_guard_test_run(&engine, "guard-panic", "node-panic")?;
    let mut done_rx = engine
        .run_registry
        .done_receiver(&thread_id)
        .ok_or("missing done_rx")?;
    let handle = crate::task_spawn::spawn_erased(async move {
        let _guard = guard;
        std::panic::resume_unwind(Box::new("simulated worker panic"));
    });
    let join_err = handle.await.err().ok_or("expected panic join error")?;
    assert!(join_err.is_panic());
    done_rx.wait_for(|d| *d).await?;

    assert_eq!(
        engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
        0
    );
    assert!(engine.run_registry.is_empty());
    assert!(engine.live_worker_threads().is_empty());
    assert!(has_run_finished_event(
        &mut events_rx,
        &thread_id,
        "node-panic",
        false,
        true
    ));
    let stored = engine
        .storage
        .get_agent_run(&run_id)?
        .ok_or("missing agent_run row")?;
    assert_eq!(stored.status, bistre_protocol::RunStatus::Failed);
    assert_eq!(engine.clean_unused_storage_files().await?, 0);
    Ok(())
}

#[tokio::test]
async fn active_run_guard_abort_cleans_up() -> Result<(), Box<dyn std::error::Error>> {
    let data = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        data.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let mut events_rx = engine.subscribe_events();
    let (thread_id, run_id, guard) = setup_guard_test_run(&engine, "guard-abort", "node-abort")?;
    let mut done_rx = engine
        .run_registry
        .done_receiver(&thread_id)
        .ok_or("missing done_rx")?;
    let started = std::sync::Arc::new(tokio::sync::Notify::new());
    let started_tx = std::sync::Arc::clone(&started);
    let mut set = crate::task_spawn::ErasedJoinSet::new();
    set.spawn(async move {
        let _guard = guard;
        started_tx.notify_one();
        std::future::pending::<()>().await;
    });
    started.notified().await;
    set.shutdown().await;
    done_rx.wait_for(|d| *d).await?;

    assert_eq!(
        engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
        0
    );
    assert!(engine.run_registry.is_empty());
    assert!(engine.live_worker_threads().is_empty());
    assert!(has_run_finished_event(
        &mut events_rx,
        &thread_id,
        "node-abort",
        false,
        true
    ));
    let stored = engine
        .storage
        .get_agent_run(&run_id)?
        .ok_or("missing agent_run row")?;
    assert_eq!(stored.status, bistre_protocol::RunStatus::Failed);
    assert_eq!(engine.clean_unused_storage_files().await?, 0);
    Ok(())
}

#[tokio::test]
async fn active_run_guard_preserves_newer_run() -> Result<(), Box<dyn std::error::Error>> {
    let data = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        data.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let (thread_id, _run1_id, guard1) = setup_guard_test_run(&engine, "guard-race", "node-old")?;
    let mut done1_rx = engine
        .run_registry
        .done_receiver(&thread_id)
        .ok_or("missing done1_rx")?;
    let run2 = engine
        .storage
        .create_agent_run(crate::CreateAgentRunParams {
            thread_id: thread_id.clone(),
            parent_run_id: None,
            root_node_id: None,
            mode: bistre_protocol::ThreadMode::Act,
            max_steps: 4,
            unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
            worktree_path: None,
        })?;
    let permit2 = engine.try_acquire_maintenance_read("test_guard_2")?;
    let guard2 = engine.acquire_active_run_guard(
        (&thread_id, "guard-race"),
        run2,
        "node-new".to_owned(),
        permit2,
    )?;
    drop(guard1);
    done1_rx.wait_for(|d| *d).await?;

    assert_eq!(
        engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
        1
    );
    assert!(engine.run_registry.is_active(&thread_id));

    (*guard2)
        .finish(crate::engine_runs::RunExitOutcome::new(
            "node-new".to_owned(),
            false,
            false,
        ))
        .await;
    assert_eq!(
        engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
        0
    );
    assert!(engine.run_registry.is_empty());
    Ok(())
}

struct SqliteWriteBarrier {
    release_tx: std::sync::mpsc::Sender<()>,
    thread: std::thread::JoinHandle<BistreResult<()>>,
}

impl SqliteWriteBarrier {
    fn spawn(
        storage: std::sync::Arc<bistre_storage::StorageHandle>,
    ) -> Result<Self, Box<dyn std::error::Error>> {
        let (entered_tx, entered_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();
        let thread = std::thread::spawn(move || {
            storage.hold_write_barrier_for_test(
                move || {
                    if entered_tx.send(()).is_err() {
                        tracing::debug!("barrier test receiver dropped early");
                    }
                },
                move || {
                    if release_rx.recv().is_err() {
                        tracing::debug!("barrier test sender dropped early");
                    }
                },
            )
        });
        entered_rx.recv()?;
        Ok(Self { release_tx, thread })
    }

    fn release_and_join(self) -> Result<(), Box<dyn std::error::Error>> {
        self.release_tx.send(())?;
        self.thread
            .join()
            .map_err(|_| "barrier thread panicked")??;
        Ok(())
    }
}

#[tokio::test]
async fn teardown_sqlite_write_barrier_blocks_overlapping_workers()
-> Result<(), Box<dyn std::error::Error>> {
    let data = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        data.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let mut events_rx = engine.subscribe_events();
    let (thread_id, run_id, guard) = setup_guard_test_run(&engine, "barrier-race", "node-barrier")?;
    let done_rx = engine
        .run_registry
        .done_receiver(&thread_id)
        .ok_or("missing done_rx")?;

    let barrier = SqliteWriteBarrier::spawn(std::sync::Arc::clone(&engine.storage))?;

    let engine_for_stop = std::sync::Arc::clone(&engine);
    let tid_for_stop = thread_id.clone();
    let stop_task = crate::task_spawn::spawn_erased(async move {
        let stop_res = engine_for_stop.stop_previous_run(&tid_for_stop).await;
        assert!(stop_res.is_ok(), "stop_previous_run failed: {stop_res:?}");
    });
    tokio::task::yield_now().await;
    drop(guard);
    tokio::task::yield_now().await;

    assert!(!*done_rx.borrow());
    assert!(!stop_task.is_finished());
    assert_eq!(
        engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
        1
    );

    barrier.release_and_join()?;
    stop_task.await?;

    assert!(engine.run_registry.is_empty());
    assert_eq!(
        engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
        0
    );
    assert!(has_run_finished_event(
        &mut events_rx,
        &thread_id,
        "node-barrier",
        true,
        false
    ));
    let stored = engine
        .storage
        .get_agent_run(&run_id)?
        .ok_or("missing agent_run row")?;
    assert_eq!(stored.status, bistre_protocol::RunStatus::Cancelled);
    Ok(())
}

#[tokio::test]
async fn abort_preserves_resumable_parked_statuses() -> Result<(), Box<dyn std::error::Error>> {
    let data = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        data.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let parked_statuses = [
        bistre_protocol::RunStatus::SleepPaused,
        bistre_protocol::RunStatus::WaitingApproval,
        bistre_protocol::RunStatus::BackoffWait,
    ];
    for parked in parked_statuses {
        let label = format!("parked-{}", parked.as_str());
        let (thread_id, run_id, guard) = setup_guard_test_run(&engine, &label, &label)?;
        let mut done_rx = engine
            .run_registry
            .done_receiver(&thread_id)
            .ok_or("missing done_rx")?;
        crate::run_machine::transitions::transition_agent_run(
            &engine.storage,
            &run_id,
            crate::AgentRunUpdate {
                status: Some(parked),
                ..crate::AgentRunUpdate::default()
            },
        )?;
        let started = std::sync::Arc::new(tokio::sync::Notify::new());
        let started_tx = std::sync::Arc::clone(&started);
        let mut set = crate::task_spawn::ErasedJoinSet::new();
        set.spawn(async move {
            let _guard = guard;
            started_tx.notify_one();
            std::future::pending::<()>().await;
        });
        started.notified().await;
        set.shutdown().await;
        done_rx.wait_for(|d| *d).await?;

        let stored = engine
            .storage
            .get_agent_run(&run_id)?
            .ok_or("missing agent_run row")?;
        assert_eq!(stored.status, parked);
        assert!(engine.run_registry.is_empty());
    }
    assert_eq!(
        engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
        0
    );
    Ok(())
}

#[tokio::test]
async fn cancel_flag_drop_records_cancelled() -> Result<(), Box<dyn std::error::Error>> {
    let data = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        data.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let mut events_rx = engine.subscribe_events();
    let (thread_id, run_id, guard) = setup_guard_test_run(&engine, "guard-cancel", "node-cancel")?;
    let mut done_rx = engine
        .run_registry
        .done_receiver(&thread_id)
        .ok_or("missing done_rx")?;

    assert!(engine.cancel_active_run(thread_id.clone()).await?);
    drop(guard);
    done_rx.wait_for(|d| *d).await?;

    let stored = engine
        .storage
        .get_agent_run(&run_id)?
        .ok_or("missing agent_run row")?;
    assert_eq!(stored.status, bistre_protocol::RunStatus::Cancelled);
    assert_eq!(stored.error_key, None);
    assert!(has_run_finished_event(
        &mut events_rx,
        &thread_id,
        "node-cancel",
        true,
        false
    ));
    assert!(engine.run_registry.is_empty());
    Ok(())
}

#[tokio::test(flavor = "current_thread")]
async fn abnormal_drop_runs_off_tokio_worker_signals_after_commit()
-> Result<(), Box<dyn std::error::Error>> {
    let data = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        data.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let mut events_rx = engine.subscribe_events();
    let (thread_id, run_id, guard) =
        setup_guard_test_run(&engine, "guard-offload", "node-offload")?;
    let mut done_rx = engine
        .run_registry
        .done_receiver(&thread_id)
        .ok_or("missing done_rx")?;

    let barrier = SqliteWriteBarrier::spawn(std::sync::Arc::clone(&engine.storage))?;

    // On a current_thread runtime, synchronous SQLite I/O inside Drop would deadlock here.
    drop(guard);

    assert!(engine.run_registry.is_active(&thread_id));
    assert!(!*done_rx.borrow());
    assert_eq!(
        engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
        1
    );

    barrier.release_and_join()?;
    done_rx.wait_for(|d| *d).await?;

    assert!(engine.run_registry.is_empty());
    assert_eq!(
        engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
        0
    );
    assert!(has_run_finished_event(
        &mut events_rx,
        &thread_id,
        "node-offload",
        false,
        true
    ));
    let stored = engine
        .storage
        .get_agent_run(&run_id)?
        .ok_or("missing agent_run row")?;
    assert_eq!(stored.status, bistre_protocol::RunStatus::Failed);
    Ok(())
}

#[test]
fn stop_signal_precedence_user_cancel_is_monotonic() {
    use crate::AtomicStopSignal;
    use crate::providers::{RunStopReason, trigger_cancel, trigger_suspend_pause};

    let signal = AtomicStopSignal::new();
    assert_eq!(signal.load(), RunStopReason::None);
    assert!(!signal.is_stopped());

    trigger_suspend_pause(&signal);
    assert_eq!(signal.load(), RunStopReason::SuspendPause);
    assert!(signal.is_stopped());
    assert!(signal.is_suspend_paused());

    // UserCancel overrides SuspendPause.
    trigger_cancel(&signal);
    assert_eq!(signal.load(), RunStopReason::UserCancel);
    assert!(signal.is_stopped());
    assert!(!signal.is_suspend_paused());

    // SuspendPause cannot downgrade UserCancel.
    trigger_suspend_pause(&signal);
    assert_eq!(signal.load(), RunStopReason::UserCancel);
    assert!(!signal.is_suspend_paused());
}

#[tokio::test]
async fn late_worker_drop_after_suspend_preserves_sleep_paused()
-> Result<(), Box<dyn std::error::Error>> {
    let data = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        data.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let mut events_rx = engine.subscribe_events();
    let (thread_id, run_id, guard) =
        setup_guard_test_run(&engine, "guard-late-suspend", "node-late-suspend")?;
    let mut done_rx = engine
        .run_registry
        .done_receiver(&thread_id)
        .ok_or("missing done_rx")?;

    // Hold the guard across notify_power_event so quiesce times out (simulating a slow Android worker).
    let actions = engine
        .notify_power_event(SystemPowerEvent::OsTimeoutImminent)
        .await?;
    assert_eq!(actions, 0);

    // Durable state is already checkpointed to SleepPaused before worker finishes.
    let mid = engine
        .storage
        .get_agent_run(&run_id)?
        .ok_or("missing agent_run row")?;
    assert_eq!(mid.status, bistre_protocol::RunStatus::SleepPaused);

    // Now the late worker finally unwinds and drops its guard.
    drop(guard);
    done_rx.wait_for(|d| *d).await?;

    let stored = engine
        .storage
        .get_agent_run(&run_id)?
        .ok_or("missing agent_run row")?;
    assert_eq!(stored.status, bistre_protocol::RunStatus::SleepPaused);
    assert!(has_run_finished_event(
        &mut events_rx,
        &thread_id,
        "node-late-suspend",
        false,
        false
    ));
    assert!(engine.run_registry.is_empty());
    Ok(())
}

#[tokio::test]
async fn user_cancel_during_suspend_overrides_sleep_paused()
-> Result<(), Box<dyn std::error::Error>> {
    let data = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        data.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let mut events_rx = engine.subscribe_events();
    let (thread_id, run_id, guard) =
        setup_guard_test_run(&engine, "guard-suspend-cancel", "node-suspend-cancel")?;
    let mut done_rx = engine
        .run_registry
        .done_receiver(&thread_id)
        .ok_or("missing done_rx")?;

    // Suspend checkpoints the run to SleepPaused and signals SuspendPause to the live worker.
    let actions = engine
        .notify_power_event(SystemPowerEvent::OsTimeoutImminent)
        .await?;
    assert_eq!(actions, 0);
    assert_eq!(
        engine
            .storage
            .get_agent_run(&run_id)?
            .ok_or("missing agent_run row")?
            .status,
        bistre_protocol::RunStatus::SleepPaused
    );

    // User clicks Stop while the worker is still unwinding from suspend.
    assert!(engine.cancel_active_run(thread_id.clone()).await?);
    drop(guard);
    done_rx.wait_for(|d| *d).await?;

    let stored = engine
        .storage
        .get_agent_run(&run_id)?
        .ok_or("missing agent_run row")?;
    assert_eq!(stored.status, bistre_protocol::RunStatus::Cancelled);
    assert!(has_run_finished_event(
        &mut events_rx,
        &thread_id,
        "node-suspend-cancel",
        true,
        false
    ));
    Ok(())
}

#[tokio::test]
async fn suspend_preserves_active_backoff_wait_cooldown() -> Result<(), Box<dyn std::error::Error>>
{
    let data = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        data.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let (thread_id, run_id, guard) =
        setup_guard_test_run(&engine, "guard-backoff-suspend", "node-backoff-suspend")?;
    let now_ms = i64::try_from(
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)?
            .as_millis(),
    )?;
    let future_retry_ms = now_ms + 60_000;
    crate::run_machine::transitions::transition_agent_run(
        &engine.storage,
        &run_id,
        crate::AgentRunUpdate {
            status: Some(bistre_protocol::RunStatus::BackoffWait),
            retry_after_ms: Some(Some(future_retry_ms)),
            ..crate::AgentRunUpdate::default()
        },
    )?;

    let paused = engine
        .notify_power_event(SystemPowerEvent::WillSuspend)
        .await?;
    assert_eq!(paused, 0);

    let stored = engine
        .storage
        .get_agent_run(&run_id)?
        .ok_or("missing agent_run row")?;
    assert_eq!(stored.status, bistre_protocol::RunStatus::BackoffWait);
    assert_eq!(stored.retry_after_ms, Some(future_retry_ms));

    // Active backoff worker was NOT signaled to stop.
    let signal = engine
        .run_registry
        .stop_signal(&thread_id)
        .ok_or("missing active slot")?;
    assert!(!signal.is_stopped());

    let mut done_rx = engine
        .run_registry
        .done_receiver(&thread_id)
        .ok_or("missing done_rx")?;
    drop(guard);
    done_rx.wait_for(|d| *d).await?;
    Ok(())
}

#[tokio::test]
async fn run_finished_event_observes_cleaned_runtime_state()
-> Result<(), Box<dyn std::error::Error>> {
    let data = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        data.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;

    for via_drop in [false, true] {
        let mut events_rx = engine.subscribe_events();
        let label = if via_drop { "order-drop" } else { "order-fin" };
        let (thread_id, _run_id, guard) = setup_guard_test_run(&engine, label, label)?;
        let mut done_rx = engine
            .run_registry
            .done_receiver(&thread_id)
            .ok_or("missing done_rx")?;
        let (obs_tx, obs_rx) = tokio::sync::oneshot::channel();
        let eng = std::sync::Arc::clone(&engine);
        let tid = thread_id.clone();
        let observer = crate::task_spawn::spawn_erased(async move {
            let snapshot = loop {
                match events_rx.recv().await {
                    Ok(EngineEvent::RunFinished { thread_id: t, .. }) if t == tid => {
                        break (
                            eng.run_registry.is_active(&tid),
                            eng.active_runs.load(std::sync::atomic::Ordering::SeqCst),
                            eng.maintenance_barrier.try_write().is_ok(),
                        );
                    }
                    Ok(_) => {}
                    Err(_) => break (true, u32::MAX, false),
                }
            };
            if obs_tx.send(snapshot).is_err() {
                tracing::debug!("observer receiver dropped early");
            }
        });
        if via_drop {
            drop(guard);
        } else {
            (*guard)
                .finish(crate::engine_runs::RunExitOutcome::new(
                    label.to_owned(),
                    false,
                    false,
                ))
                .await;
        }
        observer.await?;
        let (is_active, active_runs, maintenance_unlocked) = obs_rx.await?;
        assert!(!is_active, "{label}: slot still active on RunFinished");
        assert_eq!(active_runs, 0, "{label}: active_runs not decremented");
        assert!(
            maintenance_unlocked,
            "{label}: maintenance_permit still held on RunFinished"
        );
        done_rx.wait_for(|d| *d).await?;
    }
    Ok(())
}

#[tokio::test]
async fn displaced_run_teardown_preserves_subsequent_unpriced_allowance()
-> Result<(), Box<dyn std::error::Error>> {
    let data = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        data.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let (thread_id, _run1_id, guard1) = setup_guard_test_run(&engine, "unpriced-race", "node-1")?;
    assert!(
        !guard1
            .state()
            .ok_or("missing guard1")?
            .services
            .unpriced_allowed
    );
    let mut done1_rx = engine
        .run_registry
        .done_receiver(&thread_id)
        .ok_or("missing done1_rx")?;

    let acquire_next = |node: &str| -> Result<Box<ActiveRunGuard>, Box<dyn std::error::Error>> {
        let run = engine
            .storage
            .create_agent_run(crate::CreateAgentRunParams {
                thread_id: thread_id.clone(),
                parent_run_id: None,
                root_node_id: None,
                mode: bistre_protocol::ThreadMode::Act,
                max_steps: 4,
                unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
                worktree_path: None,
            })?;
        let permit = engine.try_acquire_maintenance_read("test_unpriced")?;
        Ok(engine.acquire_active_run_guard(
            (&thread_id, "unpriced-race"),
            run,
            node.to_owned(),
            permit,
        )?)
    };

    engine.allow_unpriced_once(thread_id.clone()).await?;
    let guard2 = acquire_next("node-2")?;
    assert!(
        guard2
            .state()
            .ok_or("missing guard2")?
            .services
            .unpriced_allowed
    );

    // Queue a grant for Run 3 while displaced Run 1 is still alive and about to tear down.
    engine.allow_unpriced_once(thread_id.clone()).await?;
    drop(guard1);
    done1_rx.wait_for(|d| *d).await?;
    assert!(
        guard2
            .state()
            .ok_or("missing guard2")?
            .services
            .unpriced_allowed
    );

    (*guard2)
        .finish(crate::engine_runs::RunExitOutcome::new(
            "node-2".to_owned(),
            false,
            false,
        ))
        .await;

    let guard3 = acquire_next("node-3")?;
    assert!(
        guard3
            .state()
            .ok_or("missing guard3")?
            .services
            .unpriced_allowed
    );
    (*guard3)
        .finish(crate::engine_runs::RunExitOutcome::new(
            "node-3".to_owned(),
            false,
            false,
        ))
        .await;

    let guard4 = acquire_next("node-4")?;
    assert!(
        !guard4
            .state()
            .ok_or("missing guard4")?
            .services
            .unpriced_allowed
    );
    (*guard4)
        .finish(crate::engine_runs::RunExitOutcome::new(
            "node-4".to_owned(),
            false,
            false,
        ))
        .await;
    assert!(engine.run_registry.is_empty());
    assert_eq!(
        engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
        0
    );
    Ok(())
}

fn count_prod_sloc(source: &str) -> usize {
    let mut sloc = 0usize;
    let mut in_block_comment = false;
    for raw_line in source.lines() {
        let mut line = raw_line.trim();
        let mut has_code = false;
        while !line.is_empty() {
            if in_block_comment {
                if let Some((_, rest)) = line.split_once("*/") {
                    in_block_comment = false;
                    line = rest.trim();
                } else {
                    line = "";
                }
                continue;
            }
            if line.starts_with("//") {
                break;
            }
            if let Some((before, after)) = line.split_once("/*") {
                if !before.trim().is_empty() {
                    has_code = true;
                }
                in_block_comment = true;
                line = after.trim();
            } else {
                has_code = true;
                break;
            }
        }
        if has_code {
            sloc += 1;
        }
    }
    sloc
}

#[test]
fn agent_production_submodules_stay_within_sloc_budget() -> Result<(), Box<dyn std::error::Error>> {
    const MIN_PROD_SLOC: usize = 30;
    const MAX_PROD_SLOC: usize = 450;

    let agent_dir = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("src")
        .join("engine")
        .join("agent");
    let mut checked = 0usize;
    let mut violations = Vec::new();
    for entry in std::fs::read_dir(&agent_dir)? {
        let entry = entry?;
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        let is_rs = Path::new(name_str)
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("rs"));
        if !is_rs || name_str == "tests.rs" || name_str.ends_with("_tests.rs") {
            continue;
        }
        let source = bistre_protocol::read_bounded_to_string(&entry.path(), 16 * 1024 * 1024)?;
        let sloc = count_prod_sloc(&source);
        checked += 1;
        if !(MIN_PROD_SLOC..=MAX_PROD_SLOC).contains(&sloc) {
            violations.push(format!(
                "{name_str}: {sloc} prod SLOC (expected {MIN_PROD_SLOC}..={MAX_PROD_SLOC})"
            ));
        }
    }
    assert!(
        checked > 0,
        "expected production files under {}",
        agent_dir.display()
    );
    assert!(
        violations.is_empty(),
        "engine/agent submodule SLOC budget violations: {}",
        violations.join("; ")
    );
    Ok(())
}

#[tokio::test]
async fn stop_previous_run_cancels_parked_runs_fails_unfinished_intents()
-> Result<(), Box<dyn std::error::Error>> {
    let data = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        data.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let now_ms = 1_700_000_000_000_i64;
    let statuses = [
        bistre_protocol::RunStatus::SleepPaused,
        bistre_protocol::RunStatus::BackoffWait,
        bistre_protocol::RunStatus::IndeterminateHalt,
    ];
    for status in statuses {
        let thread = engine.storage.create_thread(
            None,
            &format!("parked-{}", status.as_str()),
            bistre_protocol::ThreadMode::Act,
            None,
            None,
        )?;
        let user = engine.storage.append_node(
            thread.id.clone(),
            None,
            bistre_protocol::NodeRole::User,
            "seed".to_owned(),
            None,
        )?;
        let run = engine
            .storage
            .create_agent_run(crate::CreateAgentRunParams {
                thread_id: thread.id.clone(),
                parent_run_id: None,
                root_node_id: Some(user.id.clone()),
                mode: bistre_protocol::ThreadMode::Act,
                max_steps: 4,
                unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
                worktree_path: None,
            })?;
        for (idx, target_state) in [
            bistre_storage::ToolIntentState::Pending,
            bistre_storage::ToolIntentState::Executing,
            bistre_storage::ToolIntentState::Indeterminate,
        ]
        .into_iter()
        .enumerate()
        {
            let call_id = format!("call_{idx}");
            let _step =
                engine
                    .storage
                    .commit_tool_pre_dispatch(bistre_storage::AtomicToolPreDispatch {
                        run_id: run.id.clone(),
                        step_index: u32::try_from(idx + 1)?,
                        tool_call_id: call_id.clone(),
                        tool_name: "read".to_owned(),
                        risk_tier: bistre_protocol::ToolRiskTier::Tier0ReadOnly,
                        idempotency_key: format!("{}:tool:{call_id}", run.id),
                        arguments_json: "{}".to_owned(),
                        replay_safe: true,
                        now_ms,
                    })?;
            if target_state != bistre_storage::ToolIntentState::Pending {
                engine.storage.transition_tool_execution_intent(
                    run.id.clone(),
                    call_id,
                    target_state,
                    now_ms,
                )?;
            }
        }
        crate::run_machine::transitions::transition_agent_run(
            &engine.storage,
            &run.id,
            crate::AgentRunUpdate {
                status: Some(status),
                retry_after_ms: Some(Some(now_ms + 60_000)),
                ..crate::AgentRunUpdate::default()
            },
        )?;

        engine.stop_previous_run(&thread.id).await?;
        engine
            .storage
            .delete_from_node(thread.id.clone(), user.id)?;

        let stored = engine
            .storage
            .get_agent_run(&run.id)?
            .ok_or("missing run row")?;
        assert_eq!(stored.status, bistre_protocol::RunStatus::Cancelled);
        assert_eq!(stored.retry_after_ms, None);
        let intents = engine.storage.list_tool_execution_intents(&run.id)?;
        assert_eq!(intents.len(), 3);
        assert!(
            intents
                .iter()
                .all(|intent| intent.state == bistre_storage::ToolIntentState::Failed)
        );
    }
    Ok(())
}

#[tokio::test]
async fn network_restored_skips_live_worker_threads_backoff_sleep_paused()
-> Result<(), Box<dyn std::error::Error>> {
    let data = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        data.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let now_ms = 1_700_000_000_000_i64;
    let (backoff_thread, backoff_run_id, _backoff_guard) =
        setup_guard_test_run(&engine, "live-backoff", "node-backoff")?;
    let (sleep_thread, sleep_run_id, _sleep_guard) =
        setup_guard_test_run(&engine, "live-sleep", "node-sleep")?;
    for (rid, status, retry_ms) in [
        (
            &backoff_run_id,
            bistre_protocol::RunStatus::BackoffWait,
            Some(now_ms - 1_000),
        ),
        (&sleep_run_id, bistre_protocol::RunStatus::SleepPaused, None),
    ] {
        let _step =
            engine
                .storage
                .commit_tool_pre_dispatch(bistre_storage::AtomicToolPreDispatch {
                    run_id: rid.clone(),
                    step_index: 1,
                    tool_call_id: "call_live".to_owned(),
                    tool_name: "shell".to_owned(),
                    risk_tier: bistre_protocol::ToolRiskTier::Tier2ExternalSideEffect,
                    idempotency_key: format!("{rid}:tool:call_live"),
                    arguments_json: "{}".to_owned(),
                    replay_safe: false,
                    now_ms,
                })?;
        engine.storage.transition_tool_execution_intent(
            rid.clone(),
            "call_live".to_owned(),
            bistre_storage::ToolIntentState::Executing,
            now_ms,
        )?;
        crate::run_machine::transitions::transition_agent_run(
            &engine.storage,
            rid,
            crate::AgentRunUpdate {
                status: Some(status),
                retry_after_ms: Some(retry_ms),
                ..crate::AgentRunUpdate::default()
            },
        )?;
    }

    let live_threads = engine.live_worker_threads();
    assert!(live_threads.contains(&backoff_thread));
    assert!(live_threads.contains(&sleep_thread));
    let mut settings = engine.storage.load_settings()?;
    settings.wallet_daily_ceiling_micros = Some(bistre_protocol::MoneyMicros::from_micros(100));

    let actions = agent::handle_power_event_at(
        &engine.storage,
        &settings,
        &engine.events_tx,
        SystemPowerEvent::NetworkRestored,
        bistre_protocol::MoneyMicros::from_micros(500),
        &live_threads,
        now_ms,
    )?;
    assert_eq!(actions, Vec::new());

    let backoff_run = engine
        .storage
        .get_agent_run(&backoff_run_id)?
        .ok_or("missing backoff run")?;
    assert_eq!(backoff_run.status, bistre_protocol::RunStatus::BackoffWait);
    assert_eq!(backoff_run.retry_after_ms, Some(now_ms - 1_000));
    let sleep_run = engine
        .storage
        .get_agent_run(&sleep_run_id)?
        .ok_or("missing sleep run")?;
    assert_eq!(sleep_run.status, bistre_protocol::RunStatus::SleepPaused);
    for rid in [&backoff_run_id, &sleep_run_id] {
        let intents = engine.storage.list_tool_execution_intents(rid)?;
        assert_eq!(intents.len(), 1);
        assert_eq!(
            intents.first().map(|i| i.state),
            Some(bistre_storage::ToolIntentState::Executing)
        );
    }
    Ok(())
}

#[tokio::test]
async fn memory_rpc_boundaries_reject_invalid_scope_strings()
-> Result<(), Box<dyn std::error::Error>> {
    let data = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        data.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;

    for invalid in ["", "  ", "project", "team", "Global"] {
        let list_err = engine
            .list_memory_entries(Some(invalid.to_owned()))
            .await
            .err()
            .map(|e| (e.key, e.detail_code));
        assert_eq!(
            list_err,
            Some((
                bistre_protocol::DiagnosticKey::InvalidInput,
                Some("invalid_memory_scope".to_owned()),
            )),
            "list_memory_entries must reject {invalid:?}"
        );

        let upsert_err = engine
            .upsert_memory_entry(
                None,
                invalid.to_owned(),
                "default".to_owned(),
                "k".to_owned(),
                "v".to_owned(),
                false,
            )
            .await
            .err()
            .map(|e| (e.key, e.detail_code));
        assert_eq!(
            upsert_err,
            Some((
                bistre_protocol::DiagnosticKey::InvalidInput,
                Some("invalid_memory_scope".to_owned()),
            )),
            "upsert_memory_entry must reject {invalid:?}"
        );
    }

    let saved = engine
        .upsert_memory_entry(
            None,
            " workspace ".to_owned(),
            "ws-1".to_owned(),
            "rule".to_owned(),
            "typed scope".to_owned(),
            true,
        )
        .await?;
    assert_eq!(saved.scope, bistre_protocol::MemoryScopeKind::Workspace);

    let listed = engine
        .list_memory_entries(Some("workspace".to_owned()))
        .await?;
    assert_eq!(listed.len(), 1);
    assert_eq!(
        listed.first().map(|m| m.id.as_str()),
        Some(saved.id.as_str())
    );
    Ok(())
}

#[tokio::test]
async fn cancel_active_run_racing_teardown_never_leaves_waiting()
-> Result<(), Box<dyn std::error::Error>> {
    let data = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        data.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;

    for idx in 0..16 {
        let (thread_id, run_id, guard) =
            setup_guard_test_run(&engine, &format!("cancel-race-{idx}"), "node-race")?;
        let mut done_rx = engine
            .run_registry
            .done_receiver(&thread_id)
            .ok_or("missing done_rx")?;
        engine.storage.update_agent_run(
            run_id.clone(),
            crate::AgentRunUpdate {
                status: Some(bistre_protocol::RunStatus::WaitingApproval),
                ..crate::AgentRunUpdate::default()
            },
        )?;

        let eng_cancel = std::sync::Arc::clone(&engine);
        let tid_cancel = thread_id.clone();
        let (cancel_tx, cancel_rx) = tokio::sync::oneshot::channel();
        let cancel_fut = crate::task_spawn::spawn_erased(async move {
            let res = eng_cancel.cancel_active_run_inner(&tid_cancel).await;
            drop(cancel_tx.send(res));
        });
        (*guard)
            .finish(crate::engine_runs::RunExitOutcome::new(
                "node-race".to_owned(),
                false,
                false,
            ))
            .await;
        done_rx.wait_for(|d| *d).await?;
        cancel_fut.await?;
        let cancelled = cancel_rx.await??;
        assert!(cancelled, "cancel_active_run_inner must return Ok(true)");
        let stored = engine
            .storage
            .get_agent_run(&run_id)?
            .ok_or("missing agent_run row")?;
        assert_eq!(stored.status, bistre_protocol::RunStatus::Cancelled);
    }
    Ok(())
}

#[tokio::test]
async fn cancel_parked_runs_cancels_waiting_approval_fails_pending()
-> Result<(), Box<dyn std::error::Error>> {
    let data = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        data.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let thread = engine.storage.create_thread(
        None,
        "parked-approval",
        bistre_protocol::ThreadMode::Act,
        None,
        None,
    )?;
    let run = engine
        .storage
        .create_agent_run(crate::CreateAgentRunParams {
            thread_id: thread.id.clone(),
            parent_run_id: None,
            root_node_id: None,
            mode: bistre_protocol::ThreadMode::Act,
            max_steps: 4,
            unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
            worktree_path: None,
        })?;
    engine.storage.update_agent_run(
        run.id.clone(),
        crate::AgentRunUpdate {
            status: Some(bistre_protocol::RunStatus::WaitingApproval),
            ..crate::AgentRunUpdate::default()
        },
    )?;
    engine
        .storage
        .upsert_tool_execution_intent(bistre_storage::ToolExecutionIntent {
            run_id: run.id.clone(),
            tool_call_id: "call-approval-1".to_owned(),
            idempotency_key: "idem-approval-1".to_owned(),
            replay_safe: false,
            state: bistre_storage::ToolIntentState::Pending,
            updated_at_ms: 1,
        })?;

    assert!(engine.cancel_active_run_inner(&thread.id).await?);
    let stored = engine
        .storage
        .get_agent_run(&run.id)?
        .ok_or("missing parked run")?;
    assert_eq!(stored.status, bistre_protocol::RunStatus::Cancelled);
    let intents = engine.storage.list_tool_execution_intents(&run.id)?;
    assert_eq!(intents.len(), 1);
    assert_eq!(
        intents.first().map(|i| i.state),
        Some(bistre_storage::ToolIntentState::Failed)
    );
    Ok(())
}

async fn setup_resume_race_thread(
    engine: &InProcessEngine,
    title: &str,
) -> Result<(ThreadSummary, String), Box<dyn std::error::Error>> {
    let provider = engine
        .create_provider(
            "Mock".to_owned(),
            bistre_protocol::ProviderDialect::OpenAi,
            "http://127.0.0.1:1/v1".to_owned(),
            "test-chat-model".to_owned(),
            "openai".to_owned(),
            String::new(),
            Some("sk-test".to_owned()),
        )
        .await?;
    let thread = engine.storage.create_thread(
        None,
        title,
        bistre_protocol::ThreadMode::Act,
        Some(&provider.id),
        Some("test-chat-model"),
    )?;
    let user_node = engine.storage.append_node(
        thread.id.clone(),
        None,
        bistre_protocol::NodeRole::User,
        "hello".to_owned(),
        None,
    )?;
    Ok((thread, user_node.id))
}

#[tokio::test]
async fn delayed_auto_resume_does_not_revive_cancelled_run()
-> Result<(), Box<dyn std::error::Error>> {
    let data = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        data.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let (thread, user_node_id) = setup_resume_race_thread(&engine, "resume-cancelled").await?;
    let cancelled_run = engine
        .storage
        .create_agent_run(crate::CreateAgentRunParams {
            thread_id: thread.id.clone(),
            parent_run_id: None,
            root_node_id: Some(user_node_id),
            mode: bistre_protocol::ThreadMode::Act,
            max_steps: 4,
            unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
            worktree_path: None,
        })?;
    engine.storage.update_agent_run(
        cancelled_run.id.clone(),
        crate::AgentRunUpdate {
            status: Some(bistre_protocol::RunStatus::Cancelled),
            ..crate::AgentRunUpdate::default()
        },
    )?;
    engine
        .resume_auto_resumed_run_async(&cancelled_run.id, &thread.id)
        .await;
    assert!(engine.run_registry.is_empty());
    assert_eq!(
        engine
            .storage
            .get_agent_run(&cancelled_run.id)?
            .map(|r| r.status),
        Some(bistre_protocol::RunStatus::Cancelled)
    );
    Ok(())
}

#[tokio::test]
async fn delayed_auto_resume_does_not_displace_live_user_turn()
-> Result<(), Box<dyn std::error::Error>> {
    let data = tempfile::tempdir()?;
    let engine = InProcessEngine::open_for_test(
        data.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let (thread, user_node_id) = setup_resume_race_thread(&engine, "resume-live-turn").await?;
    let stale_run = engine
        .storage
        .create_agent_run(crate::CreateAgentRunParams {
            thread_id: thread.id.clone(),
            parent_run_id: None,
            root_node_id: Some(user_node_id.clone()),
            mode: bistre_protocol::ThreadMode::Act,
            max_steps: 4,
            unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
            worktree_path: None,
        })?;
    engine.storage.update_agent_run(
        stale_run.id.clone(),
        crate::AgentRunUpdate {
            status: Some(bistre_protocol::RunStatus::SleepPaused),
            ..crate::AgentRunUpdate::default()
        },
    )?;
    let live_run = engine
        .storage
        .create_agent_run(crate::CreateAgentRunParams {
            thread_id: thread.id.clone(),
            parent_run_id: None,
            root_node_id: Some(user_node_id),
            mode: bistre_protocol::ThreadMode::Act,
            max_steps: 4,
            unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
            worktree_path: None,
        })?;
    let live_permit = engine.try_acquire_maintenance_read("live_turn")?;
    let live_guard = engine.acquire_active_run_guard(
        (&thread.id, &thread.title),
        live_run,
        "live-node".to_owned(),
        live_permit,
    )?;
    let live_stop = engine
        .run_registry
        .stop_signal(&thread.id)
        .ok_or("missing live stop signal")?;

    let wake = std::sync::Arc::new(tokio::sync::Notify::new());
    assert!(
        engine
            .run_registry
            .try_register_if_vacant(&thread.id, stale_run.id.clone(), wake)
            .is_none()
    );
    engine
        .resume_auto_resumed_run_async(&stale_run.id, &thread.id)
        .await;
    assert!(!live_stop.is_stopped());
    assert_eq!(
        engine.active_runs.load(std::sync::atomic::Ordering::SeqCst),
        1
    );
    assert_eq!(
        engine
            .storage
            .get_agent_run(&stale_run.id)?
            .map(|r| r.status),
        Some(bistre_protocol::RunStatus::SleepPaused)
    );

    (*live_guard)
        .finish(crate::engine_runs::RunExitOutcome::new(
            "live-node".to_owned(),
            false,
            false,
        ))
        .await;
    Ok(())
}

#[test]
fn resolve_latest_branch_node_follows_post_fold_after_root_remap()
-> Result<(), Box<dyn std::error::Error>> {
    use bistre_protocol::{NodeRole, ThreadMode};

    let dir = tempfile::tempdir()?;
    let storage = bistre_storage::StorageHandle::open(dir.path().join("fold_resume.db"))?;
    let thread = storage.create_thread(None, "FoldResume", ThreadMode::Act, None, None)?;
    let n1 = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "turn-1".to_owned(),
        None,
    )?;
    let n2 = storage.append_node(
        thread.id.clone(),
        Some(n1.id.clone()),
        NodeRole::Assistant,
        "turn-2".to_owned(),
        None,
    )?;
    let run = storage.create_agent_run(crate::CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: Some(n1.id.clone()),
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;

    let (id1, id2) = (
        bistre_protocol::NodeId::parse(&n1.id)?,
        bistre_protocol::NodeId::parse(&n2.id)?,
    );
    let fold = bistre_protocol::DagNode::new(
        thread.id.clone(),
        vec![id1],
        bistre_protocol::NodePayload::BranchFold {
            summary: "[Folded 1 node]".to_owned(),
            folded_branch_head: id1,
            folded_count: 1,
        },
        100,
    )?;
    let new_n2 = bistre_protocol::DagNode::new(
        thread.id.clone(),
        vec![fold.id],
        bistre_protocol::NodePayload::Message {
            role: NodeRole::Assistant,
            content: "turn-2".to_owned(),
            provider_meta_json: None,
            legacy_node_id: None,
        },
        200,
    )?;
    let new_n2_id = new_n2.id;
    storage.persist_branch_fold(&id2, &fold, &[new_n2], &[(id2, new_n2_id)])?;
    let post_fold = storage.append_node(
        thread.id.clone(),
        Some(new_n2_id.to_hex().as_str().to_owned()),
        NodeRole::User,
        "post-fold-work".to_owned(),
        None,
    )?;

    let reloaded = storage.get_agent_run(&run.id)?.ok_or("missing run")?;
    assert_eq!(
        reloaded.root_node_id.as_deref(),
        Some(fold.id.to_hex().as_str())
    );
    let nodes = storage.list_nodes(&thread.id)?;
    let latest = resolve_latest_branch_node(&nodes, reloaded.root_node_id.as_deref());
    assert_eq!(latest.as_deref(), Some(post_fold.id.as_str()));
    storage.shutdown()?;
    Ok(())
}
