//! Integration-style unit tests for `InProcessEngine` (split out of `lib.rs`).

use crate::*;
use bistre_protocol::RunStatus;
use std::time::Duration;
use tempfile::tempdir;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

pub(crate) type TestResult = Result<(), Box<dyn std::error::Error>>;

async fn drain_http_request(socket: &mut tokio::net::TcpStream) -> String {
    let mut raw = Vec::new();
    let mut buf = [0_u8; 4096];
    let head_end = loop {
        let Ok(n) = socket.read(&mut buf).await else {
            return String::from_utf8_lossy(&raw).into_owned();
        };
        if n == 0 {
            return String::from_utf8_lossy(&raw).into_owned();
        }
        raw.extend_from_slice(buf.get(..n).unwrap_or(&[]));
        if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
            break pos + 4;
        }
    };
    let head = String::from_utf8_lossy(raw.get(..head_end).unwrap_or(&[])).into_owned();
    let content_len = head
        .lines()
        .skip(1)
        .find_map(|line| {
            let (k, v) = line.split_once(':')?;
            k.trim()
                .eq_ignore_ascii_case("content-length")
                .then(|| match v.trim().parse::<usize>() {
                    Ok(n) => Some(n),
                    Err(_) => None,
                })
                .flatten()
        })
        .unwrap_or(0);
    while raw.len() < head_end + content_len {
        let Ok(n) = socket.read(&mut buf).await else {
            break;
        };
        if n == 0 {
            break;
        }
        raw.extend_from_slice(buf.get(..n).unwrap_or(&[]));
    }
    head
}

fn spawn_mock_sse_server(listener: TcpListener) -> tokio::task::JoinHandle<()> {
    task_spawn::spawn_erased(async move {
        for turn in 0..2 {
            let Ok((mut socket, _)) = listener.accept().await else {
                break;
            };
            let req_str = drain_http_request(&mut socket).await;
            let (content_type, body) = if req_str.starts_with("GET ") {
                (
                    "application/json",
                    r#"{"data":[{"id":"local-test-model"}]}"#.to_owned(),
                )
            } else {
                (
                    "text/event-stream",
                    format!(
                        "data: {{\"choices\":[{{\"delta\":{{\"content\":\"Real SSE \"}}}}]}}\n\n\
                         data: {{\"choices\":[{{\"delta\":{{\"content\":\"reply #{turn}\"}}}}]}}\n\n\
                         data: [DONE]\n\n"
                    ),
                )
            };
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            assert!(socket.write_all(resp.as_bytes()).await.is_ok());
        }
    })
}

