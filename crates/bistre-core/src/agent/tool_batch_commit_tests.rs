use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;

use bistre_protocol::{EngineEvent, NodeRole, ProviderProfile, ThreadMode, UnattendedPolicy};
use bistre_storage::{CreateAgentRunParams, ToolIntentState};
use serde_json::json;
use tempfile::tempdir;
use tokio::sync::Notify;

use crate::agent::RunApprovalPolicy;
use crate::agent_tools::{ActiveToolCatalog, execute_tool_batch, resolve_active_tool_catalog};
use crate::credentials::KeyRing;
use crate::delegate::HelperContext;
use crate::replay_policy::StoredToolCall;

struct BatchFixture {
    _dir: tempfile::TempDir,
    ws: PathBuf,
    engine: Arc<crate::InProcessEngine>,
    thread_id: String,
    assistant_node_id: String,
    run_id: String,
    catalog: ActiveToolCatalog,
    provider: ProviderProfile,
}

impl BatchFixture {
    fn open() -> Result<Self, Box<dyn std::error::Error>> {
        let dir = tempdir()?;
        let ws = dir.path().join("workspace");
        std::fs::create_dir_all(&ws)?;
        for idx in 1..=5 {
            bistre_protocol::atomic_write_bytes(
                &ws.join(format!("file_{idx}.txt")),
                format!("contents of file {idx}\n").as_bytes(),
            )?;
        }
        let engine = crate::InProcessEngine::open(
            dir.path(),
            Some(bistre_crypto::VaultKey::from_slice(&[7_u8; 32])?),
        )?;
        engine.storage.set_kv_meta(
            "agent.workspace_root".to_owned(),
            ws.to_string_lossy().into_owned(),
        )?;
        let thread =
            engine
                .storage
                .create_thread(None, "batch-commit", ThreadMode::Act, None, None)?;
        let assistant = engine.storage.append_node(
            thread.id.clone(),
            None,
            NodeRole::Assistant,
            "inspecting workspace".to_owned(),
            None,
        )?;
        let run = engine.storage.create_agent_run(CreateAgentRunParams {
            thread_id: thread.id.clone(),
            parent_run_id: None,
            root_node_id: Some(assistant.id.clone()),
            mode: ThreadMode::Act,
            max_steps: 16,
            unattended_policy: UnattendedPolicy::PauseAndNotify,
            worktree_path: None,
        })?;
        let catalog = resolve_active_tool_catalog(&engine.storage, None, ThreadMode::Act)?;
        let provider = engine
            .storage
            .list_providers()?
            .into_iter()
            .next()
            .ok_or("no builtin provider seeded")?;
        Ok(Self {
            _dir: dir,
            ws,
            engine,
            thread_id: thread.id,
            assistant_node_id: assistant.id,
            run_id: run.id,
            catalog,
            provider,
        })
    }
}

#[tokio::test]
async fn five_replay_safe_tools_execute_ten_sqlite_commits()
-> Result<(), Box<dyn std::error::Error>> {
    let fx = BatchFixture::open()?;
    let wake = Arc::new(Notify::new());
    let services = fx.engine.stream_services(&wake)?;
    let cancel_flag = Arc::new(AtomicBool::new(false));
    let keys = KeyRing::default();
    let mut rx = fx.engine.events_tx.subscribe();
    let calls: Vec<StoredToolCall> = (1..=5)
        .map(|idx| StoredToolCall {
            call_id: format!("call_{idx}"),
            name: "read".to_owned(),
            arguments_json: json!({ "path": format!("file_{idx}.txt") }).to_string(),
            thought_signature: None,
        })
        .collect();
    let mut step_seq = 0_u32;
    let commits_before = fx.engine.storage.write_commit_count();
    let outcome = execute_tool_batch(
        &fx.engine.storage,
        &services,
        &fx.engine.events_tx,
        &cancel_flag,
        &fx.catalog,
        &fx.thread_id,
        &fx.run_id,
        &fx.assistant_node_id,
        &mut step_seq,
        &calls,
        &HelperContext {
            provider: &fx.provider,
            keys: &keys,
            model: "test-chat-model",
            cancel_flag: &cancel_flag,
        },
        &RunApprovalPolicy::INTERACTIVE,
        None,
    )
    .await;
    let commits_used = fx.engine.storage.write_commit_count() - commits_before;

    assert_eq!(commits_used, 10);
    assert!(outcome.any_succeeded);
    assert!(!outcome.all_failed);
    let steps = fx.engine.storage.list_run_steps(&fx.run_id)?;
    assert_eq!(steps.len(), 5);
    assert!(steps.iter().all(|s| s.status == "completed"));
    let intents = fx.engine.storage.list_tool_execution_intents(&fx.run_id)?;
    assert_eq!(intents.len(), 5);
    assert!(
        intents
            .iter()
            .all(|i| i.state == ToolIntentState::Completed)
    );

    let mut committed_events = 0_usize;
    while let Ok(ev) = rx.try_recv() {
        if matches!(ev, EngineEvent::NodeCommitted { node } if node.role == NodeRole::Tool) {
            committed_events += 1;
        }
    }
    assert_eq!(committed_events, 5);
    Ok(())
}

