//! Ownership enforcement tests for `subagent_control` (`ControlActor::Parent` vs `ControlActor::User`).

use std::sync::Arc;
use std::sync::atomic::AtomicBool;

use bistre_protocol::{
    DiagnosticKey, NodeRole, ProviderDialect, SubagentControlAction, SubagentControlRequest,
    SubagentInspectMode, ThreadMode, UnattendedPolicy,
};
use bistre_storage::{CreateAgentRunParams, StorageHandle};
use tokio::sync::broadcast;

use crate::agent::agent_tools::ActiveToolCatalog;
use crate::agent::subagent::control::{ControlActor, SubagentRuntimeRegistry, control_subagent};
use crate::agent::subagent::runtime::SubagentResumeEnv;
use crate::bg_tasks::BackgroundTaskManager;
use crate::egress_tests::{TestResult, chat_reply, diagnostics_until_finished, local_chat};
use crate::test_support::{MockServer, Scripted, provider as test_provider};

struct OwnershipFixture {
    dir: tempfile::TempDir,
    storage: Arc<StorageHandle>,
    events_tx: broadcast::Sender<bistre_protocol::EngineEvent>,
    registry: SubagentRuntimeRegistry,
    bg_tasks: BackgroundTaskManager,
    thread_a: String,
    parent_a: String,
    child_a: String,
    grandchild_a: String,
    sibling_a: String,
    child_b: String,
}

fn create_run(
    storage: &StorageHandle,
    thread_id: &str,
    parent_run_id: Option<&str>,
) -> Result<String, Box<dyn std::error::Error>> {
    let run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread_id.to_owned(),
        parent_run_id: parent_run_id.map(str::to_owned),
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 10,
        unattended_policy: UnattendedPolicy::DenyTier2AndContinue,
        worktree_path: None,
    })?;
    Ok(run.id)
}

fn setup_fixture() -> Result<OwnershipFixture, Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
    let (events_tx, _) = broadcast::channel(64);
    let registry = SubagentRuntimeRegistry::default();
    let bg_tasks =
        BackgroundTaskManager::new(dir.path().to_path_buf(), storage.clone(), events_tx.clone());

    let thread_a = storage
        .create_thread(None, "Thread A", ThreadMode::Act, None, None)?
        .id;
    let thread_b = storage
        .create_thread(None, "Thread B", ThreadMode::Act, None, None)?
        .id;

    let parent_a = create_run(&storage, &thread_a, None)?;
    let child_a = create_run(&storage, &thread_a, Some(&parent_a))?;
    let grandchild_a = create_run(&storage, &thread_a, Some(&child_a))?;
    let other_parent_a = create_run(&storage, &thread_a, None)?;
    let sibling_a = create_run(&storage, &thread_a, Some(&other_parent_a))?;

    let parent_b = create_run(&storage, &thread_b, None)?;
    let child_b = create_run(&storage, &thread_b, Some(&parent_b))?;

    storage.append_subagent_transcript_node(
        child_a.clone(),
        thread_a.clone(),
        NodeRole::Assistant,
        "child_a_secret".to_owned(),
        None,
    )?;
    storage.append_subagent_transcript_node(
        grandchild_a.clone(),
        thread_a.clone(),
        NodeRole::Assistant,
        "grandchild_a_secret".to_owned(),
        None,
    )?;
    storage.append_subagent_transcript_node(
        child_b.clone(),
        thread_b,
        NodeRole::Assistant,
        "BISTRE_CROSS_THREAD_MARKER_7f3a".to_owned(),
        None,
    )?;

    Ok(OwnershipFixture {
        dir,
        storage,
        events_tx,
        registry,
        bg_tasks,
        thread_a,
        parent_a,
        child_a,
        grandchild_a,
        sibling_a,
        child_b,
    })
}

fn control_request(sub_run_id: &str, action: SubagentControlAction) -> SubagentControlRequest {
    SubagentControlRequest {
        sub_run_id: sub_run_id.to_owned(),
        action,
        message: matches!(action, SubagentControlAction::Steer).then(|| "adjust".to_owned()),
        interrupt: false,
        mode: SubagentInspectMode::Slice,
        step_range: None,
        max_chars: None,
    }
}