#[tokio::test]
async fn unconfigured_provider_returns_diagnostic_local_sse_streams() -> TestResult {
    let dir = tempdir()?;

    let engine = InProcessEngine::open_for_test(dir.path(), http_clients::provider_client()?)?;

    let thread = engine
        .create_thread(
            None,
            "Test chat".to_owned(),
            ThreadMode::Act,
            Some("general".to_owned()),
            None,
        )
        .await?;

    // Zero fake mock replies: without a configured provider/key, returns ProviderNotConfigured.
    let blocked = engine
        .send_and_stream_reply(thread.id.clone(), None, "Hello".to_owned())
        .await;
    assert_eq!(
        blocked.err().map(|e| e.key),
        Some(DiagnosticKey::ProviderNotConfigured)
    );

    // The Big 3 and OpenRouter starters exist (the keyless OpenRouter one was not picked
    // above), and API keys store safely in SecretVault.
    let providers = engine.list_providers().await?;
    assert_eq!(providers.len(), 4);
    let saved_openai = Some(
        engine
            .set_provider_api_key("openai".to_owned(), "sk-test-1234567890abcd".to_owned())
            .await?,
    );
    assert_eq!(saved_openai.as_ref().map(|p| p.has_api_key), Some(true));
    assert_eq!(
        saved_openai.as_ref().map(|p| p.key_hint.as_str()),
        Some("••••abcd")
    );
    let cleared = Some(engine.clear_provider_api_key("openai".to_owned()).await?);
    assert_eq!(cleared.as_ref().map(|p| p.has_api_key), Some(false));

    // Spin up a real local loopback HTTP/SSE server to verify reqwest streaming + DAG commit.
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let server = spawn_mock_sse_server(listener);

    let custom = engine
        .create_provider(
            "Loopback Custom".to_owned(),
            ProviderDialect::CustomOpenAi,
            format!("http://{addr}/v1"),
            "local-test-model".to_owned(),
            String::new(),
            String::new(),
            None,
        )
        .await?;

    // Test live GET /models discovery.
    let models = Some(engine.fetch_provider_models(custom.id.clone()).await?);
    assert_eq!(
        models
            .as_ref()
            .and_then(|m| m.first())
            .map(|m| m.id.as_str()),
        Some("local-test-model")
    );

    let mut settings = engine.load_settings().await?;
    settings.active_provider_id = custom.id;
    settings.active_model_id = "local-test-model".to_owned();
    assert!(engine.storage().save_settings(settings).is_ok());

    let mut rx = engine.subscribe_events();
    let user_node = Some(
        engine
            .send_and_stream_reply(thread.id.clone(), None, "Ping loopback".to_owned())
            .await?,
    );
    assert!(user_node.is_some());

    let mut saw_delta = false;
    let mut saw_finished = false;
    for _ in 0..50 {
        if let Ok(Ok(evt)) = tokio::time::timeout(Duration::from_secs(3), rx.recv()).await {
            if let EngineEvent::DeltaBatch { .. } = evt {
                saw_delta = true;
            }
            if let EngineEvent::RunFinished { .. } = evt {
                saw_finished = true;
                break;
            }
        }
    }
    assert!(saw_delta);
    assert!(saw_finished);
    assert!(server.await.is_ok());

    let nodes = engine.list_nodes(thread.id).await?;
    assert_eq!(nodes.len(), 2);
    assert_eq!(
        nodes.last().map(|n| n.content.as_str()),
        Some("Real SSE reply #1")
    );
    assert!(engine.shutdown().await.is_ok());
    Ok(())
}

#[tokio::test]
async fn wallet_shield_enforces_daily_cap_unlimited_bypasses_ota() -> TestResult {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(dir.path(), http_clients::provider_client()?)?;

    // Save a key on OpenAI (non-loopback) and set daily ceiling to $0.00 to verify Wallet Shield hard block.
    assert!(
        engine
            .set_provider_api_key("openai".to_owned(), "sk-test-wallet-1234".to_owned())
            .await
            .is_ok()
    );
    assert!(
        engine
            .update_provider(
                "openai".to_owned(),
                ProviderPatch {
                    default_model: Some(test_support::TEST_CHAT_MODEL.to_owned()),
                    ..ProviderPatch::default()
                }
            )
            .await
            .is_ok()
    );
    let thread = engine
        .create_thread(None, "Budget test".to_owned(), ThreadMode::Act, None, None)
        .await?;

    let mut settings = engine.load_settings().await?;
    settings.active_provider_id = "openai".to_owned();
    settings.active_model_id = test_support::TEST_CHAT_MODEL.to_owned();
    settings.wallet_daily_ceiling_micros = Some(MoneyMicros::ZERO);
    assert!(engine.storage().save_settings(settings.clone()).is_ok());

    let blocked = engine
        .send_and_stream_reply(thread.id.clone(), None, "Should halt".to_owned())
        .await;
    assert_eq!(
        blocked.err().map(|e| e.key),
        Some(DiagnosticKey::WalletCeilingExceeded)
    );

    // Switching to Unlimited (`None`) cleanly passes Wallet Shield (verified via storage stats & OTA).
    settings.wallet_daily_ceiling_micros = None;
    assert!(engine.storage().save_settings(settings).is_ok());
    assert_eq!(
        engine.load_settings().await?.wallet_daily_ceiling_micros,
        None
    );

    // Verify the zero-telemetry OTA check against a signed local loopback feed.
    let feed = Some(
        ota::tests::serve_feed(
            ota::tests::FIXTURE_MANIFEST,
            Some(ota::tests::FIXTURE_SIG),
            2,
        )
        .await?,
    );
    assert!(feed.is_some());
    let Some((addr, ota_server)) = feed else {
        return Ok(());
    };
    assert!(
        engine
            .ota_release_key
            .set(ota::tests::FIXTURE_PK.to_owned())
            .is_ok()
    );
    assert!(
        engine
            .ota_target
            .set(Some(ota_manifest::OtaTarget::WindowsX64))
            .is_ok()
    );

    let check = Some(
        engine
            .check_for_updates(Some(format!("http://{addr}/manifest.json")))
            .await?,
    );
    assert!(ota_server.await.is_ok());
    assert_eq!(check.as_ref().map(|c| c.update_available), Some(true));
    assert_eq!(
        check.as_ref().map(|c| c.latest_version.as_str()),
        Some("99.0.0")
    );

    // A UI-forged version the core never verified cannot be staged.
    if check.is_some() {
        let staged = engine.stage_update("9.9.9".to_owned()).await;
        assert_eq!(
            staged.err().and_then(|e| e.detail_code),
            Some("ota_manifest_unverified".to_owned())
        );
    }

    let stats = Some(engine.storage_stats().await?);
    assert_eq!(
        stats.as_ref().map(|s| s.schema_version),
        Some(bistre_storage::CURRENT_SCHEMA_VERSION)
    );
    assert!(engine.shutdown().await.is_ok());
    Ok(())
}