#[tokio::test]
async fn pre_dispatch_failure_is_fail_closed_for_non_idempotent_and_fail_open_for_replay_safe()
-> Result<(), Box<dyn std::error::Error>> {
    let fx = BatchFixture::open()?;
    let wake = Arc::new(Notify::new());
    let services = fx.engine.stream_services(&wake)?;
    let cancel_flag = Arc::new(AtomicBool::new(false));
    let keys = KeyRing::default();
    let calls = vec![
        StoredToolCall {
            call_id: "call_edit".to_owned(),
            name: "edit".to_owned(),
            arguments_json: json!({
                "path": "file_1.txt",
                "old_text": "contents of file 1",
                "new_text": "MUTATED"
            })
            .to_string(),
            thought_signature: None,
        },
        StoredToolCall {
            call_id: "call_read".to_owned(),
            name: "read".to_owned(),
            arguments_json: json!({ "path": "file_1.txt" }).to_string(),
            thought_signature: None,
        },
    ];
    let mut step_seq = 0_u32;
    // Pass a nonexistent run_id so `commit_tool_pre_dispatch` fails with a real SQLite FK error.
    let outcome = execute_tool_batch(
        &fx.engine.storage,
        &services,
        &fx.engine.events_tx,
        &cancel_flag,
        &fx.catalog,
        &fx.thread_id,
        "nonexistent_run_id",
        &fx.assistant_node_id,
        &mut step_seq,
        &calls,
        &HelperContext {
            provider: &fx.provider,
            keys: &keys,
            model: "test-chat-model",
            cancel_flag: &cancel_flag,
        },
        &RunApprovalPolicy {
            policy: UnattendedPolicy::SandboxWorktreeAuto,
            sandbox: Some(fx.ws.clone()),
        },
        None,
    )
    .await;

    assert!(outcome.any_succeeded);
    let disk_contents = std::fs::read_to_string(fx.ws.join("file_1.txt"))?;
    assert_eq!(disk_contents, "contents of file 1\n");

    let nodes = fx.engine.storage.list_nodes(&fx.thread_id)?;
    let tool_nodes: Vec<_> = nodes.iter().filter(|n| n.role == NodeRole::Tool).collect();
    assert_eq!(tool_nodes.len(), 2);
    assert!(tool_nodes.first().is_some_and(|n| {
        n.content
            .contains("Tool execution aborted: durable intent journal unavailable.")
    }));
    assert!(
        tool_nodes
            .get(1)
            .is_some_and(|n| n.content.contains("contents of file 1"))
    );
    Ok(())
}

#[tokio::test]
async fn hook_blocked_tool_records_single_failed_step_and_result_atomically()
-> Result<(), Box<dyn std::error::Error>> {
    let fx = BatchFixture::open()?;
    let hooks_dir = fx.ws.join(".bistre");
    std::fs::create_dir_all(&hooks_dir)?;
    bistre_protocol::atomic_write_bytes(
        &hooks_dir.join("hooks.json"),
        br#"{"PreToolUse":[{"matcher":"*","command":"exit 1"}]}"#,
    )?;
    let wake = Arc::new(Notify::new());
    let services = fx.engine.stream_services(&wake)?;
    let cancel_flag = Arc::new(AtomicBool::new(false));
    let keys = KeyRing::default();
    let calls = vec![StoredToolCall {
        call_id: "call_blocked".to_owned(),
        name: "read".to_owned(),
        arguments_json: json!({ "path": "file_1.txt" }).to_string(),
        thought_signature: None,
    }];
    let mut step_seq = 0_u32;
    let commits_before = fx.engine.storage.write_commit_count();
    let outcome = execute_tool_batch(
        &fx.engine.storage,
        &services,
        &fx.engine.events_tx,
        &cancel_flag,
        &fx.catalog,
        &fx.thread_id,
        &fx.run_id,
        &fx.assistant_node_id,
        &mut step_seq,
        &calls,
        &HelperContext {
            provider: &fx.provider,
            keys: &keys,
            model: "test-chat-model",
            cancel_flag: &cancel_flag,
        },
        &RunApprovalPolicy::INTERACTIVE,
        None,
    )
    .await;
    let commits_used = fx.engine.storage.write_commit_count() - commits_before;

    assert_eq!(commits_used, 1);
    assert!(outcome.all_failed);
    let steps = fx.engine.storage.list_run_steps(&fx.run_id)?;
    assert_eq!(steps.len(), 1);
    assert_eq!(steps.first().map(|s| s.status.as_str()), Some("failed"));
    let intents = fx.engine.storage.list_tool_execution_intents(&fx.run_id)?;
    assert_eq!(intents, []);
    Ok(())
}