fn all_actions() -> [SubagentControlAction; 4] {
    [
        SubagentControlAction::Inspect,
        SubagentControlAction::Steer,
        SubagentControlAction::Stop,
        SubagentControlAction::Continue,
    ]
}

fn dummy_resume_env(
    fx: &OwnershipFixture,
) -> Result<SubagentResumeEnv, Box<dyn std::error::Error>> {
    let engine_dir = fx.dir.path().join("resume_engine");
    std::fs::create_dir_all(&engine_dir)?;
    let engine = crate::InProcessEngine::open_for_test(
        &engine_dir,
        crate::http_clients::provider_client()?,
    )?;
    let wake = Arc::new(tokio::sync::Notify::new());
    let services = engine.stream_services(&wake)?;
    Ok(SubagentResumeEnv {
        storage: Arc::clone(&fx.storage),
        services,
        events_tx: fx.events_tx.clone(),
        provider: test_provider(ProviderDialect::CustomOpenAi, "http://127.0.0.1:1"),
        keys: crate::credentials::KeyRing::default(),
        model: "mock-model".to_owned(),
        catalog: ActiveToolCatalog::default(),
        parent_cancel_flag: Arc::new(AtomicBool::new(true)),
    })
}

#[tokio::test]
async fn parent_can_control_direct_child_and_grandchild_in_same_thread() -> TestResult {
    let fx = setup_fixture()?;
    let actor = ControlActor::Parent {
        thread_id: &fx.thread_a,
        run_id: &fx.parent_a,
    };
    for target in [&fx.child_a, &fx.grandchild_a] {
        for action in all_actions() {
            let resume_env = (action == SubagentControlAction::Continue)
                .then(|| dummy_resume_env(&fx))
                .transpose()?;
            let res = control_subagent(
                &fx.storage,
                &fx.events_tx,
                &fx.registry,
                &fx.bg_tasks,
                resume_env,
                actor,
                &control_request(target, action),
            )?;
            assert!(res.ok, "expected {action:?} on {target} to succeed");
        }
    }
    Ok(())
}

#[test]
fn parent_cannot_control_foreign_thread_sibling_or_top_level_runs() -> TestResult {
    let fx = setup_fixture()?;
    let actor = ControlActor::Parent {
        thread_id: &fx.thread_a,
        run_id: &fx.parent_a,
    };
    for target in [&fx.child_b, &fx.sibling_a, &fx.parent_a] {
        for action in all_actions() {
            let err = control_subagent(
                &fx.storage,
                &fx.events_tx,
                &fx.registry,
                &fx.bg_tasks,
                None,
                actor,
                &control_request(target, action),
            )
            .err()
            .ok_or("expected StorageNotFound for unauthorized subagent_control target")?;
            assert_eq!(err.key, DiagnosticKey::StorageNotFound);
        }
    }
    Ok(())
}

#[tokio::test]
async fn user_actor_can_still_control_subagent_across_threads() -> TestResult {
    let fx = setup_fixture()?;
    for action in all_actions() {
        let resume_env = (action == SubagentControlAction::Continue)
            .then(|| dummy_resume_env(&fx))
            .transpose()?;
        let res = control_subagent(
            &fx.storage,
            &fx.events_tx,
            &fx.registry,
            &fx.bg_tasks,
            resume_env,
            ControlActor::User,
            &control_request(&fx.child_b, action),
        )?;
        assert!(res.ok, "expected User {action:?} on child_b to succeed");
    }
    Ok(())
}

fn inspect_tool_call_sse(sub_run_id: &str) -> Scripted {
    let args = serde_json::json!({
        "sub_run_id": sub_run_id,
        "action": "inspect",
        "mode": "slice",
    })
    .to_string();
    let chunk = serde_json::json!({
        "choices": [{
            "delta": {
                "tool_calls": [{
                    "index": 0,
                    "id": "call_sub_inspect",
                    "type": "function",
                    "function": {
                        "name": "subagent_control",
                        "arguments": args,
                    }
                }]
            },
            "finish_reason": "tool_calls"
        }],
        "usage": { "prompt_tokens": 5, "completion_tokens": 5 }
    });
    Scripted::sse(format!("data: {chunk}\n\ndata: [DONE]\n\n"))
}