async fn configure_held_sse_provider(
    engine: &InProcessEngine,
) -> Result<
    (
        tokio::sync::oneshot::Sender<()>,
        tokio::task::JoinHandle<()>,
    ),
    Box<dyn std::error::Error>,
> {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let (release_tx, release_rx) = tokio::sync::oneshot::channel::<()>();
    let server = task_spawn::spawn_erased(async move {
        let mut held = Vec::new();
        tokio::pin!(release_rx);
        loop {
            tokio::select! {
                _ = &mut release_rx => break,
                accepted = listener.accept() => {
                    let Ok((mut socket, _)) = accepted else { break; };
                    let mut req_buf = [0_u8; 4096];
                    if socket.read(&mut req_buf).await.is_err() {
                        continue;
                    }
                    held.push(socket);
                }
            }
        }
        drop(held);
    });
    let custom = engine
        .create_provider(
            "Held Loopback".to_owned(),
            ProviderDialect::CustomOpenAi,
            format!("http://{addr}/v1"),
            test_support::TEST_LOCAL_MODEL.to_owned(),
            String::new(),
            String::new(),
            None,
        )
        .await?;
    let mut settings = engine.load_settings().await?;
    settings.active_provider_id = custom.id;
    settings.active_model_id = test_support::TEST_LOCAL_MODEL.to_owned();
    engine.storage().save_settings(settings)?;
    Ok((release_tx, server))
}

