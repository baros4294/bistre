use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};

use bistre_protocol::{
    AppSettings, DiagnosticKey, EngineEvent, MoneyMicros, NodeRole, ProviderDialect,
    ProviderProfile, ThreadMode, ToolApprovalDecision, TrustPreset, UnattendedPolicy,
};
use bistre_storage::CreateAgentRunParams;
use serde_json::json;
use tempfile::tempdir;
use tokio::sync::Notify;

use super::{HelperContext, SubagentMode, allowed_tools_for_subagent, dispatch_spawn_subagent};
use crate::agent::RunApprovalPolicy;
use crate::agent_tools::{ActiveToolCatalog, ToolPermission, resolve_active_tool_catalog};
use crate::credentials::KeyRing;
use crate::registry::{CatalogEntry, ModelExtras, ModelRates};
use crate::test_support::{MockServer, Scripted};

type TestResult = Result<(), Box<dyn std::error::Error>>;

const TEST_MODEL: &str = "test-chat-model";

fn tool_turn(call_id: &str, name: &str, args: &serde_json::Value) -> Scripted {
    let item = json!({
        "type": "response.output_item.added",
        "item": {
            "type": "function_call",
            "call_id": call_id,
            "name": name,
            "arguments": args.to_string(),
        }
    });
    Scripted::sse(format!(
        "data: {item}\n\ndata: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"resp_{call_id}\",\"usage\":{{\"input_tokens\":10,\"output_tokens\":5}}}}}}\n\n"
    ))
}

fn text_turn(text: &str) -> Scripted {
    let delta = json!({ "type": "response.output_text.delta", "delta": text });
    Scripted::sse(format!(
        "data: {delta}\n\ndata: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"resp_done\",\"usage\":{{\"input_tokens\":8,\"output_tokens\":4}}}}}}\n\n"
    ))
}

struct SubagentFixture {
    _dir: tempfile::TempDir,
    ws: PathBuf,
    engine: Arc<crate::InProcessEngine>,
    thread_id: String,
    run_id: String,
    provider: ProviderProfile,
}

impl SubagentFixture {
    async fn open(
        server: &MockServer,
        paid_host: Option<&str>,
    ) -> Result<Self, Box<dyn std::error::Error>> {
        let dir = tempdir()?;
        let ws = dir.path().join("workspace");
        std::fs::create_dir_all(&ws)?;
        bistre_protocol::atomic_write_bytes(&ws.join("note.txt"), b"hello world\n")?;

        let (engine, base_url) = if let Some(host) = paid_host {
            let addr: std::net::SocketAddr = server.base().trim_start_matches("http://").parse()?;
            let http = crate::http_clients::provider_client_resolving(host, addr)?;
            let engine = crate::InProcessEngine::open_for_test(dir.path(), http)?;
            (engine, format!("http://{host}:{}/v1", addr.port()))
        } else {
            let engine = crate::InProcessEngine::open(
                dir.path(),
                Some(bistre_crypto::VaultKey::from_slice(&[9_u8; 32])?),
            )?;
            (engine, format!("{}/v1", server.base()))
        };

        engine
            .set_kv_meta(
                "agent.workspace_root".to_owned(),
                ws.to_string_lossy().into_owned(),
            )
            .await?;
        let provider = engine
            .create_provider(
                "Mock".to_owned(),
                ProviderDialect::OpenAi,
                base_url,
                TEST_MODEL.to_owned(),
                "openai".to_owned(),
                String::new(),
                Some("sk-test".to_owned()),
            )
            .await?;
        engine
            .set_kv_meta(
                format!("provider.adv:{}", provider.id),
                r#"{"allowInsecureHttp":true}"#.to_owned(),
            )
            .await?;
        let thread =
            engine
                .storage
                .create_thread(None, "subagent-test", ThreadMode::Act, None, None)?;
        let run = engine.storage.create_agent_run(CreateAgentRunParams {
            thread_id: thread.id.clone(),
            parent_run_id: None,
            root_node_id: None,
            mode: ThreadMode::Act,
            max_steps: 12,
            unattended_policy: UnattendedPolicy::PauseAndNotify,
            worktree_path: None,
        })?;
        Ok(Self {
            _dir: dir,
            ws,
            engine,
            thread_id: thread.id,
            run_id: run.id,
            provider,
        })
    }

    async fn run_worker(
        &self,
        catalog: &ActiveToolCatalog,
        cancel_flag: &Arc<crate::providers::AtomicStopSignal>,
        run_policy: &RunApprovalPolicy,
    ) -> bistre_protocol::BistreResult<crate::tools::ToolExecutionOutput> {
        let wake = Arc::new(Notify::new());
        let services = self.engine.stream_services(&wake)?;
        let mut minted_catalog = catalog.clone();
        if minted_catalog.capability_token.is_none() {
            minted_catalog.capability_token = Some(services.broker.mint_turn_capability(
                &self.engine.storage,
                &minted_catalog,
                &self.thread_id,
                &self.run_id,
                "turn:subagent".to_owned(),
                services.now_unix_ms(),
            )?);
        }
        let keys = KeyRing::new(vec![zeroize::Zeroizing::new("sk-test".to_owned())]);
        let helper = HelperContext {
            provider: &self.provider,
            keys: &keys,
            model: TEST_MODEL,
            cancel_flag,
            approval_stop_flag: cancel_flag,
            run_policy,
            run_stepper: None,
        };
        dispatch_spawn_subagent(
            &self.engine.storage,
            &services,
            &minted_catalog,
            &helper,
            &self.engine.events_tx,
            &self.thread_id,
            &self.run_id,
            &json!({ "task": "apply requested change", "mode": "worker" }),
        )
        .await
    }

    fn executing_state(&self) -> crate::engine::run_machine::RunMachineState {
        let mut state = crate::engine::run_machine::RunMachineState::new(
            crate::engine::run_machine::RunMachineConfig {
                run_id: self.run_id.clone(),
                thread_id: self.thread_id.clone(),
                kind: crate::engine::run_machine::RunKind::Primary,
                max_steps: 12,
                max_transport_retries: 2,
                max_consecutive_tool_failures: 3,
            },
        );
        state.phase = crate::engine::run_machine::RunPhase::ExecutingTools;
        state.status = bistre_protocol::RunStatus::Running;
        state
    }
}

#[test]
fn edit_off_excludes_edit_and_write_and_read_only_modes_stay_read_only() {
    let mut catalog = ActiveToolCatalog::default();
    catalog
        .permissions
        .insert("edit".to_owned(), ToolPermission::Off);

    let worker = allowed_tools_for_subagent(SubagentMode::Worker, ThreadMode::Act, &catalog);
    assert!(!worker.contains(&"edit".to_owned()));
    assert!(!worker.contains(&"write".to_owned()));
    assert!(worker.contains(&"read".to_owned()));
    assert!(worker.contains(&"shell".to_owned()));

    let explore = allowed_tools_for_subagent(SubagentMode::Explore, ThreadMode::Act, &catalog);
    let verifier = allowed_tools_for_subagent(SubagentMode::Verifier, ThreadMode::Act, &catalog);
    let plan = allowed_tools_for_subagent(SubagentMode::Worker, ThreadMode::Plan, &catalog);
    for tools in [&explore, &verifier, &plan] {
        assert_eq!(tools, &["read", "grep", "glob", "diff"]);
    }

    let unreadable = ActiveToolCatalog {
        policy_unreadable: true,
        ..ActiveToolCatalog::default()
    };
    let restricted = allowed_tools_for_subagent(SubagentMode::Worker, ThreadMode::Act, &unreadable);
    assert_eq!(restricted, ["read", "grep", "glob", "diff"]);
}

