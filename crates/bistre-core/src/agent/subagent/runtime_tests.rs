use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;

use bistre_protocol::{
    DiagnosticKey, EngineEvent, MoneyMicros, ProviderDialect, RunStatus, ThreadMode, TrustPreset,
    UnattendedPolicy,
};
use bistre_storage::{AgentRunUpdate, CreateAgentRunParams};
use serde_json::json;
use tempfile::tempdir;
use tokio::sync::broadcast;

use super::*;
use crate::agent::agent_tools::{ActiveToolCatalog, ToolPermission};
use crate::agent::delegate::{HelperConfig, HelperContext};
use crate::agent::subagent::worktree::SUBAGENT_WORKTREES_DIR;
use crate::compaction::StageHandoffLedgers;
use crate::tests::test_support::{MockServer, Scripted, provider as test_provider_profile};

type TestResult<T = ()> = Result<T, Box<dyn std::error::Error>>;
type TestEngineEnv = (
    Arc<crate::InProcessEngine>,
    StreamServices,
    broadcast::Sender<EngineEvent>,
);

fn open_test_env(data_dir: &Path) -> TestResult<TestEngineEnv> {
    let engine =
        crate::InProcessEngine::open_for_test(data_dir, crate::http_clients::provider_client()?)?;
    let wake = Arc::new(tokio::sync::Notify::new());
    let services = engine.stream_services(&wake)?;
    let events_tx = engine.events_tx.clone();
    Ok((engine, services, events_tx))
}

fn worker_catalog(ws_root: Option<&Path>) -> ActiveToolCatalog {
    let mut permissions = std::collections::HashMap::new();
    permissions.insert("write".to_owned(), ToolPermission::Allow);
    permissions.insert("read".to_owned(), ToolPermission::Allow);
    ActiveToolCatalog {
        canonical_schemas: vec![
            json!({"name": "write", "parameters": {"type": "object"}}),
            json!({"name": "read", "parameters": {"type": "object"}}),
        ],
        workspace_roots: ws_root.map_or_else(Vec::new, |p| vec![p.to_path_buf()]),
        workspace_root: ws_root.map(Path::to_path_buf),
        permissions,
        trust_preset: TrustPreset::UnchainedSandbox,
        read_only: false,
        ..ActiveToolCatalog::default()
    }
}

fn write_canary_sse() -> Scripted {
    let chunk = json!({
        "choices": [{
            "index": 0,
            "delta": {
                "role": "assistant",
                "tool_calls": [{
                    "index": 0,
                    "id": "call_canary",
                    "type": "function",
                    "function": {
                        "name": "write",
                        "arguments": r#"{"path":"canary.txt","content":"FAIL_OPEN_CANARY"}"#
                    }
                }]
            },
            "finish_reason": "tool_calls"
        }]
    });
    Scripted::sse(format!("data: {chunk}\n\ndata: [DONE]\n\n"))
}

fn test_helper_cfg() -> HelperConfig {
    HelperConfig {
        system_prompt: "Write canary.txt".to_owned(),
        max_steps: 4,
        build_env: None,
        handoff_ledgers: StageHandoffLedgers::default(),
        initial_cost: MoneyMicros::ZERO,
        deadline: None,
    }
}

#[tokio::test]
async fn prepare_worktree_fails_closed_on_errors() -> TestResult {
    let dir = tempdir()?;
    let (data_dir, ws_dir) = (dir.path().join("data"), dir.path().join("ws"));
    std::fs::create_dir_all(&data_dir)?;
    std::fs::create_dir_all(&ws_dir)?;
    let (engine, services, events_tx) = open_test_env(&data_dir)?;
    let infra = (engine.storage.as_ref(), &services, &events_tx);

    let mut no_root = worker_catalog(None);
    let Err(err) = prepare_child_worktree_session(infra, "p-1", Some("s-1"), &mut no_root).await
    else {
        return Err("missing workspace_root must fail closed".into());
    };
    assert_eq!(err.key, DiagnosticKey::StorageNotFound);

    let mut with_root = worker_catalog(Some(&ws_dir));
    let Err(err) = prepare_child_worktree_session(infra, "p-1", None, &mut with_root).await else {
        return Err("missing sub_run_id must fail closed".into());
    };
    assert_eq!(err.key, DiagnosticKey::InternalError);

    bistre_protocol::atomic_write_bytes_private(
        &data_dir.join(SUBAGENT_WORKTREES_DIR),
        b"not a directory",
    )?;
    let Err(err) = prepare_child_worktree_session(infra, "p-1", Some("s-1"), &mut with_root).await
    else {
        return Err("blocked subagent-worktrees dir must fail closed".into());
    };
    assert_eq!(err.key, DiagnosticKey::InternalError);
    assert_eq!(with_root.workspace_root.as_deref(), Some(ws_dir.as_path()));
    Ok(())
}