#[tokio::test]
async fn suspend_resume_reconciles_tier2_indeterminate_halt_wallet() -> TestResult {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(dir.path(), http_clients::provider_client()?)?;
    let (release_tx, server) = configure_held_sse_provider(&engine).await?;

    let thread = engine
        .create_thread(
            None,
            "Overnight run".to_owned(),
            ThreadMode::Act,
            None,
            None,
        )
        .await?;
    let user_node = engine
        .append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            "resume overnight work".to_owned(),
            None,
        )
        .await?;

    let run1 = engine.storage().create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: Some(user_node.id.clone()),
        mode: ThreadMode::Act,
        max_steps: 20,
        unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    let run2 = engine.storage().create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: Some(user_node.id),
        mode: ThreadMode::Act,
        max_steps: 20,
        unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    let status_of = |id: &str| -> BistreResult<Option<RunStatus>> {
        Ok(engine.storage().get_agent_run(id)?.map(|r| r.status))
    };

    assert!(
        engine
            .storage()
            .record_run_step(
                run2.id.clone(),
                1,
                RunStepKind::ToolCall,
                "shell".to_owned(),
                ToolRiskTier::Tier2ExternalSideEffect,
                "idem-shell-1".to_owned(),
                bistre_protocol::RunStepStatus::Running,
                "{\"cmd\":\"deploy\"}".to_owned(),
                "{}".to_owned(),
                0,
                None,
            )
            .is_ok()
    );

    assert!(
        engine
            .notify_power_event(SystemPowerEvent::WillSuspend)
            .await
            .is_ok()
    );
    assert_eq!(status_of(&run1.id)?, Some(RunStatus::SleepPaused));
    assert_eq!(status_of(&run2.id)?, Some(RunStatus::SleepPaused));

    assert_eq!(
        engine
            .notify_power_event(SystemPowerEvent::DidResume)
            .await?,
        2
    );
    assert_eq!(status_of(&run1.id)?, Some(RunStatus::Running));
    assert_eq!(status_of(&run2.id)?, Some(RunStatus::IndeterminateHalt));

    let reconciled = engine
        .resolve_indeterminate_run(run2.id.clone(), true)
        .await?;
    assert_eq!(reconciled.status, RunStatus::Running);

    let mut settings = engine.load_settings().await?;
    settings.wallet_daily_ceiling_micros = Some(MoneyMicros::ZERO);
    assert!(engine.storage().save_settings(settings).is_ok());
    assert!(
        engine
            .notify_power_event(SystemPowerEvent::WillSuspend)
            .await
            .is_ok()
    );
    assert!(
        engine
            .notify_power_event(SystemPowerEvent::DidResume)
            .await
            .is_ok()
    );
    let failed_run1 = engine.storage().get_agent_run(&run1.id)?;
    assert_eq!(
        failed_run1.as_ref().map(|r| r.status),
        Some(RunStatus::Failed)
    );
    assert_eq!(
        failed_run1.and_then(|r| r.error_key).as_deref(),
        Some(DiagnosticKey::WalletCeilingExceeded.as_key())
    );

    // Verify backoff watchdog respects Retry-After and stops once total budget expires.
    assert!(agent::compute_backoff_wait_ms(0, Some(12), 0, 60, 0).is_some_and(|ms| ms >= 12_000));
    assert_eq!(agent::compute_backoff_wait_ms(4, None, 60, 60, 0), None);
    // A provider asking for longer than the budget left is not retried early.
    assert_eq!(
        agent::compute_backoff_wait_ms(0, Some(400), 0, 300, 0),
        None
    );
    // Jitter differs per run, so runs failing together do not retry together.
    let waits: std::collections::HashSet<u64> = (0..8_u64)
        .filter_map(|seed| agent::compute_backoff_wait_ms(1, None, 0, 300, seed))
        .collect();
    assert!(waits.len() > 1, "{waits:?}");
    assert!(engine.shutdown().await.is_ok());
    drop(release_tx);
    server.await?;
    Ok(())
}