#[tokio::test]
async fn worker_subagent_strict_ask_triggers_approval_and_unattended_skip_denies() -> TestResult {
    let server = MockServer::start(vec![
        tool_turn(
            "sub_1",
            "write",
            &json!({ "path": "approved.txt", "content": "ok\n" }),
        ),
        text_turn("wrote approved"),
        tool_turn(
            "sub_2",
            "write",
            &json!({ "path": "skipped.txt", "content": "nope\n" }),
        ),
        text_turn("could not write"),
    ])
    .await?;
    let fx = SubagentFixture::open(&server, None).await?;
    fx.engine.storage.save_settings(AppSettings {
        trust_preset: TrustPreset::Strict,
        ..AppSettings::default()
    })?;
    fx.engine
        .set_kv_meta(
            "agent.tool_permissions".to_owned(),
            r#"{"edit":"ask","shell":"ask"}"#.to_owned(),
        )
        .await?;
    let catalog = resolve_active_tool_catalog(&fx.engine.storage, None, ThreadMode::Act)?;
    let cancel_flag = Arc::new(crate::providers::AtomicStopSignal::new());
    let mut rx = fx.engine.subscribe_events();

    let engine_for_approver = Arc::clone(&fx.engine);
    let expected_ws = fx.ws.clone();
    let approver = crate::task_spawn::spawn_erased_value(async move {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
        while let Ok(Ok(ev)) = tokio::time::timeout_at(deadline, rx.recv()).await {
            if let EngineEvent::ToolApprovalRequested {
                thread_id,
                run_id,
                call_id,
                tool_name,
                ..
            } = ev
            {
                assert_eq!(tool_name, "write");
                assert!(std::fs::symlink_metadata(expected_ws.join("approved.txt")).is_err());
                let delivered = engine_for_approver
                    .respond_tool_approval(
                        thread_id,
                        run_id,
                        call_id,
                        ToolApprovalDecision::ApproveOnce.into(),
                    )
                    .await;
                return delivered.is_ok_and(|ok| ok);
            }
        }
        false
    });

    let out = fx
        .run_worker(&catalog, &cancel_flag, &RunApprovalPolicy::INTERACTIVE)
        .await?;
    assert!(approver.await?);
    assert!(out.ok);
    assert_eq!(std::fs::read_to_string(fx.ws.join("approved.txt"))?, "ok\n");
    assert_eq!(fx.engine.pending_tool_approvals().await?.len(), 0);
    let nodes = fx.engine.storage.list_nodes(&fx.thread_id)?;
    assert!(!nodes.iter().any(|n| n.role == NodeRole::Tool));

    let skip_policy = RunApprovalPolicy {
        policy: UnattendedPolicy::DenyTier2AndContinue,
        sandbox: None,
    };
    let out_skip = fx.run_worker(&catalog, &cancel_flag, &skip_policy).await?;
    assert!(out_skip.ok);
    assert!(std::fs::symlink_metadata(fx.ws.join("skipped.txt")).is_err());
    assert_eq!(fx.engine.pending_tool_approvals().await?.len(), 0);
    assert_eq!(server.finish().await.len(), 4);
    Ok(())
}

#[tokio::test]
async fn pre_tool_use_workspace_hook_blocks_subagent_tool_call() -> TestResult {
    let server = MockServer::start(vec![
        tool_turn(
            "sub_h1",
            "write",
            &json!({ "path": "blocked.txt", "content": "nope\n" }),
        ),
        text_turn("blocked by hook"),
    ])
    .await?;
    let fx = SubagentFixture::open(&server, None).await?;
    let hooks_dir = fx.ws.join(".bistre");
    std::fs::create_dir_all(&hooks_dir)?;
    let hook_cmd = if cfg!(windows) {
        "echo hook_denied & exit /b 2"
    } else {
        "echo hook_denied >&2; exit 2"
    };
    let hooks_json = json!([{
        "event": "pre_tool_use",
        "command": hook_cmd,
        "tool_filter": "write",
        "timeout_secs": 5
    }]);
    bistre_protocol::atomic_write_bytes(
        &hooks_dir.join("hooks.json"),
        serde_json::to_string(&hooks_json)?.as_bytes(),
    )?;
    let ws_str = fx.ws.to_string_lossy().into_owned();
    let status = fx
        .engine
        .workspace_hooks_status(ws_str.clone())
        .await?
        .ok_or("hooks file should exist")?;
    fx.engine
        .approve_workspace_hooks(ws_str, status.digest)
        .await?;

    fx.engine.storage.save_settings(AppSettings {
        trust_preset: TrustPreset::UnchainedSandbox,
        ..AppSettings::default()
    })?;
    let mut catalog = resolve_active_tool_catalog(&fx.engine.storage, None, ThreadMode::Act)?;
    catalog.hook_roots = vec![fx.ws.clone()];
    let cancel_flag = Arc::new(crate::providers::AtomicStopSignal::new());
    let out = fx
        .run_worker(&catalog, &cancel_flag, &RunApprovalPolicy::INTERACTIVE)
        .await?;
    assert!(out.ok);
    assert!(std::fs::symlink_metadata(fx.ws.join("blocked.txt")).is_err());
    let requests = server.finish().await;
    assert_eq!(requests.len(), 2);
    let second_body = requests
        .get(1)
        .ok_or("missing second request")?
        .body_json()?
        .to_string();
    assert!(second_body.contains("blocked"));
    Ok(())
}

#[tokio::test]
async fn daily_wallet_ceiling_zero_halts_subagent_before_llm_request() -> TestResult {
    let server = MockServer::start(vec![text_turn("should never be called")]).await?;
    let fx = SubagentFixture::open(&server, Some("paid.test")).await?;
    fx.engine.pricing().publish(vec![CatalogEntry {
        namespace: None,
        id: TEST_MODEL.to_owned(),
        rates: ModelRates {
            input_per_mtok: 1_000_000_000,
            output_per_mtok: 2_000_000_000,
            ..ModelRates::default()
        },
        extras: ModelExtras::default(),
    }]);
    fx.engine.storage.save_settings(AppSettings {
        wallet_daily_ceiling_micros: Some(MoneyMicros::ZERO),
        ..AppSettings::default()
    })?;
    let catalog = resolve_active_tool_catalog(&fx.engine.storage, None, ThreadMode::Act)?;
    let cancel_flag = Arc::new(crate::providers::AtomicStopSignal::new());
    let err = fx
        .run_worker(&catalog, &cancel_flag, &RunApprovalPolicy::INTERACTIVE)
        .await
        .err()
        .ok_or("expected wallet ceiling error")?;
    assert_eq!(err.key, DiagnosticKey::WalletCeilingExceeded);
    assert_eq!(server.finish().await.len(), 0);
    Ok(())
}