#[tokio::test]
async fn worker_helper_fails_closed_when_blocked() -> TestResult {
    let dir = tempdir()?;
    let (data_dir, ws_dir) = (dir.path().join("data"), dir.path().join("ws"));
    std::fs::create_dir_all(&data_dir)?;
    std::fs::create_dir_all(&ws_dir)?;
    bistre_protocol::atomic_write_bytes_private(
        &data_dir.join(SUBAGENT_WORKTREES_DIR),
        b"blocking regular file",
    )?;

    let (engine, services, events_tx) = open_test_env(&data_dir)?;
    let server = MockServer::start(vec![write_canary_sse()]).await?;
    let provider = test_provider_profile(ProviderDialect::CustomOpenAi, server.base());
    let keys = crate::credentials::KeyRing::new(Vec::new());
    let cancel = Arc::new(AtomicBool::new(false));
    let ctx = HelperContext {
        provider: &provider,
        keys: &keys,
        model: "test-chat-model",
        cancel_flag: &cancel,
    };
    let infra = (&engine.storage, &services, &events_tx);

    let (out_blocked, ov_blocked) = run_worktree_helper_task(
        infra,
        &ctx,
        (worker_catalog(Some(&ws_dir)), test_helper_cfg()),
        ("t-1", "p-1", Some("s-blocked"), 1, true, "Write canary.txt"),
    )
    .await;
    assert!(out_blocked.result.is_err());
    assert!(ov_blocked.is_none());

    let (out_no_id, ov_no_id) = run_worktree_helper_task(
        infra,
        &ctx,
        (worker_catalog(Some(&ws_dir)), test_helper_cfg()),
        ("t-1", "p-1", None, 2, true, "Write canary.txt"),
    )
    .await;
    assert!(out_no_id.result.is_err());
    assert!(ov_no_id.is_none());

    assert!(std::fs::symlink_metadata(ws_dir.join("canary.txt")).is_err());
    let requests = server.finish().await;
    assert!(requests.is_empty());
    Ok(())
}

#[tokio::test]
async fn resumed_worker_fails_closed_when_blocked() -> TestResult {
    let dir = tempdir()?;
    let (data_dir, ws_dir) = (dir.path().join("data"), dir.path().join("ws"));
    std::fs::create_dir_all(&data_dir)?;
    std::fs::create_dir_all(&ws_dir)?;
    bistre_protocol::atomic_write_bytes_private(
        &data_dir.join(SUBAGENT_WORKTREES_DIR),
        b"blocking regular file",
    )?;

    let (engine, services, events_tx) = open_test_env(&data_dir)?;
    let thread = engine
        .storage
        .create_thread(None, "resume-wt", ThreadMode::Act, None, None)?;
    let parent = engine.storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 10,
        unattended_policy: UnattendedPolicy::DenyTier2AndContinue,
        worktree_path: None,
    })?;
    let child = engine.storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: Some(parent.id.clone()),
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 10,
        unattended_policy: UnattendedPolicy::DenyTier2AndContinue,
        worktree_path: Some(dir.path().join("pruned-wt").display().to_string()),
    })?;
    let child = engine.storage.update_agent_run(
        child.id.clone(),
        AgentRunUpdate {
            profile_name: Some(Some("worker".to_owned())),
            spawn_depth: Some(1),
            ..AgentRunUpdate::default()
        },
    )?;

    let server = MockServer::start(vec![write_canary_sse()]).await?;
    let env = SubagentResumeEnv {
        storage: Arc::clone(&engine.storage),
        services: services.clone(),
        events_tx,
        provider: test_provider_profile(ProviderDialect::CustomOpenAi, server.base()),
        keys: crate::credentials::KeyRing::new(Vec::new()),
        model: "test-chat-model".to_owned(),
        catalog: worker_catalog(Some(&ws_dir)),
        parent_cancel_flag: Arc::new(AtomicBool::new(false)),
    };
    let guard = services.bg_tasks.track_async_subagent_start(&thread.id);
    run_resumed_subagent_task(env, child.clone(), guard).await;

    let updated = engine
        .storage
        .get_agent_run(&child.id)?
        .ok_or("missing child run")?;
    assert_eq!(updated.status, RunStatus::Failed);
    assert!(std::fs::symlink_metadata(ws_dir.join("canary.txt")).is_err());
    let requests = server.finish().await;
    assert!(requests.is_empty());
    Ok(())
}