async fn run_steering_batch_fixture(
    lane: bistre_protocol::SteeringLane,
    content: &str,
    calls: &[StoredToolCall],
) -> Result<(BatchFixture, super::ToolBatchOutcome), Box<dyn std::error::Error>> {
    let fx = BatchFixture::open()?;
    let wake = Arc::new(Notify::new());
    let services = fx.engine.stream_services(&wake)?;
    let cancel_flag = Arc::new(AtomicBool::new(false));
    let keys = KeyRing::default();
    fx.engine.storage.enqueue_steering_message(
        fx.thread_id.clone(),
        Some(fx.run_id.clone()),
        content,
        "[]".to_owned(),
        lane,
    )?;
    let mut step_seq = 0_u32;
    let outcome = execute_tool_batch(
        &fx.engine.storage,
        &services,
        &fx.engine.events_tx,
        &cancel_flag,
        &fx.catalog,
        &fx.thread_id,
        &fx.run_id,
        &fx.assistant_node_id,
        &mut step_seq,
        calls,
        &HelperContext {
            provider: &fx.provider,
            keys: &keys,
            model: "test-chat-model",
            cancel_flag: &cancel_flag,
        },
        &RunApprovalPolicy::INTERACTIVE,
        None,
    )
    .await;
    Ok((fx, outcome))
}

#[tokio::test]
async fn steer_lane_skips_remaining_tools_with_paired_results_and_follow_up_does_not()
-> Result<(), Box<dyn std::error::Error>> {
    let calls: Vec<StoredToolCall> = (1..=3)
        .map(|idx| StoredToolCall {
            call_id: format!("call_steer_{idx}"),
            name: "read".to_owned(),
            arguments_json: json!({ "path": format!("file_{idx}.txt") }).to_string(),
            thought_signature: None,
        })
        .collect();

    // 1. A follow_up message must NOT interrupt the multi-tool batch.
    let (fx, follow_outcome) = run_steering_batch_fixture(
        bistre_protocol::SteeringLane::FollowUp,
        "After you finish, summarize",
        &calls,
    )
    .await?;
    assert!(!follow_outcome.steered);
    assert!(follow_outcome.any_succeeded);
    assert_eq!(fx.engine.storage.list_run_steps(&fx.run_id)?.len(), 3);

    // 2. A steer-lane message skips unstarted calls after call 0 settles and pairs every call_id.
    let (fx2, steer_outcome) = run_steering_batch_fixture(
        bistre_protocol::SteeringLane::Steer,
        "Stop reading and switch focus",
        &calls,
    )
    .await?;
    assert!(steer_outcome.steered);
    assert!(!steer_outcome.cancelled);
    assert!(steer_outcome.any_succeeded);
    // Only call 0 ran as a journaled step; calls 1 and 2 were skipped with paired Tool nodes.
    assert_eq!(fx2.engine.storage.list_run_steps(&fx2.run_id)?.len(), 1);
    let tool_nodes: Vec<_> = fx2
        .engine
        .storage
        .list_nodes(&fx2.thread_id)?
        .into_iter()
        .filter(|n| n.role == NodeRole::Tool)
        .collect();
    assert_eq!(tool_nodes.len(), 3);
    assert!(
        tool_nodes
            .first()
            .is_some_and(|n| n.content.contains("contents of file 1"))
    );
    assert!(
        tool_nodes
            .get(1)
            .is_some_and(|n| n.content.contains("Skipped"))
    );
    assert!(
        tool_nodes
            .get(2)
            .is_some_and(|n| n.content.contains("Skipped"))
    );
    for (idx, node) in tool_nodes.iter().enumerate() {
        let meta = node.provider_meta_json.as_deref().unwrap_or("");
        assert!(meta.contains(&format!("call_steer_{}", idx + 1)));
    }
    Ok(())
}