#[tokio::test]
async fn cancelling_during_subagent_shell_sleep_aborts_promptly() -> TestResult {
    let sleep_cmd = if cfg!(windows) {
        "ping -n 30 127.0.0.1 >nul"
    } else {
        "sleep 30"
    };
    let server = MockServer::start(vec![
        tool_turn(
            "sub_shell",
            "shell",
            &json!({ "command": sleep_cmd, "timeout_secs": 60 }),
        ),
        text_turn("should not reach"),
    ])
    .await?;
    let fx = SubagentFixture::open(&server, None).await?;
    fx.engine.storage.save_settings(AppSettings {
        trust_preset: TrustPreset::UnchainedSandbox,
        ..AppSettings::default()
    })?;
    let catalog = resolve_active_tool_catalog(&fx.engine.storage, None, ThreadMode::Act)?;
    let cancel_flag = Arc::new(crate::providers::AtomicStopSignal::new());
    let cancel_clone = Arc::clone(&cancel_flag);
    let canceller = crate::task_spawn::spawn_erased(async move {
        tokio::time::sleep(Duration::from_millis(250)).await;
        crate::providers::trigger_cancel(&cancel_clone);
    });
    let started = Instant::now();
    let res = fx
        .run_worker(&catalog, &cancel_flag, &RunApprovalPolicy::INTERACTIVE)
        .await;
    let elapsed = started.elapsed();
    canceller.await?;
    let err = res.err().ok_or("expected cancellation error")?;
    assert_eq!(err.detail_code.as_deref(), Some("subagent_cancelled"));
    assert!(
        elapsed < Duration::from_secs(5),
        "cancellation took too long: {elapsed:?}"
    );
    assert_eq!(server.finish().await.len(), 1);
    Ok(())
}

#[tokio::test]
async fn approval_wait_timeout_cleans_up_pending_approval_and_restores_running() -> TestResult {
    let server = MockServer::start(vec![
        tool_turn(
            "sub_timeout_1",
            "write",
            &json!({ "path": "never.txt", "content": "nope\n" }),
        ),
        text_turn("unreachable"),
    ])
    .await?;
    let fx = SubagentFixture::open(&server, None).await?;
    fx.engine.storage.save_settings(AppSettings {
        trust_preset: TrustPreset::Strict,
        ..AppSettings::default()
    })?;
    let mut catalog = resolve_active_tool_catalog(&fx.engine.storage, None, ThreadMode::Act)?;
    let cancel_flag = Arc::new(crate::providers::AtomicStopSignal::new());
    let wake = Arc::new(Notify::new());
    let services = fx.engine.stream_services(&wake)?;
    catalog.capability_token = Some(services.broker.mint_turn_capability(
        &fx.engine.storage,
        &catalog,
        &fx.thread_id,
        &fx.run_id,
        "turn:subagent-approval-timeout".to_owned(),
        services.now_unix_ms(),
    )?);
    let keys = KeyRing::new(vec![zeroize::Zeroizing::new("sk-test".to_owned())]);
    let helper = HelperContext {
        provider: &fx.provider,
        keys: &keys,
        model: TEST_MODEL,
        cancel_flag: &cancel_flag,
        approval_stop_flag: &cancel_flag,
        run_policy: &RunApprovalPolicy::INTERACTIVE,
        run_stepper: None,
    };

    let res = super::dispatch_spawn_subagent_with_timeout(
        &fx.engine.storage,
        &services,
        &catalog,
        &helper,
        &fx.engine.events_tx,
        &fx.thread_id,
        &fx.run_id,
        &json!({ "task": "write file", "mode": "worker" }),
        Duration::from_millis(150),
    )
    .await;
    let err = res.err().ok_or("expected subagent timeout")?;
    assert_eq!(err.detail_code.as_deref(), Some("subagent_timeout"));
    assert_eq!(fx.engine.pending_tool_approvals().await?.len(), 0);
    let run = fx
        .engine
        .storage
        .get_agent_run(&fx.run_id)?
        .ok_or("missing agent run")?;
    assert_eq!(run.status, bistre_protocol::RunStatus::Running);
    assert!(std::fs::symlink_metadata(fx.ws.join("never.txt")).is_err());
    Ok(())
}

#[tokio::test]
async fn subagent_spills_oversized_tool_output_before_appending_to_history() -> TestResult {
    let server = MockServer::start(vec![
        tool_turn(
            "sub_big_read",
            "read",
            &json!({ "path": "huge.txt", "start_line": 1, "end_line": 2000 }),
        ),
        text_turn("summarized huge file"),
    ])
    .await?;
    let fx = SubagentFixture::open(&server, None).await?;
    let big_body = format!(
        "SUBAGENT_HEAD\n{}\nSUBAGENT_TAIL\n",
        "0123456789abcdef0123456789abcdef\n".repeat(1200)
    );
    bistre_protocol::atomic_write_bytes(&fx.ws.join("huge.txt"), big_body.as_bytes())?;
    fx.engine.storage.save_settings(AppSettings {
        trust_preset: TrustPreset::UnchainedSandbox,
        ..AppSettings::default()
    })?;
    let catalog = resolve_active_tool_catalog(&fx.engine.storage, None, ThreadMode::Act)?;
    let cancel_flag = Arc::new(crate::providers::AtomicStopSignal::new());
    let out = fx
        .run_worker(&catalog, &cancel_flag, &RunApprovalPolicy::INTERACTIVE)
        .await?;
    assert!(out.ok);
    let requests = server.finish().await;
    assert_eq!(requests.len(), 2);
    let second_body = requests
        .get(1)
        .ok_or("missing second request")?
        .body_json()?
        .to_string();
    assert!(second_body.contains("tool output spilled:"));
    assert!(second_body.contains("blob:"));
    assert!(second_body.len() < crate::agent_tools::TOOL_OUTPUT_SPILL_BYTES);
    Ok(())
}

#[tokio::test]
async fn cancelled_subagent_stream_returns_cancelled_error() -> TestResult {
    let sent = Arc::new(Notify::new());
    let delta = json!({ "type": "response.output_text.delta", "delta": "partial reply" });
    let server = MockServer::start(vec![
        Scripted::sse(format!("data: {delta}\n\n")).notify_on_sent(Arc::clone(&sent)),
    ])
    .await?;
    let fx = SubagentFixture::open(&server, None).await?;
    let catalog = resolve_active_tool_catalog(&fx.engine.storage, None, ThreadMode::Act)?;
    let cancel_flag = Arc::new(crate::providers::AtomicStopSignal::new());
    let cancel_clone = Arc::clone(&cancel_flag);
    let canceller = crate::task_spawn::spawn_erased(async move {
        sent.notified().await;
        crate::providers::trigger_cancel(&cancel_clone);
    });
    let res = fx
        .run_worker(&catalog, &cancel_flag, &RunApprovalPolicy::INTERACTIVE)
        .await;
    canceller.await?;
    let err = res.err().ok_or("expected cancelled subagent error")?;
    assert_eq!(err.detail_code.as_deref(), Some("subagent_cancelled"));
    assert_eq!(server.finish().await.len(), 1);
    Ok(())
}