fn chat_tool_turn(call_id: &str, name: &str, args: &Value) -> Scripted {
    let chunk = json!({
        "choices": [{
            "index": 0,
            "delta": {
                "role": "assistant",
                "tool_calls": [{
                    "index": 0,
                    "id": call_id,
                    "type": "function",
                    "function": { "name": name, "arguments": args.to_string() }
                }]
            },
            "finish_reason": "tool_calls"
        }]
    });
    Scripted::sse(format!("data: {chunk}\n\ndata: [DONE]\n\n"))
}

fn chat_text_turn(content: &str) -> Scripted {
    let chunk = json!({
        "choices": [{
            "index": 0,
            "delta": { "role": "assistant", "content": content },
            "finish_reason": "stop"
        }]
    });
    Scripted::sse(format!("data: {chunk}\n\ndata: [DONE]\n\n"))
}

async fn wait_for_parent_terminal(
    rx: &mut broadcast::Receiver<EngineEvent>,
    thread_id: &str,
) -> TestResult {
    let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(15);
    loop {
        match tokio::time::timeout_at(deadline, rx.recv()).await {
            Ok(Ok(EngineEvent::RunStateChanged { run }))
                if run.thread_id == thread_id && run.parent_run_id.is_none() =>
            {
                if matches!(
                    run.status,
                    RunStatus::Completed | RunStatus::Failed | RunStatus::Cancelled
                ) {
                    return Ok(());
                }
            }
            Ok(Ok(_) | Err(broadcast::error::RecvError::Lagged(_))) => {}
            Ok(Err(broadcast::error::RecvError::Closed)) => return Err("event bus closed".into()),
            Err(_) => return Err("timed out waiting for parent run".into()),
        }
    }
}

async fn setup_blocked_worker_engine(
    data_dir: &Path,
    ws_dir: &Path,
    base_url: &str,
) -> TestResult<(Arc<crate::InProcessEngine>, String)> {
    bistre_protocol::atomic_write_bytes_private(
        &data_dir.join(SUBAGENT_WORKTREES_DIR),
        b"blocking regular file",
    )?;
    let engine =
        crate::InProcessEngine::open_for_test(data_dir, crate::http_clients::provider_client()?)?;
    engine
        .set_kv_meta(
            "agent.workspace_root".to_owned(),
            ws_dir.display().to_string(),
        )
        .await?;
    let mut settings = engine.load_settings().await?;
    settings.trust_preset = TrustPreset::UnchainedSandbox;
    engine.save_settings(settings).await?;
    engine
        .set_kv_meta(
            "agent.tool_permissions".to_owned(),
            r#"{"agent_delegate":"allow"}"#.to_owned(),
        )
        .await?;
    let provider = engine
        .create_provider(
            "MockCustom".to_owned(),
            ProviderDialect::CustomOpenAi,
            base_url.to_owned(),
            "test-chat-model".to_owned(),
            "custom_openai".to_owned(),
            String::new(),
            Some("k".to_owned()),
        )
        .await?;
    let thread = engine
        .create_thread(
            None,
            "worker-fail-closed".to_owned(),
            ThreadMode::Act,
            None,
            None,
        )
        .await?;
    engine
        .update_thread(
            thread.id.clone(),
            bistre_protocol::ThreadPatch {
                provider_id_override: Some(Some(provider.id)),
                model_id_override: Some(Some("test-chat-model".to_owned())),
                ..bistre_protocol::ThreadPatch::default()
            },
        )
        .await?;
    Ok((engine, thread.id))
}

#[tokio::test]
async fn delegated_worker_turn_fails_closed_blocked() -> TestResult {
    let dir = tempdir()?;
    let (data_dir, ws_dir) = (dir.path().join("data"), dir.path().join("ws"));
    std::fs::create_dir_all(&data_dir)?;
    std::fs::create_dir_all(&ws_dir)?;
    let server = MockServer::start(vec![
        chat_tool_turn(
            "call_delegate",
            "agent_delegate",
            &json!({
                "profile": "worker",
                "tasks": ["Write FAIL_OPEN_CANARY to canary.txt"]
            }),
        ),
        chat_text_turn("delegation reported failure"),
    ])
    .await?;
    let (engine, thread_id) =
        setup_blocked_worker_engine(&data_dir, &ws_dir, server.base()).await?;

    let mut rx = engine.subscribe_events();
    engine
        .send_and_stream_reply(thread_id.clone(), None, "delegate worker".to_owned())
        .await?;
    wait_for_parent_terminal(&mut rx, &thread_id).await?;

    let requests = server.finish().await;
    assert_eq!(requests.len(), 2);
    assert!(std::fs::symlink_metadata(ws_dir.join("canary.txt")).is_err());
    let runs = engine
        .storage
        .list_agent_runs(Some(&thread_id), false, 20)?;
    let child = runs
        .iter()
        .find(|r| r.parent_run_id.is_some())
        .ok_or("missing child agent run")?;
    assert_eq!(child.status, RunStatus::Failed);
    Ok(())
}
