//! Acceptance tests for the unified `AgentRunMachine` `RunEffect` interpreter,
//! persisted `BackoffWait`, auto-resume branch/counter hydration, and boot recovery intents.

use std::collections::HashMap;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use bistre_protocol::{
    BistreError, DiagnosticKey, MoneyMicros, NodeRole, ProviderDialect, RunStatus, RunStepKind,
    ThreadMode, ToolRiskTier, TrustPreset, UnattendedPolicy,
};
use bistre_storage::{AgentRunUpdate, CreateAgentRunParams, ToolExecutionIntent, ToolIntentState};
use serde_json::{Value, json};
use tempfile::tempdir;
use tokio::sync::Notify;

use crate::InProcessEngine;
use crate::agent::agent_tools::{ActiveToolCatalog, ToolPermission};
use crate::agent::delegate::{HelperConfig, HelperContext};
use crate::agent::subagent::runner::Helper;
use crate::agent::{RecoveryAction, reconcile_interrupted_runs};
use crate::credentials::KeyRing;
use crate::engine::durability::RecoveryReport;
use crate::engine::run_machine::RunEvent;
use crate::engine::run_machine::interpreter::wait_persisted_backoff;
use crate::engine::run_machine::recovery::consume_boot_recovery_report;
use crate::tests::test_support::{MockServer, Scripted, TEST_LOCAL_MODEL};
use crate::turn_context::utc_now_unix_ms;

type TestRes = Result<(), Box<dyn std::error::Error>>;

fn failing_tool_call_sse(call_id: &str) -> String {
    let chunk = json!({
        "choices": [{
            "index": 0,
            "delta": {
                "tool_calls": [{
                    "index": 0,
                    "id": call_id,
                    "type": "function",
                    "function": {
                        "name": "read",
                        "arguments": "{\"path\":\"definitely_missing_file_for_breaker_test.txt\"}"
                    }
                }]
            }
        }]
    });
    let done = json!({ "choices": [{ "index": 0, "delta": {}, "finish_reason": "tool_calls" }] });
    format!("data: {chunk}\n\ndata: {done}\n\ndata: [DONE]\n\n")
}

fn test_catalog(ws: &Path) -> ActiveToolCatalog {
    let schemas: Vec<Value> = ["read", "grep", "glob", "fs_list"]
        .into_iter()
        .map(|n| json!({ "name": n, "description": n, "parameters": { "type": "object" } }))
        .collect();
    ActiveToolCatalog {
        canonical_schemas: schemas,
        permissions: HashMap::from([("read".to_owned(), ToolPermission::Allow)]),
        trust_preset: TrustPreset::GuidedCraft,
        policy_unreadable: false,
        read_only: true,
        workspace_root: Some(ws.to_path_buf()),
        workspace_roots: vec![ws.to_path_buf()],
        hook_roots: vec![ws.to_path_buf()],
        mcp_dispatch: HashMap::new(),
        deferred_mcp_schemas: HashMap::new(),
        disabled_mcp_tools: Vec::new(),
        web_search_endpoint: None,
        manifest_frozen: false,
    }
}

fn primary_run_params(
    thread_id: &str,
    root_node_id: Option<String>,
    max_steps: u32,
) -> CreateAgentRunParams {
    CreateAgentRunParams {
        thread_id: thread_id.to_owned(),
        parent_run_id: None,
        root_node_id,
        mode: ThreadMode::Act,
        max_steps,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    }
}

#[tokio::test]
async fn subagent_breaker_halts_at_limit() -> TestRes {
    let dir = tempdir()?;
    let engine =
        InProcessEngine::open_for_test(dir.path(), crate::http_clients::provider_client()?)?;
    let wake = Arc::new(Notify::new());
    let services = engine.stream_services(&wake)?;
    let thread =
        engine
            .storage
            .create_thread(None, "Subagent breaker", ThreadMode::Act, None, None)?;
    let server = MockServer::start(vec![
        Scripted::sse(failing_tool_call_sse("call_1")),
        Scripted::sse(failing_tool_call_sse("call_2")),
        Scripted::sse(failing_tool_call_sse("call_3")),
        Scripted::sse(
            "data: {\"choices\":[{\"delta\":{\"content\":\"SHOULD_NOT_RUN\"}}]}\n\ndata: [DONE]\n\n",
        ),
    ])
    .await?;
    let provider = engine
        .create_provider(
            "Mock Local".to_owned(),
            ProviderDialect::CustomOpenAi,
            format!("{}/v1", server.base()),
            TEST_LOCAL_MODEL.to_owned(),
            String::new(),
            String::new(),
            None,
        )
        .await?;
    let cancel = Arc::new(AtomicBool::new(false));
    let keys = KeyRing::default();
    let ctx = HelperContext {
        provider: &provider,
        keys: &keys,
        model: TEST_LOCAL_MODEL,
        cancel_flag: &cancel,
    };
    let tools = test_catalog(dir.path());
    let helper = Helper {
        storage: &engine.storage,
        services: &services,
        events_tx: &engine.events_tx,
        ctx: &ctx,
        tools: &tools,
        cfg: HelperConfig {
            system_prompt: "You are a test helper.".to_owned(),
            max_steps: 8,
            build_env: None,
            handoff_ledgers: bistre_protocol::stage_handoff::StageHandoffLedgers::default(),
            initial_cost: MoneyMicros::ZERO,
            deadline: Some(Duration::from_secs(15)),
        },
        thread_id: &thread.id,
        run_id: "parent-run-1",
        sub_run_id: None,
        child_run_id: "child-breaker-1".to_owned(),
        index: 0,
    };
    let outcome = helper.run_task("Read the missing file").await;
    assert!(outcome.result.is_err());
    let reqs = server.finish().await;
    assert_eq!(reqs.len(), 3);
    Ok(())
}