#[tokio::test]
async fn subagent_shell_timeout_kills_child() -> TestResult {
    let sleep_cmd = if cfg!(windows) {
        "ping -n 30 127.0.0.1 >nul"
    } else {
        "sleep 30"
    };
    let server = MockServer::start(vec![
        tool_turn(
            "sub_shell_to",
            "shell",
            &json!({ "command": sleep_cmd, "timeout_secs": 60 }),
        ),
        text_turn("unreachable"),
    ])
    .await?;
    let fx = SubagentFixture::open(&server, None).await?;
    fx.engine.storage.save_settings(AppSettings {
        trust_preset: TrustPreset::UnchainedSandbox,
        ..AppSettings::default()
    })?;
    let mut catalog = resolve_active_tool_catalog(&fx.engine.storage, None, ThreadMode::Act)?;
    let parent_cancel = Arc::new(crate::providers::AtomicStopSignal::new());
    let wake = Arc::new(Notify::new());
    let services = fx.engine.stream_services(&wake)?;
    catalog.capability_token = Some(services.broker.mint_turn_capability(
        &fx.engine.storage,
        &catalog,
        &fx.thread_id,
        &fx.run_id,
        "turn:subagent-shell-timeout".to_owned(),
        services.now_unix_ms(),
    )?);
    let keys = KeyRing::new(vec![zeroize::Zeroizing::new("sk-test".to_owned())]);
    let helper = HelperContext {
        provider: &fx.provider,
        keys: &keys,
        model: TEST_MODEL,
        cancel_flag: &parent_cancel,
        approval_stop_flag: &parent_cancel,
        run_policy: &RunApprovalPolicy::INTERACTIVE,
        run_stepper: None,
    };

    let res = super::dispatch_spawn_subagent_with_timeout(
        &fx.engine.storage,
        &services,
        &catalog,
        &helper,
        &fx.engine.events_tx,
        &fx.thread_id,
        &fx.run_id,
        &json!({ "task": "run sleep command", "mode": "worker" }),
        Duration::from_millis(350),
    )
    .await;
    let err = res.err().ok_or("expected subagent timeout error")?;
    assert_eq!(err.detail_code.as_deref(), Some("subagent_timeout"));
    assert!(!parent_cancel.is_stopped());
    if let Some(bg) = fx.engine.bg_tasks_if_init() {
        assert!(bg.wait_supervisors_idle(Duration::from_secs(5)).await);
    }
    assert_eq!(
        fx.engine
            .bg_tasks_if_init()
            .map_or(0, |bg| bg.active_task_count()),
        0
    );
    assert_eq!(server.finish().await.len(), 1);
    Ok(())
}

fn spawn_stop_on_child_tool(
    engine: Arc<crate::InProcessEngine>,
    stop_tool: &'static str,
) -> crate::task_spawn::ErasedJoinHandle<bool> {
    let mut rx = engine.subscribe_events();
    crate::task_spawn::spawn_erased_value(async move {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
        while let Ok(Ok(ev)) = tokio::time::timeout_at(deadline, rx.recv()).await {
            if let EngineEvent::ToolApprovalRequested {
                thread_id,
                run_id,
                call_id,
                tool_name,
                ..
            } = ev
            {
                let decision = if tool_name == stop_tool {
                    ToolApprovalDecision::Stop
                } else {
                    ToolApprovalDecision::ApproveOnce
                };
                let sent = engine
                    .respond_tool_approval(thread_id, run_id, call_id, decision.into())
                    .await;
                if tool_name == stop_tool {
                    return sent.is_ok_and(|ok| ok);
                }
            }
        }
        false
    })
}

fn batch_call(
    call_id: &str,
    name: &str,
    args: &serde_json::Value,
) -> crate::replay_policy::StoredToolCall {
    crate::replay_policy::StoredToolCall {
        call_id: call_id.to_owned(),
        name: name.to_owned(),
        arguments_json: args.to_string(),
        thought_signature: None,
    }
}

#[tokio::test]
async fn worker_approval_stop_halts_parent_batch() -> TestResult {
    let server = MockServer::start(vec![
        tool_turn(
            "sub_stop_1",
            "write",
            &json!({ "path": "stopped.txt", "content": "nope\n" }),
        ),
        text_turn("unreachable"),
    ])
    .await?;
    let fx = SubagentFixture::open(&server, None).await?;
    fx.engine.storage.save_settings(AppSettings {
        trust_preset: TrustPreset::Strict,
        ..AppSettings::default()
    })?;
    let assistant = fx.engine.storage.append_node(
        fx.thread_id.clone(),
        None,
        NodeRole::Assistant,
        "running tools".to_owned(),
        None,
    )?;
    let mut catalog = resolve_active_tool_catalog(&fx.engine.storage, None, ThreadMode::Act)?;
    let parent_cancel = Arc::new(crate::providers::AtomicStopSignal::new());
    let wake = Arc::new(Notify::new());
    let services = fx.engine.stream_services(&wake)?;
    catalog.capability_token = Some(services.broker.mint_turn_capability(
        &fx.engine.storage,
        &catalog,
        &fx.thread_id,
        &fx.run_id,
        "turn:worker-approval-stop".to_owned(),
        services.now_unix_ms(),
    )?);
    let keys = KeyRing::new(vec![zeroize::Zeroizing::new("sk-test".to_owned())]);
    let approver = spawn_stop_on_child_tool(Arc::clone(&fx.engine), "write");
    let calls = vec![
        batch_call(
            "parent_sub",
            "spawn_subagent",
            &json!({ "task": "write file", "mode": "worker" }),
        ),
        batch_call("parent_read", "read", &json!({ "path": "note.txt" })),
    ];
    let mut state = fx.executing_state();
    let mut step_seq = 0_u32;
    let (batch, deferred) = {
        let stepper = crate::engine::run_machine::interpreter::LiveRunStepper::new(
            &fx.engine.storage,
            &fx.engine.events_tx,
            &fx.thread_id,
            &fx.run_id,
            &mut state,
        );
        let helper = HelperContext {
            provider: &fx.provider,
            keys: &keys,
            model: TEST_MODEL,
            cancel_flag: &parent_cancel,
            approval_stop_flag: &parent_cancel,
            run_policy: &RunApprovalPolicy::INTERACTIVE,
            run_stepper: Some(&stepper),
        };
        let batch = crate::agent_tools::execute_tool_batch(
            &fx.engine.storage,
            &services,
            &fx.engine.events_tx,
            &parent_cancel,
            &catalog,
            &fx.thread_id,
            &fx.run_id,
            &assistant.id,
            &mut step_seq,
            &calls,
            &helper,
            &RunApprovalPolicy::INTERACTIVE,
            None,
        )
        .await;
        (batch, stepper.take_deferred_finalize())
    };
    assert!(approver.await?);
    assert!(parent_cancel.is_stopped());
    assert!(batch.cancelled);
    assert_eq!(
        state.phase,
        crate::engine::run_machine::RunPhase::Finalizing
    );
    let Some(crate::engine::run_machine::RunEffect::FinalizeRun {
        final_status,
        error_key,
        step_index,
        total_cost,
    }) = deferred
    else {
        return Err("expected deferred FinalizeRun".into());
    };
    assert_eq!(final_status, bistre_protocol::RunStatus::Cancelled);
    crate::turn_context::finish_run(
        &fx.engine.storage,
        &fx.engine.events_tx,
        &fx.thread_id,
        &fx.run_id,
        final_status,
        error_key,
        step_index,
        total_cost,
    );
    let run = fx
        .engine
        .storage
        .get_agent_run(&fx.run_id)?
        .ok_or("missing agent run")?;
    assert_eq!(run.status, bistre_protocol::RunStatus::Cancelled);
    let steps = fx.engine.storage.list_run_steps(&fx.run_id)?;
    assert_eq!(steps.len(), 1);
    assert_eq!(
        steps.first().map(|s| s.tool_name.as_str()),
        Some("spawn_subagent")
    );
    let nodes = fx.engine.storage.list_nodes(&fx.thread_id)?;
    let tool_nodes: Vec<&str> = nodes
        .iter()
        .filter(|n| n.role == NodeRole::Tool)
        .map(|n| n.content.as_str())
        .collect();
    assert_eq!(tool_nodes.len(), 2);
    assert!(
        tool_nodes
            .get(1)
            .is_some_and(|c| c.contains("Cancelled by user before tool execution."))
    );
    assert!(std::fs::symlink_metadata(fx.ws.join("stopped.txt")).is_err());
    Ok(())
}