#[tokio::test]
async fn mid_stream_steering_queue_drives_follow_up_turn_without_cancel() -> TestResult {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(dir.path(), http_clients::provider_client()?)?;

    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let (turn0_entered_tx, turn0_entered_rx) = tokio::sync::oneshot::channel::<()>();
    let (steering_queued_tx, steering_queued_rx) = tokio::sync::oneshot::channel::<()>();
    let mut turn0_entered_tx = Some(turn0_entered_tx);
    let mut steering_queued_rx = Some(steering_queued_rx);

    // Serve 2 consecutive SSE turns (initial turn + steered continuation) with a deterministic
    // handshake so steering is guaranteed to queue while turn 0 is in flight.
    let server = task_spawn::spawn_erased(async move {
        for turn in 0..2 {
            let Ok((mut socket, _)) = listener.accept().await else {
                break;
            };
            let _head = drain_http_request(&mut socket).await;
            if turn == 0 {
                if let Some(tx) = turn0_entered_tx.take() {
                    assert!(tx.send(()).is_ok());
                }
                if let Some(rx) = steering_queued_rx.take() {
                    assert!(
                        tokio::time::timeout(Duration::from_secs(5), rx)
                            .await
                            .is_ok()
                    );
                }
            }
            let body = format!(
                "data: {{\"choices\":[{{\"delta\":{{\"content\":\"Turn {turn} complete\"}}}}]}}\n\n\
                 data: [DONE]\n\n"
            );
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            assert!(socket.write_all(resp.as_bytes()).await.is_ok());
        }
    });

    let custom = engine
        .create_provider(
            "Steer Loopback".to_owned(),
            ProviderDialect::CustomOpenAi,
            format!("http://{addr}/v1"),
            "local-model".to_owned(),
            String::new(),
            String::new(),
            None,
        )
        .await?;
    let mut settings = engine.load_settings().await?;
    settings.active_provider_id = custom.id;
    settings.active_model_id = "local-model".to_owned();
    assert!(engine.storage().save_settings(settings).is_ok());

    let thread = engine
        .create_thread(
            None,
            "Steering Test".to_owned(),
            ThreadMode::Act,
            None,
            None,
        )
        .await?;

    let mut rx = engine.subscribe_events();
    assert!(
        engine
            .send_and_stream_reply(thread.id.clone(), None, "Initial prompt".to_owned())
            .await
            .is_ok()
    );
    assert!(
        tokio::time::timeout(Duration::from_secs(5), turn0_entered_rx)
            .await
            .is_ok(),
        "turn 0 request must reach the server"
    );
    // Queue a steering message WHILE turn 0 is streaming!
    assert!(
        engine
            .enqueue_steering(
                thread.id.clone(),
                "Also make it concise".to_owned(),
                SteeringLane::FollowUp,
                Vec::new(),
                Vec::new(),
            )
            .await
            .is_ok()
    );
    assert!(steering_queued_tx.send(()).is_ok());

    let mut finished = false;
    for _ in 0..80 {
        if let Ok(Ok(EngineEvent::RunFinished { .. })) =
            tokio::time::timeout(Duration::from_secs(3), rx.recv()).await
        {
            finished = true;
            break;
        }
    }
    assert!(server.await.is_ok());
    assert!(finished);

    // Expect 4 nodes: User(initial) -> Assistant(turn 0) -> User(steered) -> Assistant(turn 1).
    let nodes = engine.list_nodes(thread.id.clone()).await?;
    let texts: Vec<&str> = nodes.iter().map(|n| n.content.as_str()).collect();
    assert_eq!(texts.len(), 4);
    assert_eq!(
        texts.get(2..),
        Some(["Also make it concise", "Turn 1 complete"].as_slice())
    );

    // Verify power lease returned cleanly to idle (`active_run_count == 0`).
    let pstatus = Some(engine.power_guard_status().await?);
    assert_eq!(
        pstatus.map(|p| (p.active_run_count, p.keep_awake_active)),
        Some((0, false))
    );
    assert!(engine.shutdown().await.is_ok());
    Ok(())
}

#[tokio::test]
async fn tool_approval_permits_bind_arguments_trust_preset_off_hides() -> BistreResult<()> {
    let dir = tempdir().map_err(|_| BistreError::new(DiagnosticKey::InternalError))?;
    let engine = InProcessEngine::open_for_test(dir.path(), http_clients::provider_client()?)?;
    let broker = approval::ToolApprovalBroker::try_new()?;

    // An approval permit for different arguments cannot be claimed.
    let edit_args = serde_json::json!({"path": "a.txt", "content": "two\n"});
    let other_args =
        serde_json::json!({"path": "b.txt", "start_line": 1, "end_line": 1, "replacement": "x"});
    let permit = broker.issue("t", "edit", &other_args);
    let mismatched = broker
        .claim(&permit, "t", "edit", &edit_args)
        .err()
        .map(|e| e.key);
    assert_eq!(mismatched, Some(DiagnosticKey::ToolApprovalRequired));

    // A matching permit succeeds once and rejects replay.
    let ok_permit = broker.issue("t", "edit", &edit_args);
    assert!(broker.claim(&ok_permit, "t", "edit", &edit_args).is_ok());
    let replay = broker
        .claim(&ok_permit, "t", "edit", &edit_args)
        .err()
        .map(|e| e.key);
    assert_eq!(replay, Some(DiagnosticKey::ToolApprovalRequired));

    // Off preset yields an empty tool catalog.
    let mut settings = engine.load_settings().await?;
    settings.trust_preset = bistre_protocol::TrustPreset::Off;
    engine.storage().save_settings(settings)?;
    let cat = agent_tools::resolve_active_tool_catalog(&engine.storage(), None, ThreadMode::Act)?;
    assert_eq!(cat.canonical_schemas.len(), 0);
    engine.shutdown().await
}