#[tokio::test]
async fn persisted_backoff_reconciles_wait_until() -> TestRes {
    let dir = tempdir()?;
    let engine =
        InProcessEngine::open_for_test(dir.path(), crate::http_clients::provider_client()?)?;
    let wake = Arc::new(Notify::new());
    let services = engine.stream_services(&wake)?;
    let thread = engine
        .storage
        .create_thread(None, "Backoff test", ThreadMode::Act, None, None)?;
    let root = engine.storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "hi".to_owned(),
        None,
    )?;
    let run = engine
        .storage
        .create_agent_run(primary_run_params(&thread.id, Some(root.id), 8))?;
    let cancel = Arc::new(AtomicBool::new(false));
    let err = BistreError {
        key: DiagnosticKey::ProviderRateLimited,
        detail_code: Some("retry_after_ms=60000".to_owned()),
    };
    let st_bg = Arc::clone(&engine.storage);
    let svc_bg = services.clone();
    let tx_bg = engine.events_tx.clone();
    let cancel_bg = Arc::clone(&cancel);
    let tid = thread.id.clone();
    let rid = run.id.clone();
    let handle = tokio::spawn(async move {
        wait_persisted_backoff(
            &st_bg,
            &svc_bg,
            &tx_bg,
            &cancel_bg,
            (&tid, Some(rid.as_str()), "scope:test", true),
            (Some(&err), 60_000, 1),
        )
        .await
    });
    let mut persisted = None;
    for _ in 0..40 {
        if let Some(rec) = engine.storage.get_agent_run(&run.id)?
            && rec.status == RunStatus::BackoffWait
        {
            persisted = Some(rec);
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    let rec = persisted.ok_or("expected RunStatus::BackoffWait to be persisted")?;
    assert_eq!(rec.status, RunStatus::BackoffWait);
    let retry_after_ms = rec
        .retry_after_ms
        .ok_or("expected non-null retry_after_ms")?;
    assert!(retry_after_ms > utc_now_unix_ms());
    let settings = engine.storage.load_settings()?;
    let actions = reconcile_interrupted_runs(
        &engine.storage,
        &settings,
        &engine.events_tx,
        MoneyMicros::ZERO,
    )?;
    assert_eq!(
        actions,
        vec![RecoveryAction::WaitUntil {
            run_id: run.id.clone(),
            retry_after_ms,
        }]
    );
    cancel.store(true, Ordering::SeqCst);
    services.wake.notify_waiters();
    let ev = handle.await?;
    assert!(matches!(ev, RunEvent::CancelRequested));
    Ok(())
}

fn seed_resumable_branch(
    st: &bistre_storage::StorageHandle,
    thread_id: &str,
    prior_cost: MoneyMicros,
) -> Result<(String, String, String), Box<dyn std::error::Error>> {
    let root = st.append_node(
        thread_id.to_owned(),
        None,
        NodeRole::User,
        "step 0".to_owned(),
        None,
    )?;
    let a1 = st.append_node(
        thread_id.to_owned(),
        Some(root.id.clone()),
        NodeRole::Assistant,
        "part 1".to_owned(),
        None,
    )?;
    let u2 = st.append_node(
        thread_id.to_owned(),
        Some(a1.id),
        NodeRole::User,
        "step 2".to_owned(),
        None,
    )?;
    let run = st.create_agent_run(primary_run_params(thread_id, Some(root.id.clone()), 8))?;
    let patch = AgentRunUpdate {
        step_index: Some(2),
        cost_micros: Some(prior_cost),
        ..AgentRunUpdate::default()
    };
    st.update_agent_run(run.id.clone(), patch)?;
    for seq in 0..3_u32 {
        st.record_run_step(
            run.id.clone(),
            seq,
            RunStepKind::LlmCall,
            TEST_LOCAL_MODEL.to_owned(),
            ToolRiskTier::Tier0ReadOnly,
            format!("prev-{seq}"),
            "completed".to_owned(),
            "{}".to_owned(),
            "{}".to_owned(),
            1,
            Some(utc_now_unix_ms()),
        )?;
    }
    Ok((root.id, u2.id, run.id))
}

#[tokio::test]
async fn auto_resume_hydrates_latest_branch() -> TestRes {
    let dir = tempdir()?;
    let engine =
        InProcessEngine::open_for_test(dir.path(), crate::http_clients::provider_client()?)?;
    let server = MockServer::start(vec![Scripted::sse(
        "data: {\"choices\":[{\"delta\":{\"content\":\"resumed cleanly\"}}]}\n\ndata: [DONE]\n\n",
    )])
    .await?;
    let custom = engine
        .create_provider(
            "Mock Resume".to_owned(),
            ProviderDialect::CustomOpenAi,
            format!("{}/v1", server.base()),
            TEST_LOCAL_MODEL.to_owned(),
            String::new(),
            String::new(),
            None,
        )
        .await?;
    let mut settings = engine.storage.load_settings()?;
    settings.active_provider_id = custom.id;
    engine.storage.save_settings(settings)?;
    let thread = engine
        .create_thread(None, "Auto resume".to_owned(), ThreadMode::Act, None, None)
        .await?;
    let st = &engine.storage;
    let prior_cost = MoneyMicros::from_micros(4_200);
    let (root_id, user2_id, run_id) = seed_resumable_branch(st, &thread.id, prior_cost)?;
    engine.resume_auto_resumed_run(&run_id, &thread.id);
    let mut finished = None;
    for _ in 0..100 {
        if let Some(rec) = st.get_agent_run(&run_id)?
            && matches!(
                rec.status,
                RunStatus::Completed | RunStatus::Failed | RunStatus::Cancelled
            )
        {
            finished = Some(rec);
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let rec = finished.ok_or("expected auto-resumed run to finish")?;
    assert_eq!(rec.status, RunStatus::Completed);
    assert!(rec.step_index >= 2);
    assert!(rec.cost_micros >= prior_cost);
    let nodes = st.list_nodes(&thread.id)?;
    let latest = nodes.last().ok_or("expected committed assistant node")?;
    assert_eq!(latest.role, NodeRole::Assistant);
    assert_eq!(latest.parent_id.as_deref(), Some(user2_id.as_str()));
    assert_ne!(latest.parent_id.as_deref(), Some(root_id.as_str()));
    let steps = st.list_run_steps(&run_id)?;
    assert!(steps.iter().any(|s| s.step_index >= 3));
    assert_eq!(server.finish().await.len(), 1);
    Ok(())
}

#[test]
fn boot_recovery_keeps_intents_uncompleted() -> TestRes {
    let dir = tempdir()?;
    let engine =
        InProcessEngine::open_for_test(dir.path(), crate::http_clients::provider_client()?)?;
    let st = &engine.storage;
    let thread = st.create_thread(None, "Boot recovery", ThreadMode::Act, None, None)?;
    let root = st.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "go".to_owned(),
        None,
    )?;
    let failed_run =
        st.create_agent_run(primary_run_params(&thread.id, Some(root.id.clone()), 4))?;
    st.update_agent_run(
        failed_run.id.clone(),
        AgentRunUpdate {
            status: Some(RunStatus::Failed),
            error_key: Some(Some(DiagnosticKey::RunInterrupted.as_key().to_owned())),
            ..AgentRunUpdate::default()
        },
    )?;
    let live_run = st.create_agent_run(primary_run_params(&thread.id, Some(root.id), 4))?;
    let now = utc_now_unix_ms();
    let i1 = ToolExecutionIntent {
        run_id: failed_run.id.clone(),
        tool_call_id: "call_failed_run".to_owned(),
        idempotency_key: "k1".to_owned(),
        replay_safe: true,
        state: ToolIntentState::Pending,
        updated_at_ms: now,
    };
    let i2 = ToolExecutionIntent {
        run_id: live_run.id.clone(),
        tool_call_id: "call_live_run".to_owned(),
        idempotency_key: "k2".to_owned(),
        replay_safe: true,
        state: ToolIntentState::Pending,
        updated_at_ms: now,
    };
    st.upsert_tool_execution_intent(i1.clone())?;
    st.upsert_tool_execution_intent(i2.clone())?;
    let report = RecoveryReport {
        interrupted_run_ids: vec![failed_run.id.clone()],
        replayable_tool_intents: vec![i1, i2],
        ..RecoveryReport::default()
    };
    let summary = consume_boot_recovery_report(st, &engine.events_tx, report, now)?;
    assert_eq!(summary.replayed_safe_intents, Vec::<String>::new());
    let failed_intents = st.list_tool_execution_intents(&failed_run.id)?;
    let live_intents = st.list_tool_execution_intents(&live_run.id)?;
    assert_eq!(failed_intents.len(), 1);
    assert_eq!(
        failed_intents.first().map(|i| i.state),
        Some(ToolIntentState::Failed)
    );
    assert_eq!(live_intents.len(), 1);
    assert_eq!(
        live_intents.first().map(|i| i.state),
        Some(ToolIntentState::Pending)
    );
    assert!(
        failed_intents
            .iter()
            .chain(&live_intents)
            .all(|i| i.state != ToolIntentState::Completed)
    );
    Ok(())
}