#[tokio::test]
async fn subagent_approval_timeout_keeps_parent_running() -> TestResult {
    let server = MockServer::start(vec![
        tool_turn(
            "sub_to_live",
            "write",
            &json!({ "path": "never_live.txt", "content": "nope\n" }),
        ),
        text_turn("unreachable"),
    ])
    .await?;
    let fx = SubagentFixture::open(&server, None).await?;
    fx.engine.storage.save_settings(AppSettings {
        trust_preset: TrustPreset::Strict,
        ..AppSettings::default()
    })?;
    let mut catalog = resolve_active_tool_catalog(&fx.engine.storage, None, ThreadMode::Act)?;
    let parent_cancel = Arc::new(crate::providers::AtomicStopSignal::new());
    let wake = Arc::new(Notify::new());
    let services = fx.engine.stream_services(&wake)?;
    catalog.capability_token = Some(services.broker.mint_turn_capability(
        &fx.engine.storage,
        &catalog,
        &fx.thread_id,
        &fx.run_id,
        "turn:subagent-approval-timeout".to_owned(),
        services.now_unix_ms(),
    )?);
    let keys = KeyRing::new(vec![zeroize::Zeroizing::new("sk-test".to_owned())]);
    let mut state = fx.executing_state();
    let (res, deferred) = {
        let stepper = crate::engine::run_machine::interpreter::LiveRunStepper::new(
            &fx.engine.storage,
            &fx.engine.events_tx,
            &fx.thread_id,
            &fx.run_id,
            &mut state,
        );
        let helper = HelperContext {
            provider: &fx.provider,
            keys: &keys,
            model: TEST_MODEL,
            cancel_flag: &parent_cancel,
            approval_stop_flag: &parent_cancel,
            run_policy: &RunApprovalPolicy::INTERACTIVE,
            run_stepper: Some(&stepper),
        };
        let res = super::dispatch_spawn_subagent_with_timeout(
            &fx.engine.storage,
            &services,
            &catalog,
            &helper,
            &fx.engine.events_tx,
            &fx.thread_id,
            &fx.run_id,
            &json!({ "task": "write file", "mode": "worker" }),
            Duration::from_millis(150),
        )
        .await;
        (res, stepper.take_deferred_finalize())
    };
    let err = res.err().ok_or("expected subagent timeout")?;
    assert_eq!(err.detail_code.as_deref(), Some("subagent_timeout"));
    assert!(!parent_cancel.is_stopped());
    assert!(deferred.is_none());
    assert_eq!(
        state.phase,
        crate::engine::run_machine::RunPhase::ExecutingTools
    );
    assert_eq!(state.status, bistre_protocol::RunStatus::Running);
    assert_eq!(fx.engine.pending_tool_approvals().await?.len(), 0);
    let run = fx
        .engine
        .storage
        .get_agent_run(&fx.run_id)?
        .ok_or("missing agent run")?;
    assert_eq!(run.status, bistre_protocol::RunStatus::Running);
    Ok(())
}

#[tokio::test]
async fn subagent_capability_narrowing_blocks_widening_and_rejects_missing_parent_token()
-> TestResult {
    let server = MockServer::start(vec![text_turn("never called")]).await?;
    let fx = SubagentFixture::open(&server, None).await?;
    fx.engine.storage.save_settings(AppSettings {
        wallet_daily_ceiling_micros: Some(MoneyMicros::from_micros(5_000)),
        ..AppSettings::default()
    })?;
    let sub_dir = fx.ws.join("sub");
    std::fs::create_dir_all(&sub_dir)?;
    let wake = Arc::new(Notify::new());
    let services = fx.engine.stream_services(&wake)?;
    let mut parent_catalog =
        resolve_active_tool_catalog(&fx.engine.storage, None, ThreadMode::Act)?;
    let parent_token = services.broker.mint_turn_capability(
        &fx.engine.storage,
        &parent_catalog,
        &fx.thread_id,
        &fx.run_id,
        "turn:parent".to_owned(),
        services.now_unix_ms(),
    )?;
    parent_catalog.capability_token = Some(parent_token.clone());

    let allowed =
        allowed_tools_for_subagent(SubagentMode::Explore, ThreadMode::Act, &parent_catalog);
    let child_token = super::narrow_subagent_capability(
        &services,
        &parent_catalog,
        SubagentMode::Explore,
        "sub-1",
        &allowed,
        &json!({ "workspace_subpath": "sub", "max_spend_micros": 2_000 }),
        Duration::from_secs(30),
    )?;
    let child_verified = services
        .broker
        .authority()
        .verify(&child_token, services.now_unix_ms())?;
    assert!(child_verified.claims().read_only);
    assert_eq!(
        child_verified.claims().network_hosts,
        bistre_protocol::NetworkHostScope::DenyAll
    );
    assert_eq!(
        child_verified.claims().spend_budget_micros,
        Some(MoneyMicros::from_micros(2_000))
    );
    assert!(child_verified.claims().expires_at_ms <= parent_token.claims().expires_at_ms);
    assert!(
        child_verified
            .check_workspace_path(&sub_dir, "a.txt")
            .is_ok()
    );
    assert!(
        child_verified
            .check_workspace_path(&fx.ws, "root.txt")
            .is_err()
    );

    // Attempting to escape parent workspace root or widen spend budget must fail closed.
    let escape_err = super::narrow_subagent_capability(
        &services,
        &parent_catalog,
        SubagentMode::Explore,
        "sub-2",
        &allowed,
        &json!({ "workspace_subpath": "../outside" }),
        Duration::from_secs(30),
    );
    assert!(escape_err.is_err());
    let budget_err = super::narrow_subagent_capability(
        &services,
        &parent_catalog,
        SubagentMode::Explore,
        "sub-3",
        &allowed,
        &json!({ "max_spend_micros": 9_999 }),
        Duration::from_secs(30),
    );
    assert!(budget_err.is_err());

    // Missing parent capability token rejects spawn_subagent before contacting the provider.
    let mut no_token_catalog = parent_catalog.clone();
    no_token_catalog.capability_token = None;
    let cancel_flag = Arc::new(crate::providers::AtomicStopSignal::new());
    let keys = KeyRing::new(vec![zeroize::Zeroizing::new("sk-test".to_owned())]);
    let helper = HelperContext {
        provider: &fx.provider,
        keys: &keys,
        model: TEST_MODEL,
        cancel_flag: &cancel_flag,
        approval_stop_flag: &cancel_flag,
        run_policy: &RunApprovalPolicy::INTERACTIVE,
        run_stepper: None,
    };
    let err = dispatch_spawn_subagent(
        &fx.engine.storage,
        &services,
        &no_token_catalog,
        &helper,
        &fx.engine.events_tx,
        &fx.thread_id,
        &fx.run_id,
        &json!({ "task": "explore", "mode": "explore" }),
    )
    .await
    .err()
    .ok_or("expected missing capability token error")?;
    assert_eq!(err.detail_code.as_deref(), Some("capability_token_missing"));
    assert_eq!(server.finish().await.len(), 0);
    Ok(())
}