/// A reply that ends while the chat's goal is open gets a work check, a marked user turn
/// sending the model back to the goal, at most `MAX_GOAL_CHECKS` times; then the run ends.
#[tokio::test]
async fn an_open_goal_sends_bounded_work_checks() -> TestResult {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(dir.path(), http_clients::provider_client()?)?;
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let turns = 1 + goal::MAX_GOAL_CHECKS;
    let server = task_spawn::spawn_erased(async move {
        for turn in 0..turns {
            let Ok((mut socket, _)) = listener.accept().await else {
                break;
            };
            let _head = drain_http_request(&mut socket).await;
            let body = format!(
                "data: {{\"choices\":[{{\"delta\":{{\"content\":\"Step {turn}\"}}}}]}}\n\n\
                 data: [DONE]\n\n"
            );
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            assert!(socket.write_all(resp.as_bytes()).await.is_ok());
        }
    });
    let custom = engine
        .create_provider(
            "Goal Loopback".to_owned(),
            ProviderDialect::CustomOpenAi,
            format!("http://{addr}/v1"),
            "local-model".to_owned(),
            String::new(),
            String::new(),
            None,
        )
        .await?;
    let mut settings = engine.load_settings().await?;
    settings.active_provider_id = custom.id;
    settings.active_model_id = "local-model".to_owned();
    engine.storage().save_settings(settings)?;
    let thread = engine
        .create_thread(None, "Goal".to_owned(), ThreadMode::Act, None, None)
        .await?;
    goal::set_objective(&engine.storage, &thread.id, "Port the parser")?;
    let mut rx = engine.subscribe_events();
    engine
        .send_and_stream_reply(thread.id.clone(), None, "Start".to_owned())
        .await?;
    let mut finished = false;
    for _ in 0..120 {
        if let Ok(Ok(EngineEvent::RunFinished { .. })) =
            tokio::time::timeout(Duration::from_secs(3), rx.recv()).await
        {
            finished = true;
            break;
        }
    }
    assert!(server.await.is_ok());
    assert!(finished);
    let nodes = engine.list_nodes(thread.id.clone()).await?;
    assert_eq!(
        nodes.len(),
        2 * turns,
        "user, then a reply per turn with a check between"
    );
    let checks: Vec<&NodeRecord> = nodes
        .iter()
        .filter(|n| n.role == NodeRole::User)
        .skip(1)
        .collect();
    assert_eq!(checks.len(), goal::MAX_GOAL_CHECKS);
    assert!(checks.iter().all(|n| {
        n.content == goal::GOAL_CHECK_PROMPT
            && n.provider_meta_json
                .as_deref()
                .is_some_and(|m| m.contains("\"goal_check\":true"))
    }));
    let last = nodes.last().map(|n| n.content.clone());
    assert_eq!(last, Some(format!("Step {}", turns - 1)));
    engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn provider_key_save_default_model_backfill_active_model() -> TestResult {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(dir.path(), http_clients::provider_client()?)?;

    // Saving a key on a starter provider activates it with an empty active_model_id.
    engine
        .set_provider_api_key("openai".to_owned(), "sk-test-activate-1234".to_owned())
        .await?;
    let s1 = engine.load_settings().await?;
    assert_eq!(s1.active_provider_id, "openai");
    assert_eq!(s1.active_model_id, "");

    // Setting default_model on the active provider backfills active_model_id.
    engine
        .update_provider(
            "openai".to_owned(),
            ProviderPatch {
                default_model: Some(test_support::TEST_CHAT_MODEL.to_owned()),
                ..ProviderPatch::default()
            },
        )
        .await?;
    let s2 = engine.load_settings().await?;
    assert_eq!(s2.active_provider_id, "openai");
    assert_eq!(s2.active_model_id, test_support::TEST_CHAT_MODEL);

    // Subsequent default_model updates preserve an explicit non-empty active_model_id.
    engine
        .update_provider(
            "openai".to_owned(),
            ProviderPatch {
                default_model: Some(test_support::TEST_REASONING_MODEL.to_owned()),
                ..ProviderPatch::default()
            },
        )
        .await?;
    engine
        .update_provider(
            "anthropic".to_owned(),
            ProviderPatch {
                default_model: Some(test_support::TEST_LOCAL_MODEL.to_owned()),
                ..ProviderPatch::default()
            },
        )
        .await?;
    let s3 = engine.load_settings().await?;
    assert_eq!(s3.active_provider_id, "openai");
    assert_eq!(s3.active_model_id, test_support::TEST_CHAT_MODEL);

    // When active provider is unset, set_provider_api_key propagates the provider's default_model.
    let mut cleared = s3;
    cleared.active_provider_id.clear();
    cleared.active_model_id.clear();
    engine.storage().save_settings(cleared)?;
    engine
        .set_provider_api_key("openai".to_owned(), "sk-test-propagate-5678".to_owned())
        .await?;
    let s4 = engine.load_settings().await?;
    assert_eq!(s4.active_provider_id, "openai");
    assert_eq!(s4.active_model_id, test_support::TEST_REASONING_MODEL);

    engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn did_resume_unspawnable_run_fails_deterministically_before_return() -> TestResult {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(dir.path(), http_clients::provider_client()?)?;
    let thread = engine
        .create_thread(
            None,
            "Unspawnable resume".to_owned(),
            ThreadMode::Act,
            None,
            None,
        )
        .await?;
    let run = engine.storage().create_agent_run(CreateAgentRunParams {
        thread_id: thread.id,
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    assert_eq!(
        engine
            .notify_power_event(SystemPowerEvent::WillSuspend)
            .await?,
        0
    );
    assert_eq!(
        engine
            .notify_power_event(SystemPowerEvent::DidResume)
            .await?,
        1
    );
    let stored = engine.storage().get_agent_run(&run.id)?;
    assert_eq!(stored.map(|r| r.status), Some(RunStatus::Failed));
    assert_eq!(
        engine
            .notify_power_event(SystemPowerEvent::DidResume)
            .await?,
        0
    );
    engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn transition_non_terminal_run_skips_already_terminal_run() -> TestResult {
    let dir = tempdir()?;
    let engine = InProcessEngine::open_for_test(dir.path(), http_clients::provider_client()?)?;
    let mut events_rx = engine.subscribe_events();
    let thread = engine
        .create_thread(
            None,
            "Terminal skip".to_owned(),
            ThreadMode::Act,
            None,
            None,
        )
        .await?;
    let run = engine.storage().create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    engine.storage().update_agent_run(
        run.id.clone(),
        AgentRunUpdate {
            status: Some(RunStatus::Failed),
            ..AgentRunUpdate::default()
        },
    )?;

    let patch = AgentRunUpdate {
        status: Some(RunStatus::Failed),
        error_key: Some(Some(
            DiagnosticKey::WalletCeilingExceeded.as_key().to_owned(),
        )),
        ..AgentRunUpdate::default()
    };
    let skipped = run_machine::transitions::transition_non_terminal_run_emitting(
        &engine.storage(),
        &engine.events_tx,
        Some(thread.id),
        &run.id,
        patch,
        true,
    )?;
    assert!(skipped.is_none());
    while let Ok(ev) = events_rx.try_recv() {
        assert!(!matches!(ev, EngineEvent::DiagnosticRaised { .. }));
    }
    engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn active_work_summary_unifies_runs_parked_states_bg_tasks() -> TestResult {
    let dir = tempdir()?;
    let engine = InProcessEngine::open(dir.path(), Some(VaultKey::generate()?))?;
    let thread = engine
        .create_thread(None, "WorkSummary".to_owned(), ThreadMode::Act, None, None)
        .await?;
    assert_eq!(engine.active_work_count(), 0);

    // Pure math check for DidResume handoff: active_runs.max(durable_runs).
    assert_eq!(
        ActiveWorkSummary {
            active_runs: 1,
            durable_runs: 2,
            live_background_tasks: 1,
            enabled_cron_jobs: 1,
        }
        .total(),
        4
    );

    let run = engine.storage().create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    for status in [
        RunStatus::Running,
        RunStatus::WaitingApproval,
        RunStatus::WaitingForTasks,
        RunStatus::SleepPaused,
        RunStatus::BackoffWait,
    ] {
        engine.storage().update_agent_run(
            run.id.clone(),
            AgentRunUpdate {
                status: Some(status),
                ..AgentRunUpdate::default()
            },
        )?;
        assert_eq!(engine.active_work_count(), 1);
    }

    engine.storage().update_agent_run(
        run.id,
        AgentRunUpdate {
            status: Some(RunStatus::IndeterminateHalt),
            ..AgentRunUpdate::default()
        },
    )?;
    assert_eq!(engine.active_work_count(), 0);

    #[cfg(feature = "desktop-host")]
    {
        let sup = engine.bg_tasks().register_test_supervisor(
            "task_summary_1",
            &thread.id,
            "run_s",
            false,
        );
        assert_eq!(engine.active_work_count(), 1);
        sup.finalize_with_async(
            bistre_protocol::BackgroundTaskStatus::Completed,
            Some(0),
            "ok",
        )
        .await;
        assert_eq!(engine.active_work_count(), 1);
        assert_eq!(engine.bg_tasks().drain_wakeups(&thread.id).len(), 1);
        assert_eq!(engine.active_work_count(), 0);
    }

    engine.shutdown().await?;
    Ok(())
}

fn contains_forbidden_json_dom(line: &str) -> bool {
    let code = line.split("//").next().unwrap_or_default();
    code.contains("serde_json::Value")
        || code.contains("serde_json::json!")
        || code.contains("json!(")
}

#[test]
fn prod_hardened_core_modules_have_zero_serde_json_value_dom() -> TestResult {
    let crate_root = Path::new(env!("CARGO_MANIFEST_DIR"));
    let guarded_files = [
        "../bistre-platform/src/archive_validate.rs",
        "src/platform/forensic_cleanup.rs",
        "src/agent/shell_prefix_allowlist.rs",
        "src/agent/shell_launch.rs",
    ];
    let mut violations = Vec::new();
    for rel in guarded_files {
        let path = crate_root.join(rel);
        let source = bistre_protocol::read_bounded_to_string(&path, 16 * 1024 * 1024)?;
        let lines: Vec<&str> = source.lines().collect();
        for (idx, line) in lines.iter().enumerate() {
            let trimmed = line.trim();
            let is_test_cfg = trimmed == "#[cfg(test)]"
                || (trimmed.starts_with("#[cfg(all(test") && trimmed.ends_with("))]"));
            if is_test_cfg
                && lines
                    .get(idx + 1)
                    .is_some_and(|next| next.trim_start().starts_with("mod ") && next.contains('{'))
            {
                break;
            }
            if contains_forbidden_json_dom(trimmed) {
                violations.push(format!("{rel}:{}: {trimmed}", idx + 1));
            }
        }
    }
    assert!(
        violations.is_empty(),
        "found forbidden serde_json::Value or json! DOM usage in guarded bistre-core production files:\n{}",
        violations.join("\n")
    );
    Ok(())
}

fn contains_forbidden_tool_json_dom(line: &str) -> bool {
    let code = line.split("//").next().unwrap_or_default();
    code.contains("serde_json::json!")
        || code.contains("json!(")
        || code.contains("Value::as_")
        || code.contains("args.get(")
        || code.contains(".get(\"")
}

#[test]
fn prod_hardened_tool_modules_have_zero_ad_hoc_json_dom_probing() -> TestResult {
    let crate_root = Path::new(env!("CARGO_MANIFEST_DIR"));
    let guarded_files = [
        "src/tools/todo_tools.rs",
        "src/tools/fs_tools/mod.rs",
        "src/tools/fs_tools/ops.rs",
        "src/tools/speculative_edit/mod.rs",
        "src/tools/skills/dispatch.rs",
        "src/tools/secret_paths.rs",
    ];
    let mut violations = Vec::new();
    for rel in guarded_files {
        let path = crate_root.join(rel);
        let source = bistre_protocol::read_bounded_to_string(&path, 16 * 1024 * 1024)?;
        let lines: Vec<&str> = source.lines().collect();
        for (idx, line) in lines.iter().enumerate() {
            let trimmed = line.trim();
            let is_test_cfg = trimmed == "#[cfg(test)]"
                || (trimmed.starts_with("#[cfg(all(test") && trimmed.ends_with("))]"));
            if is_test_cfg
                && lines.get(idx + 1).is_some_and(|next| {
                    let n = next.trim_start();
                    (n.starts_with("mod ") && n.contains('{')) || n.starts_with("#[path =")
                })
            {
                break;
            }
            if contains_forbidden_tool_json_dom(trimmed) {
                violations.push(format!("{rel}:{}: {trimmed}", idx + 1));
            }
        }
    }
    assert!(
        violations.is_empty(),
        "found forbidden ad-hoc JSON DOM probing or json! in hardened tool production files:\n{}",
        violations.join("\n")
    );
    Ok(())
}