async fn configure_thread_for_mock_server(
    engine: &crate::InProcessEngine,
    thread_id: &str,
    server: &MockServer,
    workspace_path: &std::path::Path,
) -> TestResult {
    let provider = engine
        .create_provider(
            "Mock".to_owned(),
            ProviderDialect::CustomOpenAi,
            format!("{}/v1", server.base()),
            "test-chat-model".to_owned(),
            "openai".to_owned(),
            String::new(),
            Some("k".to_owned()),
        )
        .await?;
    engine
        .update_thread(
            thread_id.to_owned(),
            bistre_protocol::ThreadPatch {
                provider_id_override: Some(Some(provider.id)),
                model_id_override: Some(Some("test-chat-model".to_owned())),
                ..bistre_protocol::ThreadPatch::default()
            },
        )
        .await?;
    engine
        .set_kv_meta(
            "agent.workspace_root".to_owned(),
            workspace_path.to_string_lossy().into_owned(),
        )
        .await?;
    engine
        .set_kv_meta(
            "agent.tool_permissions".to_owned(),
            r#"{"agent_delegate":"allow","subagent_control":"allow"}"#.to_owned(),
        )
        .await?;
    Ok(())
}

#[tokio::test]
async fn thread_a_tool_call_cannot_inspect_thread_b_subagent_transcript() -> TestResult {
    let marker = "BISTRE_CROSS_THREAD_MARKER_7f3a";
    let srv_init = MockServer::start(Vec::new()).await?;
    let chat = local_chat(&srv_init).await?;
    let thread_b = chat
        .engine
        .create_thread(None, "Thread B".to_owned(), ThreadMode::Act, None, None)
        .await?;
    let parent_b = create_run(&chat.engine.storage(), &thread_b.id, None)?;
    let victim_sub_run = create_run(&chat.engine.storage(), &thread_b.id, Some(&parent_b))?;
    chat.engine.storage().append_subagent_transcript_node(
        victim_sub_run.clone(),
        thread_b.id,
        NodeRole::Assistant,
        format!("Sensitive output: {marker}"),
        None,
    )?;

    let server = MockServer::start(vec![
        inspect_tool_call_sse(&victim_sub_run),
        chat_reply("Inspection failed as expected."),
    ])
    .await?;
    let workspace = tempfile::tempdir()?;
    configure_thread_for_mock_server(&chat.engine, &chat.thread_id, &server, workspace.path())
        .await?;

    let mut events = chat.engine.subscribe_events();
    chat.engine
        .send_and_stream_reply(
            chat.thread_id.clone(),
            None,
            "Inspect the other thread subagent.".to_owned(),
        )
        .await?;
    let diags = diagnostics_until_finished(&mut events, &chat.thread_id).await?;
    assert!(diags.is_empty(), "unexpected diagnostics: {diags:?}");

    let requests = server.finish().await;
    assert_eq!(requests.len(), 2);
    let second_req = requests.get(1).ok_or("expected second LLM request")?;
    let second_body = String::from_utf8_lossy(&second_req.body);
    assert!(
        !second_body.contains(marker),
        "cross-thread marker leaked into Thread A follow-up request: {second_body}"
    );
    let nodes = chat.engine.storage().list_nodes(&chat.thread_id)?;
    let tool_nodes: Vec<_> = nodes.iter().filter(|n| n.role == NodeRole::Tool).collect();
    assert_eq!(
        tool_nodes.len(),
        1,
        "expected one subagent_control tool result"
    );
    let tool_node = tool_nodes.first().ok_or("expected tool result node")?;
    assert!(
        tool_node
            .content
            .contains(DiagnosticKey::StorageNotFound.as_key()),
        "expected StorageNotFound in tool result, got: {}",
        tool_node.content
    );
    assert!(
        nodes.iter().all(|n| !n.content.contains(marker)),
        "cross-thread marker leaked into Thread A nodes"
    );
    assert!(srv_init.finish().await.is_empty());
    Ok(())
}