#[tokio::test]
async fn dispatch_spawn_subagent_rejects_symlink_workspace_subpath_escape() -> TestResult {
    let server = MockServer::start(vec![text_turn("never called")]).await?;
    let fx = SubagentFixture::open(&server, None).await?;
    let outside = tempdir()?;
    let escape_link = fx.ws.join("escape_sub");
    #[cfg(unix)]
    std::os::unix::fs::symlink(outside.path(), &escape_link)?;
    #[cfg(windows)]
    if let Err(err) = std::os::windows::fs::symlink_dir(outside.path(), &escape_link) {
        if err.raw_os_error() == Some(1314) {
            return Ok(());
        }
        return Err(err.into());
    }

    let wake = Arc::new(Notify::new());
    let services = fx.engine.stream_services(&wake)?;
    let mut catalog = resolve_active_tool_catalog(&fx.engine.storage, None, ThreadMode::Act)?;
    catalog.capability_token = Some(services.broker.mint_turn_capability(
        &fx.engine.storage,
        &catalog,
        &fx.thread_id,
        &fx.run_id,
        "turn:symlink-parent".to_owned(),
        services.now_unix_ms(),
    )?);
    let cancel_flag = Arc::new(crate::providers::AtomicStopSignal::new());
    let keys = KeyRing::new(vec![zeroize::Zeroizing::new("sk-test".to_owned())]);
    let helper = HelperContext {
        provider: &fx.provider,
        keys: &keys,
        model: TEST_MODEL,
        cancel_flag: &cancel_flag,
        approval_stop_flag: &cancel_flag,
        run_policy: &RunApprovalPolicy::INTERACTIVE,
        run_stepper: None,
    };

    let err = dispatch_spawn_subagent(
        &fx.engine.storage,
        &services,
        &catalog,
        &helper,
        &fx.engine.events_tx,
        &fx.thread_id,
        &fx.run_id,
        &json!({
            "task": "read outside files",
            "mode": "explore",
            "workspace_subpath": "escape_sub"
        }),
    )
    .await
    .err()
    .ok_or("expected symlink subpath rejection")?;
    assert_eq!(err.key, DiagnosticKey::ToolPathDenied);
    assert_eq!(server.finish().await.len(), 0);
    Ok(())
}

#[tokio::test]
async fn subagent_interactive_approval_reissues_monotonically_without_widening() -> TestResult {
    let server = MockServer::start(vec![
        tool_turn(
            "sub_w1",
            "write",
            &json!({ "path": "inside.txt", "content": "ok-once\n" }),
        ),
        text_turn("wrote inside"),
        tool_turn(
            "sub_w2",
            "write",
            &json!({ "path": "inside_thread.txt", "content": "ok-thread\n" }),
        ),
        text_turn("wrote inside thread"),
    ])
    .await?;
    let fx = SubagentFixture::open(&server, None).await?;
    let sub_dir = fx.ws.join("pkg");
    std::fs::create_dir_all(&sub_dir)?;
    fx.engine.storage.save_settings(AppSettings {
        trust_preset: TrustPreset::Strict,
        wallet_daily_ceiling_micros: Some(MoneyMicros::from_micros(50_000)),
        ..AppSettings::default()
    })?;
    fx.engine
        .set_kv_meta(
            "agent.tool_permissions".to_owned(),
            r#"{"edit":"ask","web_fetch":"allow"}"#.to_owned(),
        )
        .await?;

    let wake = Arc::new(Notify::new());
    let services = fx.engine.stream_services(&wake)?;
    let mut parent_catalog =
        resolve_active_tool_catalog(&fx.engine.storage, None, ThreadMode::Act)?;
    let now_ms = services.now_unix_ms();
    let parent_token = services.broker.mint_turn_capability(
        &fx.engine.storage,
        &parent_catalog,
        &fx.thread_id,
        &fx.run_id,
        "turn:parent-mono".to_owned(),
        now_ms,
    )?;
    parent_catalog.capability_token = Some(parent_token);

    let allowed =
        allowed_tools_for_subagent(SubagentMode::Worker, ThreadMode::Act, &parent_catalog);
    let child_token = super::narrow_subagent_capability(
        &services,
        &parent_catalog,
        SubagentMode::Worker,
        "sub-mono",
        &allowed,
        &json!({ "workspace_subpath": "pkg", "max_spend_micros": 2_000 }),
        Duration::from_secs(30),
    )?;
    let child_exp = child_token.claims().expires_at_ms;
    let child_scope = child_token.claims().tool_scope.clone();
    let child_roots = child_token.claims().workspace_roots.clone();

    services.broker.invalidate();
    let fresh_parent = resolve_active_tool_catalog(&fx.engine.storage, None, ThreadMode::Act)?;
    let reissued = services.broker.reissue_approved_capability(
        &fx.engine.storage,
        &fresh_parent,
        &child_token,
        &fx.thread_id,
        &fx.run_id,
        "turn:approved:sub_w1".to_owned(),
        now_ms + 500,
    )?;
    assert_eq!(
        reissued.claims().network_hosts,
        bistre_protocol::NetworkHostScope::DenyAll
    );
    assert_eq!(reissued.claims().tool_scope, child_scope);
    assert_eq!(reissued.claims().expires_at_ms, child_exp);
    assert_eq!(
        reissued.claims().spend_budget_micros,
        Some(MoneyMicros::from_micros(2_000))
    );
    assert_eq!(reissued.claims().workspace_roots, child_roots);

    for (decision, file_name, expected_body) in [
        (ToolApprovalDecision::ApproveOnce, "inside.txt", "ok-once\n"),
        (
            ToolApprovalDecision::ApproveForThread,
            "inside_thread.txt",
            "ok-thread\n",
        ),
    ] {
        let mut rx = fx.engine.subscribe_events();
        let eng = Arc::clone(&fx.engine);
        let approver = crate::task_spawn::spawn_erased_value(async move {
            let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
            while let Ok(Ok(ev)) = tokio::time::timeout_at(deadline, rx.recv()).await {
                if let EngineEvent::ToolApprovalRequested {
                    thread_id,
                    run_id,
                    call_id,
                    ..
                } = ev
                {
                    return eng
                        .respond_tool_approval(thread_id, run_id, call_id, decision.into())
                        .await
                        .is_ok_and(|ok| ok);
                }
            }
            false
        });
        let cancel_flag = Arc::new(crate::providers::AtomicStopSignal::new());
        let keys = KeyRing::new(vec![zeroize::Zeroizing::new("sk-test".to_owned())]);
        let helper = HelperContext {
            provider: &fx.provider,
            keys: &keys,
            model: TEST_MODEL,
            cancel_flag: &cancel_flag,
            approval_stop_flag: &cancel_flag,
            run_policy: &RunApprovalPolicy::INTERACTIVE,
            run_stepper: None,
        };
        let mut fresh_parent_cat =
            resolve_active_tool_catalog(&fx.engine.storage, None, ThreadMode::Act)?;
        fresh_parent_cat.capability_token = Some(services.broker.mint_turn_capability(
            &fx.engine.storage,
            &fresh_parent_cat,
            &fx.thread_id,
            &fx.run_id,
            format!("turn:parent-{file_name}"),
            services.now_unix_ms(),
        )?);
        let out = dispatch_spawn_subagent(
            &fx.engine.storage,
            &services,
            &fresh_parent_cat,
            &helper,
            &fx.engine.events_tx,
            &fx.thread_id,
            &fx.run_id,
            &json!({
                "task": "write inside pkg",
                "mode": "worker",
                "workspace_subpath": "pkg",
                "max_spend_micros": 2_000
            }),
        )
        .await?;
        assert!(approver.await?);
        assert!(out.ok);
        assert_eq!(
            std::fs::read_to_string(sub_dir.join(file_name))?,
            expected_body
        );
    }
    assert_eq!(server.finish().await.len(), 4);
    Ok(())
}

#[tokio::test]
async fn subagent_multi_step_max_spend_micros_halts_before_second_step() -> TestResult {
    let step1_sse = concat!(
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_s1\",",
        "\"type\":\"function\",\"function\":{\"name\":\"read\",",
        "\"arguments\":\"{\\\"path\\\":\\\"note.txt\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}],",
        "\"usage\":{\"prompt_tokens\":1000,\"completion_tokens\":500}}\n\n",
        "data: [DONE]\n\n",
    );
    let server = MockServer::start(vec![
        Scripted::sse(step1_sse),
        text_turn("step 2 must never be called"),
    ])
    .await?;
    let fx = SubagentFixture::open(&server, Some("paid.test")).await?;
    std::io::Write::write_all(
        &mut std::fs::File::create(fx.ws.join("note.txt"))?,
        b"hello spend cap\n",
    )?;
    fx.engine.pricing().publish(vec![CatalogEntry {
        namespace: None,
        id: TEST_MODEL.to_owned(),
        rates: ModelRates {
            input_per_mtok: 1_000_000,
            output_per_mtok: 2_000_000,
            ..ModelRates::default()
        },
        extras: ModelExtras::default(),
    }]);
    fx.engine.storage.save_settings(AppSettings {
        trust_preset: TrustPreset::UnchainedSandbox,
        wallet_daily_ceiling_micros: Some(MoneyMicros::from_micros(50_000)),
        ..AppSettings::default()
    })?;
    let wake = Arc::new(Notify::new());
    let services = fx.engine.stream_services(&wake)?;
    let mut catalog = resolve_active_tool_catalog(&fx.engine.storage, None, ThreadMode::Act)?;
    catalog.capability_token = Some(services.broker.mint_turn_capability(
        &fx.engine.storage,
        &catalog,
        &fx.thread_id,
        &fx.run_id,
        "turn:subagent-spend-cap".to_owned(),
        services.now_unix_ms(),
    )?);
    let cancel_flag = Arc::new(crate::providers::AtomicStopSignal::new());
    let keys = KeyRing::new(vec![zeroize::Zeroizing::new("sk-test".to_owned())]);
    let helper = HelperContext {
        provider: &fx.provider,
        keys: &keys,
        model: TEST_MODEL,
        cancel_flag: &cancel_flag,
        approval_stop_flag: &cancel_flag,
        run_policy: &RunApprovalPolicy::INTERACTIVE,
        run_stepper: None,
    };

    // Step 1 settles at 1000 * 1 + 500 * 2 = 2000 micros; step 2 preflight pushes cumulative > 2010.
    let err = dispatch_spawn_subagent(
        &fx.engine.storage,
        &services,
        &catalog,
        &helper,
        &fx.engine.events_tx,
        &fx.thread_id,
        &fx.run_id,
        &json!({
            "task": "read note.txt and summarize",
            "mode": "explore",
            "max_steps": 4,
            "max_spend_micros": 2_010
        }),
    )
    .await
    .err()
    .ok_or("expected WalletCeilingExceeded before step 2")?;
    assert_eq!(err.key, DiagnosticKey::WalletCeilingExceeded);
    assert_eq!(
        err.detail_code.as_deref(),
        Some("capability_budget_exceeded")
    );
    assert_eq!(server.finish().await.len(), 1);
    Ok(())
}

fn build_text_free_subagent_history() -> Vec<bistre_protocol::NodeRecord> {
    let mut history = vec![super::synthetic_node(
        "t-sub",
        NodeRole::User,
        "inspect workspace".to_owned(),
        None,
    )];
    // An empty assistant node without tool_calls must be stripped by normalize_sendable_history.
    history.push(super::synthetic_node(
        "t-sub",
        NodeRole::Assistant,
        String::new(),
        None,
    ));
    let calls = vec![
        batch_call(
            "subagent:01900000-0000-7000-8000-000000000001:s0:tu_1",
            "read",
            &json!({ "path": "note.txt" }),
        ),
        batch_call(
            "subagent:01900000-0000-7000-8000-000000000001:s0:tu_2",
            "grep",
            &json!({ "pattern": "hello" }),
        ),
    ];
    let outcomes = vec![
        crate::tool_batch::SubagentToolCallOutcome {
            call_id: "subagent:01900000-0000-7000-8000-000000000001:s0:tu_1".to_owned(),
            tool_name: "read".to_owned(),
            output_text: "hello world\n".to_owned(),
            is_error: false,
        },
        crate::tool_batch::SubagentToolCallOutcome {
            call_id: "subagent:01900000-0000-7000-8000-000000000001:s0:tu_2".to_owned(),
            tool_name: "grep".to_owned(),
            output_text: "[grep error]: no matches".to_owned(),
            is_error: true,
        },
    ];
    super::append_subagent_tool_turn(&mut history, "t-sub", String::new(), &calls, outcomes);
    crate::turn_context::normalize_sendable_history(history, false)
}

#[test]
fn text_free_subagent_tool_turn_replays_valid_anthropic_openai_and_gemini_wire_history()
-> TestResult {
    let normalized = build_text_free_subagent_history();
    assert_eq!(normalized.len(), 4);
    assert_eq!(normalized.first().map(|n| n.role), Some(NodeRole::User));
    assert_eq!(normalized.get(1).map(|n| n.role), Some(NodeRole::Assistant));
    assert_eq!(normalized.get(2).map(|n| n.role), Some(NodeRole::Tool));
    assert_eq!(normalized.get(3).map(|n| n.role), Some(NodeRole::Tool));

    let empty_refs: std::collections::HashMap<String, String> = std::collections::HashMap::new();
    let anth = crate::wire_history::build_anthropic_messages_with_opts(
        &normalized,
        None,
        &empty_refs,
        None,
        None,
        true,
    );
    assert_eq!(anth.len(), 3);
    assert!(!anth.iter().any(|m| {
        m.get("role").and_then(serde_json::Value::as_str) == Some("assistant")
            && (m.get("content").and_then(serde_json::Value::as_str) == Some("")
                || m.get("content")
                    .and_then(serde_json::Value::as_array)
                    .is_some_and(Vec::is_empty))
    }));
    let anth_uses = anth
        .get(1)
        .and_then(|m| m.get("content"))
        .and_then(serde_json::Value::as_array)
        .ok_or("missing anthropic assistant blocks")?;
    let anth_results = anth
        .get(2)
        .and_then(|m| m.get("content"))
        .and_then(serde_json::Value::as_array)
        .ok_or("missing anthropic tool_result blocks")?;
    assert_eq!(anth_uses.len(), 2);
    assert_eq!(anth_results.len(), 2);
    assert_eq!(
        anth_uses.first().and_then(|b| b.get("id")),
        anth_results.first().and_then(|b| b.get("tool_use_id"))
    );
    assert_eq!(
        anth_uses.get(1).and_then(|b| b.get("id")),
        anth_results.get(1).and_then(|b| b.get("tool_use_id"))
    );
    assert_eq!(
        anth_results
            .get(1)
            .and_then(|b| b.get("is_error"))
            .and_then(serde_json::Value::as_bool),
        Some(true)
    );

    let oai = crate::wire_history::build_openai_responses_input_with_opts(
        &normalized,
        None,
        &empty_refs,
        None,
        0,
        None,
        true,
    );
    assert_eq!(oai.len(), 5);
    assert_eq!(
        oai.get(1)
            .and_then(|m| m.get("type"))
            .and_then(serde_json::Value::as_str),
        Some("function_call")
    );
    assert_eq!(
        oai.get(1).and_then(|m| m.get("call_id")),
        oai.get(3).and_then(|m| m.get("call_id"))
    );
    assert_eq!(
        oai.get(2).and_then(|m| m.get("call_id")),
        oai.get(4).and_then(|m| m.get("call_id"))
    );

    let gem = crate::wire_history_gemini::build_gemini_generate_contents_with_opts(
        &normalized,
        None,
        &empty_refs,
        None,
        None,
        true,
    );
    assert_eq!(gem.len(), 3);
    assert_eq!(
        gem.get(1)
            .and_then(|t| t.get("parts"))
            .and_then(serde_json::Value::as_array)
            .map(Vec::len),
        Some(2)
    );
    assert_eq!(
        gem.get(2)
            .and_then(|t| t.get("parts"))
            .and_then(serde_json::Value::as_array)
            .map(Vec::len),
        Some(2)
    );
    Ok(())
}

#[tokio::test]
async fn anthropic_multi_step_subagent_without_preamble_text_sends_structured_tool_turns()
-> TestResult {
    let step1_sse = concat!(
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"read\",\"input\":{}}}\n\n",
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\\\"note.txt\\\"}\"}}\n\n",
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
        "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_2\",\"name\":\"glob\",\"input\":{}}}\n\n",
        "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"pattern\\\":\\\"*.txt\\\"}\"}}\n\n",
        "data: {\"type\":\"content_block_stop\",\"index\":1}\n\n",
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":12}}\n\n",
        "data: {\"type\":\"message_stop\"}\n\n",
    );
    let step2_sse = concat!(
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n",
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"verified note.txt\"}}\n\n",
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":6}}\n\n",
        "data: {\"type\":\"message_stop\"}\n\n",
    );
    let server =
        MockServer::start(vec![Scripted::sse(step1_sse), Scripted::sse(step2_sse)]).await?;
    let mut fx = SubagentFixture::open(&server, None).await?;
    fx.provider = fx
        .engine
        .create_provider(
            "AnthropicMock".to_owned(),
            ProviderDialect::Anthropic,
            format!("{}/v1", server.base()),
            TEST_MODEL.to_owned(),
            "anthropic".to_owned(),
            String::new(),
            Some("sk-ant-test".to_owned()),
        )
        .await?;
    fx.engine
        .set_kv_meta(
            format!("provider.adv:{}", fx.provider.id),
            r#"{"allowInsecureHttp":true}"#.to_owned(),
        )
        .await?;
    fx.engine.storage.save_settings(AppSettings {
        trust_preset: TrustPreset::UnchainedSandbox,
        ..AppSettings::default()
    })?;

    let catalog = resolve_active_tool_catalog(&fx.engine.storage, None, ThreadMode::Act)?;
    let cancel_flag = Arc::new(crate::providers::AtomicStopSignal::new());
    let out = fx
        .run_worker(&catalog, &cancel_flag, &RunApprovalPolicy::INTERACTIVE)
        .await?;
    assert!(out.ok);
    assert!(out.output_text.contains("verified note.txt"));
    assert_eq!(fx.engine.storage.list_nodes(&fx.thread_id)?.len(), 0);

    let requests = server.finish().await;
    assert_eq!(requests.len(), 2);
    let step2_body = requests
        .get(1)
        .ok_or("missing step 2 request")?
        .body_json()?;
    let messages = step2_body
        .get("messages")
        .and_then(serde_json::Value::as_array)
        .ok_or("missing anthropic messages")?;
    assert_eq!(messages.len(), 3);
    let asst_blocks = messages
        .get(1)
        .and_then(|m| m.get("content"))
        .and_then(serde_json::Value::as_array)
        .ok_or("expected structured assistant tool_use array")?;
    let result_blocks = messages
        .get(2)
        .and_then(|m| m.get("content"))
        .and_then(serde_json::Value::as_array)
        .ok_or("expected structured user tool_result array")?;
    assert_eq!(asst_blocks.len(), 2);
    assert_eq!(result_blocks.len(), 2);
    assert_eq!(
        asst_blocks
            .first()
            .and_then(|b| b.get("type"))
            .and_then(serde_json::Value::as_str),
        Some("tool_use")
    );
    assert_eq!(
        asst_blocks.first().and_then(|b| b.get("id")),
        result_blocks.first().and_then(|b| b.get("tool_use_id"))
    );
    assert_eq!(
        asst_blocks.get(1).and_then(|b| b.get("id")),
        result_blocks.get(1).and_then(|b| b.get("tool_use_id"))
    );
    Ok(())
}

fn assert_subagent_offloaded<T, Fut>(
    make_fut: impl FnOnce() -> Fut,
) -> Result<T, Box<dyn std::error::Error>>
where
    Fut: Future<Output = T>,
{
    let rt = tokio::runtime::Builder::new_current_thread()
        .max_blocking_threads(1)
        .enable_all()
        .build()?;
    rt.block_on(async move {
        let (started_tx, started_rx) = std::sync::mpsc::channel::<()>();
        let (release_tx, release_rx) = std::sync::mpsc::channel::<()>();
        let blocker = crate::task_spawn::spawn_blocking_erased(move || {
            assert!(started_tx.send(()).is_ok(), "blocker must signal start");
            assert!(
                release_rx.recv_timeout(Duration::from_secs(5)).is_ok(),
                "async side must release blocking pool"
            );
        });
        started_rx.recv_timeout(Duration::from_secs(5))?;

        let mut fut = Box::pin(make_fut());
        let mut cx = std::task::Context::from_waker(std::task::Waker::noop());
        let first_poll = std::pin::Pin::as_mut(&mut fut).poll(&mut cx);
        release_tx.send(())?;
        blocker.await?;

        assert!(
            matches!(first_poll, std::task::Poll::Pending),
            "dispatch_spawn_subagent_with_timeout must offload load_provider_advanced to the blocking pool"
        );
        Ok(fut.await)
    })
}

#[test]
fn dispatch_spawn_subagent_offloads_provider_prefs_to_blocking_pool() -> TestResult {
    let dir = tempdir()?;
    let engine = crate::InProcessEngine::open(
        dir.path(),
        Some(bistre_crypto::VaultKey::from_slice(&[9_u8; 32])?),
    )?;
    let provider = engine.storage.create_provider(
        "Offload Subagent",
        ProviderDialect::CustomOpenAi,
        "http://127.0.0.1:9/v1",
        TEST_MODEL,
        "",
        "",
    )?;
    let thread =
        engine
            .storage
            .create_thread(None, "subagent-offload", ThreadMode::Act, None, None)?;
    let run = engine.storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    let wake = Arc::new(Notify::new());
    let services = engine.stream_services(&wake)?;
    let mut catalog = resolve_active_tool_catalog(&engine.storage, None, ThreadMode::Act)?;
    catalog.capability_token = Some(services.broker.mint_turn_capability(
        &engine.storage,
        &catalog,
        &thread.id,
        &run.id,
        "turn:subagent-offload".to_owned(),
        services.now_unix_ms(),
    )?);
    let keys = KeyRing::new(vec![zeroize::Zeroizing::new("sk-test".to_owned())]);
    let cancel_flag = Arc::new(crate::providers::AtomicStopSignal::new());
    cancel_flag.request_user_cancel();
    let run_policy = RunApprovalPolicy::INTERACTIVE;
    let helper = HelperContext {
        provider: &provider,
        keys: &keys,
        model: TEST_MODEL,
        cancel_flag: &cancel_flag,
        approval_stop_flag: &cancel_flag,
        run_policy: &run_policy,
        run_stepper: None,
    };
    let args = json!({ "task": "check offload", "mode": "explore" });

    let outcome = assert_subagent_offloaded(|| {
        super::dispatch_spawn_subagent_with_timeout(
            &engine.storage,
            &services,
            &catalog,
            &helper,
            &engine.events_tx,
            &thread.id,
            &run.id,
            &args,
            Duration::from_secs(5),
        )
    })?;
    let err = outcome
        .err()
        .ok_or("expected cancelled error when cancel_flag is pre-stopped")?;
    assert_eq!(err.key, DiagnosticKey::ProviderRequestFailed);
    assert_eq!(err.detail_code.as_deref(), Some("subagent_cancelled"));
    Ok(())
}
