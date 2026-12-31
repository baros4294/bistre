//! Deterministic offline golden replay evaluation suite exercising production
//! `InProcessEngine`, `DurableRun`, `execute_tool_batch`, `run_commit.rs`,
//! `reactive_wakeup.rs`, `agent/subagent/runner.rs`, `agent/delegate.rs`,
//! `agent/subagent/control.rs`, `agent/subagent/worktree.rs`, and `mcp/agent_dispatch.rs`.

use std::sync::Arc;
use std::time::Duration;

use crate::eval_support::{
    CrashPowerFixture, EvalResult, McpFailoverFixture, OverflowCompactionFixture, PlanModeFixture,
    PrefetchFixture, ReplayEngineSpec, ReplayEnv, RunFixture, ScriptedTransport, SteerFixture,
    ToolFailureBreakerFixture, WaitingApprovalFixture, build_replay_engine, build_turns,
    latest_assistant_text, load_fixture, spawn_blocking_mcp_server, spawn_mcp_failover_server,
    wait_for_run_finished, write_sandbox_file, write_workspace_files,
};
use bistre_core::run_machine::transitions::{transition_agent_run, validate_run_status_transition};
use bistre_core::run_machine::{FinishKind, ManualClock, StoredToolCall, StreamOutcome};
use bistre_core::{InProcessEngine, VaultKey};
use bistre_protocol::{
    DiagnosticKey, EngineEvent, NodeRole, RunStatus, SteeringLane, SystemPowerEvent, ThreadMode,
    ToolApprovalDecision, TrustPreset,
};
use bistre_storage::{AgentRunUpdate, ToolIntentState};

async fn run_multistep_once(
    fx: &RunFixture,
) -> EvalResult<(
    RunStatus,
    String,
    Vec<String>,
    Vec<bistre_protocol::NodeRecord>,
    String,
)> {
    let transport = ScriptedTransport::primary_only(build_turns(&fx.llm_turns));
    let env = ReplayEnv::open(
        transport,
        &ReplayEngineSpec::new(fx.initial_clock_ms, &fx.model),
    )
    .await?;
    write_sandbox_file(
        env.ws_path()?,
        "Cargo.toml",
        "[package]\nname = \"bistre-core\"\n",
    )?;
    let (cancelled, failed, _) = env.run_prompt(fx.user_prompt.clone()).await?;
    assert!(!cancelled && !failed);
    let run = env.primary_run()?;
    let req_ids = env
        .transport
        .recorded_requests()
        .await
        .into_iter()
        .map(|r| r.request_id)
        .collect();
    let nodes = env.engine.storage().list_nodes(&env.thread_id)?;
    let text = env.assistant_text()?;
    env.shutdown().await?;
    Ok((run.status, text, req_ids, nodes, run.id))
}

#[tokio::test]
async fn eval_tool_loop_deterministic() -> EvalResult {
    let fx: RunFixture = load_fixture("v1_multistep_tool_loop.json")?;
    assert_eq!(fx.schema_version, 1);
    let (status_a, text_a, reqs_a, nodes_a, run_id_a) = run_multistep_once(&fx).await?;
    let (status_b, text_b, reqs_b, _, run_id_b) = run_multistep_once(&fx).await?;
    assert_eq!(status_a.as_str(), fx.expected.final_status);
    assert_eq!(text_a, fx.expected.final_assistant_text);
    assert_eq!(reqs_a.len(), fx.expected.request_id_suffixes.len());
    for (req_id, suffix) in reqs_a.iter().zip(&fx.expected.request_id_suffixes) {
        assert_eq!(req_id, &format!("{run_id_a}{suffix}"));
    }
    let tool_nodes: Vec<_> = nodes_a
        .iter()
        .filter(|n| n.role == NodeRole::Tool)
        .collect();
    assert_eq!(tool_nodes.len(), 1);
    let first_tool = tool_nodes.first().ok_or("missing tool node")?;
    for forbidden in &fx.expected.forbidden_tool_substrings {
        assert!(!first_tool.content.contains(forbidden));
    }
    let norm = |reqs: &[String], id: &str| -> Vec<String> {
        reqs.iter().map(|r| r.replace(id, "<RUN>")).collect()
    };
    assert_eq!(
        (status_a, text_a, norm(&reqs_a, &run_id_a)),
        (status_b, text_b, norm(&reqs_b, &run_id_b))
    );
    Ok(())
}

#[tokio::test]
async fn eval_prefetch_durability_transitions() -> EvalResult {
    let fx: PrefetchFixture = load_fixture("v1_prefetch_durability.json")?;
    assert_eq!(fx.schema_version, 1);
    let mut turn1 = StreamOutcome::default();
    turn1.full_text = "Prefetching alpha.txt and beta.txt.".to_owned();
    turn1.finish = Some(FinishKind::ToolUse);
    turn1.dispatched = true;
    turn1.tool_calls = fx
        .prefetch_calls
        .iter()
        .map(|c| StoredToolCall {
            call_id: c.call_id.clone(),
            name: c.name.clone(),
            arguments_json: c.arguments_json.clone(),
            thought_signature: None,
        })
        .collect();
    let mut turn2 = StreamOutcome::default();
    turn2.full_text = "Both files read via parallel prefetch.".to_owned();
    turn2.finish = Some(FinishKind::Stop);
    turn2.dispatched = true;
    let env = ReplayEnv::open(
        ScriptedTransport::primary_only(vec![Ok(turn1), Ok(turn2)]),
        &ReplayEngineSpec::new(fx.initial_clock_ms, &fx.model),
    )
    .await?;
    write_sandbox_file(env.ws_path()?, "alpha.txt", "alpha data\n")?;
    write_sandbox_file(env.ws_path()?, "beta.txt", "beta data\n")?;
    let (cancelled, failed, _) = env.run_prompt("Read alpha and beta".to_owned()).await?;
    assert!(!cancelled && !failed);
    let run = env.primary_run()?;
    assert_eq!(run.status, RunStatus::Completed);
    let intents = env.engine.storage().list_tool_execution_intents(&run.id)?;
    assert_eq!(intents.len(), fx.expected.expected_intent_count);
    assert!(
        intents
            .iter()
            .all(|i| i.state == ToolIntentState::Completed)
    );
    assert!(
        validate_run_status_transition(&run.id, RunStatus::Completed, RunStatus::Running).is_err()
    );
    let err = transition_agent_run(
        &env.engine.storage(),
        &run.id,
        AgentRunUpdate {
            status: Some(RunStatus::Running),
            ..AgentRunUpdate::default()
        },
    )
    .err()
    .ok_or("expected illegal transition error")?;
    assert_eq!(err.key, DiagnosticKey::InvalidInput);
    assert_eq!(
        err.detail_code.as_deref(),
        Some(fx.expected.illegal_transition_error.as_str())
    );
    env.shutdown().await
}

#[tokio::test]
async fn eval_steer_interruption_dual_lane() -> EvalResult {
    let fx: SteerFixture = load_fixture("v1_steer_interruption.json")?;
    assert_eq!(fx.schema_version, 1);
    let env = ReplayEnv::open(
        ScriptedTransport::primary_only(build_turns(&fx.llm_turns)),
        &ReplayEngineSpec::new(fx.initial_clock_ms, &fx.model),
    )
    .await?;
    write_workspace_files(env.ws_path()?, &fx.workspace_files)?;
    env.engine
        .enqueue_steering(
            env.thread_id.clone(),
            fx.steer_message.clone(),
            SteeringLane::Steer,
            Vec::new(),
            Vec::new(),
        )
        .await?;
    let (cancelled, failed, _) = env.run_prompt(fx.user_prompt.clone()).await?;
    assert!(!cancelled && !failed);
    assert_eq!(env.primary_run()?.status.as_str(), fx.expected.final_status);
    assert_eq!(env.assistant_text()?, fx.expected.final_assistant_text);
    let nodes = env.engine.storage().list_nodes(&env.thread_id)?;
    let saw_steer = nodes
        .iter()
        .any(|n| n.role == NodeRole::User && n.content.contains(&fx.steer_message));
    assert_eq!(saw_steer, fx.expected.expected_steer_injected);
    assert!(nodes.iter().any(|n| {
        n.role == NodeRole::Tool && (n.content.contains("skipped") || n.content.contains("Skipped"))
    }));
    env.shutdown().await
}

async fn run_approval_case(
    fx: &WaitingApprovalFixture,
    case: &crate::eval_support::ApprovalCase,
    decision: ToolApprovalDecision,
) -> EvalResult {
    let env = ReplayEnv::open(
        ScriptedTransport::primary_only(build_turns(&case.llm_turns)),
        &ReplayEngineSpec::new(fx.initial_clock_ms, &fx.model).with_trust(TrustPreset::Strict),
    )
    .await?;
    write_workspace_files(env.ws_path()?, &fx.workspace_files)?;
    let mut approve_rx = env.engine.subscribe_events();
    let (eng_clone, tid) = (Arc::clone(&env.engine), env.thread_id.clone());
    let responder = bistre_core::task_spawn::spawn_erased_value(async move {
        let mut saw_waiting = false;
        while let Ok(ev) = approve_rx.recv().await {
            if let EngineEvent::ToolApprovalRequested {
                ref thread_id,
                ref run_id,
                ref call_id,
                ..
            } = ev
                && thread_id == &tid
            {
                let status = match eng_clone.storage().get_agent_run(run_id) {
                    Ok(Some(run)) => Some(run.status),
                    Ok(None) | Err(_) => None,
                };
                if status == Some(RunStatus::WaitingApproval)
                    && eng_clone
                        .respond_tool_approval_scoped(
                            thread_id.clone(),
                            run_id.clone(),
                            call_id.clone(),
                            decision,
                        )
                        .await
                        .is_ok()
                {
                    saw_waiting = true;
                }
            } else if matches!(ev, EngineEvent::RunFinished { thread_id, .. } if thread_id == tid) {
                break;
            }
        }
        saw_waiting
    });
    let (cancelled, failed, events) = env.run_prompt(case.user_prompt.clone()).await?;
    let saw_waiting = responder.await?;
    assert!(!cancelled && !failed && saw_waiting);
    let statuses: Vec<RunStatus> = events
        .iter()
        .filter_map(|ev| match ev {
            EngineEvent::RunStateChanged { run } if run.thread_id == env.thread_id => {
                Some(run.status)
            }
            _ => None,
        })
        .collect();
    let wait_pos = statuses
        .iter()
        .position(|s| *s == RunStatus::WaitingApproval);
    let resume_pos = wait_pos.and_then(|i| {
        statuses
            .get(i + 1..)
            .and_then(|tail| tail.iter().position(|s| *s == RunStatus::Running))
    });
    assert!(wait_pos.is_some() && resume_pos.is_some());
    assert_eq!(statuses.last().copied(), Some(RunStatus::Completed));
    assert_eq!(env.assistant_text()?, case.expected_assistant_text);
    assert_eq!(
        bistre_protocol::read_bounded_to_string(
            &env.ws_path()?.join("target.txt"),
            16 * 1024 * 1024
        )?,
        case.expected_file_content
    );
    env.shutdown().await
}

#[tokio::test]
async fn eval_waiting_approval_lifecycle() -> EvalResult {
    let fx: WaitingApprovalFixture = load_fixture("v1_waiting_approval.json")?;
    assert_eq!(fx.schema_version, 1);
    run_approval_case(&fx, &fx.grant_case, ToolApprovalDecision::ApproveOnce).await?;
    run_approval_case(&fx, &fx.deny_case, ToolApprovalDecision::Deny).await
}

#[tokio::test]
async fn eval_plan_mode_pauses() -> EvalResult {
    let fx: PlanModeFixture = load_fixture("v1_plan_mode_pauses.json")?;
    assert_eq!(fx.schema_version, 1);
    for case in [&fx.ask_user_case, &fx.exit_plan_case] {
        let env = ReplayEnv::open(
            ScriptedTransport::primary_only(build_turns(&case.llm_turns)),
            &ReplayEngineSpec::new(fx.initial_clock_ms, &fx.model).with_mode(ThreadMode::Plan),
        )
        .await?;
        let (cancelled, failed, _) = env.run_prompt(case.user_prompt.clone()).await?;
        assert!(!cancelled && !failed);
        assert_eq!(
            env.transport.recorded_requests().await.len(),
            case.expected_llm_calls
        );
        let nodes = env.engine.storage().list_nodes(&env.thread_id)?;
        assert!(nodes.iter().any(|n| {
            n.role == NodeRole::Tool
                && n.provider_meta_json
                    .as_deref()
                    .is_some_and(|m| m.contains(&case.expected_tool_name))
        }));
        env.shutdown().await?;
    }
    Ok(())
}

#[tokio::test]
async fn eval_tool_failure_breaker() -> EvalResult {
    let fx: ToolFailureBreakerFixture = load_fixture("v1_tool_failure_breaker.json")?;
    assert_eq!(fx.schema_version, 1);
    let env = ReplayEnv::open(
        ScriptedTransport::primary_only(build_turns(&fx.llm_turns)),
        &ReplayEngineSpec::new(fx.initial_clock_ms, &fx.model),
    )
    .await?;
    let (cancelled, failed, events) = env.run_prompt(fx.user_prompt.clone()).await?;
    assert!(!cancelled && failed);
    assert_eq!(env.primary_run()?.status.as_str(), fx.expected.final_status);
    assert_eq!(
        env.transport.recorded_requests().await.len(),
        fx.expected.expected_llm_calls
    );
    assert!(events.iter().any(|ev| matches!(
        ev,
        EngineEvent::DiagnosticRaised { key: DiagnosticKey::InternalError, detail_code: Some(code) }
            if code == &fx.expected.expected_error_detail
    )));
    env.shutdown().await
}

#[tokio::test]
async fn eval_crash_power_recovery_durable_run() -> EvalResult {
    let fx: CrashPowerFixture = load_fixture("v1_crash_power_recovery.json")?;
    assert_eq!(fx.schema_version, 1);
    let (data_dir, ws_dir) = (tempfile::tempdir()?, tempfile::tempdir()?);
    write_workspace_files(ws_dir.path(), &fx.workspace_files)?;
    let (key_a, key_b) = (
        VaultKey::from_slice(&[9_u8; 32])?,
        VaultKey::from_slice(&[9_u8; 32])?,
    );
    let (engine_a, _) = build_replay_engine(
        data_dir.path(),
        Some(ws_dir.path()),
        ScriptedTransport::primary_only(build_turns(&fx.boot_recovery.pre_crash_turns)),
        &ReplayEngineSpec::new(fx.initial_clock_ms, &fx.model),
        Some(key_a),
    )
    .await?;
    let thread = engine_a
        .create_thread(None, "eval-crash".to_owned(), ThreadMode::Act, None, None)
        .await?;
    let mut rx_a = engine_a.subscribe_events();
    engine_a
        .send_and_stream_reply(
            thread.id.clone(),
            None,
            fx.boot_recovery.user_prompt.clone(),
        )
        .await?;
    let (_c_a, _f_a, _ev_a) = wait_for_run_finished(&mut rx_a, &thread.id).await?;
    engine_a.shutdown().await?;

    let engine_b = InProcessEngine::replay_builder(data_dir.path())
        .with_transport(ScriptedTransport::primary_only(build_turns(
            &fx.boot_recovery.resume_turns,
        )))
        .with_clock(Arc::new(ManualClock::new(fx.initial_clock_ms + 5_000)))
        .with_workspace(ws_dir.path())
        .with_vault_key(key_b)
        .build()?;
    let mut rx_b = engine_b.subscribe_events();
    engine_b
        .send_and_stream_reply(thread.id.clone(), None, "Continue after restart".to_owned())
        .await?;
    let (c_b, f_b, _) = wait_for_run_finished(&mut rx_b, &thread.id).await?;
    assert!(!c_b && !f_b);
    assert_eq!(
        latest_assistant_text(&engine_b, &thread.id)?,
        fx.boot_recovery.expected_resumed_text
    );
    engine_b.shutdown().await?;

    let pwr = ReplayEnv::open(
        ScriptedTransport::primary_only(build_turns(&fx.power_recovery.turns)),
        &ReplayEngineSpec::new(fx.initial_clock_ms, &fx.model).with_trust(TrustPreset::Strict),
    )
    .await?;
    write_workspace_files(pwr.ws_path()?, &fx.workspace_files)?;
    let mut pwr_rx = pwr.engine.subscribe_events();
    pwr.engine
        .send_and_stream_reply(
            pwr.thread_id.clone(),
            None,
            fx.power_recovery.user_prompt.clone(),
        )
        .await?;
    tokio::time::timeout(Duration::from_secs(5), async {
        while let Ok(ev) = pwr_rx.recv().await {
            if matches!(ev, EngineEvent::ToolApprovalRequested { .. }) {
                break;
            }
        }
    })
    .await?;
    pwr.engine
        .reconcile_power_event(SystemPowerEvent::WillSuspend)?;
    pwr.engine
        .reconcile_power_event(SystemPowerEvent::DidResume)?;
    assert_eq!(
        pwr.primary_run()?.status.as_str(),
        fx.power_recovery.expected_after_power_status
    );
    pwr.shutdown().await
}

#[tokio::test]
async fn eval_mcp_transport_failover() -> EvalResult {
    let fx: McpFailoverFixture = load_fixture("v1_mcp_failover.json")?;
    assert_eq!(fx.schema_version, 1);
    let (mcp_url, server_handle) =
        spawn_mcp_failover_server(fx.remote_tool_name.clone(), fx.tool_result_text.clone()).await?;
    let env = ReplayEnv::open(
        ScriptedTransport::primary_only(build_turns(&fx.llm_turns)),
        &ReplayEngineSpec::new(fx.initial_clock_ms, &fx.model).without_ws(),
    )
    .await?;
    let server_cfg = bistre_core::mcp::McpServerConfig {
        id: fx.server_id.clone(),
        name: fx.server_name.clone(),
        transport: "http".to_owned(),
        command: String::new(),
        args: Vec::new(),
        url: mcp_url,
        enabled: true,
        env: std::collections::BTreeMap::new(),
        env_secret_keys: Vec::new(),
        auth_mode: String::new(),
    };
    env.engine.storage().set_kv_meta(
        "agent.mcp_servers".to_owned(),
        serde_json::to_string(&vec![server_cfg.clone()])?,
    )?;
    let report = env.engine.discover_mcp_server(server_cfg).await?;
    assert_eq!(
        report.negotiated_protocol,
        fx.expected.expected_negotiated_protocol
    );
    let (cancelled, failed, _) = env.run_prompt(fx.user_prompt.clone()).await?;
    assert!(!cancelled && !failed);
    assert_eq!(env.primary_run()?.status.as_str(), fx.expected.final_status);
    assert_eq!(env.assistant_text()?, fx.expected.final_assistant_text);
    let nodes = env.engine.storage().list_nodes(&env.thread_id)?;
    assert!(
        nodes
            .iter()
            .any(|n| n.role == NodeRole::Tool && n.content.contains(&fx.tool_result_text))
    );
    server_handle.abort();
    env.shutdown().await
}

#[tokio::test]
async fn eval_overflow_compaction_recovery() -> EvalResult {
    let fx: OverflowCompactionFixture = load_fixture("v1_overflow_compaction.json")?;
    assert_eq!(fx.schema_version, 1);
    let env = ReplayEnv::open(
        ScriptedTransport::primary_only(build_turns(&fx.llm_turns)),
        &ReplayEngineSpec::new(fx.initial_clock_ms, &fx.model).without_ws(),
    )
    .await?;
    let mut parent: Option<String> = None;
    for pair in 0..fx.seed_pairs {
        let u = env.engine.storage().append_node(
            env.thread_id.clone(),
            parent,
            NodeRole::User,
            format!("Seed user turn {pair}: discussing context compaction details."),
            None,
        )?;
        let a = env.engine.storage().append_node(
            env.thread_id.clone(),
            Some(u.id),
            NodeRole::Assistant,
            format!("Seed assistant reply {pair}: recording findings for summary."),
            None,
        )?;
        parent = Some(a.id);
    }
    let mut rx = env.engine.subscribe_events();
    env.engine
        .send_and_stream_reply(env.thread_id.clone(), parent, fx.user_prompt.clone())
        .await?;
    let (cancelled, failed, _) = wait_for_run_finished(&mut rx, &env.thread_id).await?;
    assert!(!cancelled && !failed);
    assert_eq!(env.primary_run()?.status.as_str(), fx.expected.final_status);
    assert_eq!(env.assistant_text()?, fx.expected.final_assistant_text);
    let reqs = env.transport.recorded_requests().await;
    assert_eq!(reqs.len(), fx.expected.expected_llm_calls);
    assert!(
        reqs.get(1)
            .zip(reqs.first())
            .is_some_and(|(second, first)| second.history.len() < first.history.len())
    );
    let dag = env.engine.storage().load_thread_dag(&env.thread_id)?;
    assert!(dag.get_ref(&env.thread_id, "folded").is_none());
    let main_records = bistre_protocol::dag::project_dag_ref_records(&dag, &env.thread_id, "main")?
        .ok_or("missing main ref")?;
    assert!(main_records.iter().any(|r| {
        r.provider_meta_json
            .as_deref()
            .is_some_and(|m| m.contains("\"branch_fold\":true"))
    }));
    env.shutdown().await
}

fn seed_indeterminate_tool_run(env: &ReplayEnv, call_id: &str) -> EvalResult<String> {
    let st = env.engine.storage();
    let root = st.append_node(
        env.thread_id.clone(),
        None,
        NodeRole::User,
        "Run the deploy command.".to_owned(),
        None,
    )?;
    let asst_meta = serde_json::json!({
        "tool_calls": [{
            "call_id": call_id,
            "name": "shell",
            "arguments_json": "{\"command\":\"echo deployed\"}"
        }]
    })
    .to_string();
    st.append_node(
        env.thread_id.clone(),
        Some(root.id.clone()),
        NodeRole::Assistant,
        "Executing deploy.".to_owned(),
        Some(asst_meta),
    )?;
    let run = st.create_agent_run(bistre_storage::CreateAgentRunParams {
        thread_id: env.thread_id.clone(),
        parent_run_id: None,
        root_node_id: Some(root.id),
        mode: ThreadMode::Act,
        max_steps: 4,
        unattended_policy: bistre_protocol::UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    let idem = format!("{}:tool:{call_id}", run.id);
    st.record_run_step(
        run.id.clone(),
        1,
        bistre_protocol::RunStepKind::ToolCall,
        "shell".to_owned(),
        bistre_protocol::ToolRiskTier::Tier2ExternalSideEffect,
        idem.clone(),
        bistre_protocol::RunStepStatus::Running,
        "{\"command\":\"echo deployed\"}".to_owned(),
        "{}".to_owned(),
        0,
        None,
    )?;
    st.upsert_tool_execution_intent(bistre_storage::ToolExecutionIntent {
        run_id: run.id.clone(),
        tool_call_id: call_id.to_owned(),
        idempotency_key: idem,
        replay_safe: false,
        state: ToolIntentState::Indeterminate,
        updated_at_ms: 1_700_009_000_000,
    })?;
    st.update_agent_run(
        run.id.clone(),
        AgentRunUpdate {
            status: Some(RunStatus::IndeterminateHalt),
            ..AgentRunUpdate::default()
        },
    )?;
    Ok(run.id)
}

#[tokio::test]
async fn eval_resolve_indeterminate_run_resumes_worker() -> EvalResult {
    let mut turn = StreamOutcome::default();
    turn.full_text = "Resumed after indeterminate halt.".to_owned();
    turn.finish = Some(FinishKind::Stop);
    turn.dispatched = true;
    let env = ReplayEnv::open(
        ScriptedTransport::primary_only(vec![Ok(turn)]),
        &ReplayEngineSpec::new(1_700_009_000_000, "test-chat-model").without_ws(),
    )
    .await?;
    let run_id = seed_indeterminate_tool_run(&env, "call_indet_1")?;
    let mut rx = env.engine.subscribe_events();
    let resolved = env.engine.resolve_indeterminate_run(run_id, true).await?;
    assert_eq!(resolved.status, RunStatus::Running);
    let (cancelled, failed, events) = wait_for_run_finished(&mut rx, &env.thread_id).await?;
    assert!(!cancelled && !failed);
    assert_eq!(env.primary_run()?.status, RunStatus::Completed);
    assert_eq!(env.assistant_text()?, "Resumed after indeterminate halt.");
    assert!(events.iter().any(|ev| matches!(
        ev,
        EngineEvent::NodeCommitted { node }
            if node.role == NodeRole::Tool
                && node.provider_meta_json.as_deref().is_some_and(|m| {
                    m.contains("\"call_indet_1\"") && m.contains("\"is_error\":false")
                })
    )));
    let reqs = env.transport.recorded_requests().await;
    assert_eq!(reqs.len(), 1);
    let req = reqs.first().ok_or("missing resumed LLM request")?;
    assert!(req.history.iter().any(|n| {
        n.role == NodeRole::Tool
            && n.content.contains("confirmed")
            && n.provider_meta_json
                .as_deref()
                .is_some_and(|m| m.contains("\"call_indet_1\"") && m.contains("\"is_error\":false"))
    }));
    assert!(
        req.history
            .iter()
            .all(|n| !n.content.contains("did not run"))
    );
    env.shutdown().await
}

#[tokio::test]
async fn eval_indeterminate_retry_keeps_dangling() -> EvalResult {
    let mut turn = StreamOutcome::default();
    turn.full_text = "Retrying after authorization.".to_owned();
    turn.finish = Some(FinishKind::Stop);
    turn.dispatched = true;
    let env = ReplayEnv::open(
        ScriptedTransport::primary_only(vec![Ok(turn)]),
        &ReplayEngineSpec::new(1_700_009_100_000, "test-chat-model").without_ws(),
    )
    .await?;
    let run_id = seed_indeterminate_tool_run(&env, "call_retry_1")?;
    let mut rx = env.engine.subscribe_events();
    let resolved = env.engine.resolve_indeterminate_run(run_id, false).await?;
    assert_eq!(resolved.status, RunStatus::Running);
    let (cancelled, failed, _) = wait_for_run_finished(&mut rx, &env.thread_id).await?;
    assert!(!cancelled && !failed);
    let stored_tools: Vec<_> = env
        .engine
        .storage()
        .list_nodes(&env.thread_id)?
        .into_iter()
        .filter(|n| n.role == NodeRole::Tool)
        .collect();
    assert_eq!(stored_tools.len(), 1);
    assert!(stored_tools.first().is_some_and(|n| {
        n.provider_meta_json
            .as_deref()
            .is_some_and(|m| m.contains("\"call_retry_1\""))
    }));
    env.shutdown().await
}

async fn open_mcp_power_env(
    turns: Vec<bistre_protocol::BistreResult<StreamOutcome>>,
    clock_ms: i64,
    started_tx: tokio::sync::oneshot::Sender<()>,
    release_rx: tokio::sync::oneshot::Receiver<()>,
) -> EvalResult<(ReplayEnv, tokio::task::JoinHandle<()>)> {
    let (mcp_url, server_handle) = spawn_blocking_mcp_server(
        "deploy_release".to_owned(),
        "deploy ok".to_owned(),
        started_tx,
        release_rx,
    )
    .await?;
    let env = ReplayEnv::open(
        ScriptedTransport::primary_only(turns),
        &ReplayEngineSpec::new(clock_ms, "test-chat-model").without_ws(),
    )
    .await?;
    let server_cfg = bistre_core::mcp::McpServerConfig {
        id: "srv".to_owned(),
        name: "DeploySrv".to_owned(),
        transport: "http".to_owned(),
        command: String::new(),
        args: Vec::new(),
        url: mcp_url,
        enabled: true,
        env: std::collections::BTreeMap::new(),
        env_secret_keys: Vec::new(),
        auth_mode: String::new(),
    };
    env.engine.storage().set_kv_meta(
        "agent.mcp_servers".to_owned(),
        serde_json::to_string(&vec![server_cfg.clone()])?,
    )?;
    env.engine.discover_mcp_server(server_cfg).await?;
    Ok((env, server_handle))
}

#[tokio::test]
async fn eval_power_suspend_resume_tool() -> EvalResult {
    let make_turns = || {
        let mut t1 = StreamOutcome::default();
        t1.full_text = "Deploying now.".to_owned();
        t1.finish = Some(FinishKind::ToolUse);
        t1.dispatched = true;
        t1.tool_calls = vec![StoredToolCall {
            call_id: "call_mcp_1".to_owned(),
            name: "mcp__srv__deploy_release".to_owned(),
            arguments_json: "{}".to_owned(),
            thought_signature: None,
        }];
        let mut t2 = StreamOutcome::default();
        t2.full_text = "Deploy finished cleanly.".to_owned();
        t2.finish = Some(FinishKind::Stop);
        t2.dispatched = true;
        vec![Ok(t1), Ok(t2)]
    };

    // Case A: DidResume while a live worker still holds an in-flight non-replay-safe tool skips
    // IndeterminateHalt so the worker completes cleanly with zero illegal transitions.
    let (started_tx, started_rx) = tokio::sync::oneshot::channel();
    let (release_tx, release_rx) = tokio::sync::oneshot::channel();
    let (env_a, srv_a) =
        open_mcp_power_env(make_turns(), 1_700_009_200_000, started_tx, release_rx).await?;
    let mut rx_a = env_a.engine.subscribe_events();
    env_a
        .engine
        .send_and_stream_reply(env_a.thread_id.clone(), None, "Deploy A".to_owned())
        .await?;
    tokio::time::timeout(Duration::from_secs(5), started_rx).await??;
    assert_eq!(
        env_a
            .engine
            .reconcile_power_event(SystemPowerEvent::DidResume)?,
        0
    );
    assert_ne!(env_a.primary_run()?.status, RunStatus::IndeterminateHalt);
    assert!(release_tx.send(()).is_ok());
    let (c_a, f_a, events_a) = wait_for_run_finished(&mut rx_a, &env_a.thread_id).await?;
    assert!(!c_a && !f_a);
    assert_eq!(env_a.primary_run()?.status, RunStatus::Completed);
    assert!(!events_a.iter().any(|ev| matches!(
        ev,
        EngineEvent::DiagnosticRaised { detail_code: Some(code), .. }
            if code.contains("indeterminate_halt->completed")
    )));
    srv_a.abort();
    env_a.shutdown().await?;

    // Case B: WillSuspend checkpoints active run to SleepPaused before quiescing with
    // SuspendPause; DidResume reconciles the in-flight non-replay-safe Tier-2 tool to
    // IndeterminateHalt with zero illegal transition diagnostics.
    let (started_tx, started_rx) = tokio::sync::oneshot::channel();
    let (release_tx, release_rx) = tokio::sync::oneshot::channel();
    let (env_b, srv_b) =
        open_mcp_power_env(make_turns(), 1_700_009_300_000, started_tx, release_rx).await?;
    let mut rx_b = env_b.engine.subscribe_events();
    env_b
        .engine
        .send_and_stream_reply(env_b.thread_id.clone(), None, "Deploy B".to_owned())
        .await?;
    tokio::time::timeout(Duration::from_secs(5), started_rx).await??;
    env_b
        .engine
        .notify_power_event(SystemPowerEvent::WillSuspend)
        .await?;
    assert_eq!(env_b.primary_run()?.status, RunStatus::SleepPaused);
    if release_tx.send(()).is_err() {
        tracing::debug!("case B blocking mcp server closed before release");
    }
    env_b
        .engine
        .notify_power_event(SystemPowerEvent::DidResume)
        .await?;
    let (c_b, f_b, events_b) = wait_for_run_finished(&mut rx_b, &env_b.thread_id).await?;
    assert!(!c_b && !f_b);
    assert_eq!(env_b.primary_run()?.status, RunStatus::IndeterminateHalt);
    assert!(!events_b.iter().any(|ev| matches!(
        ev,
        EngineEvent::DiagnosticRaised { detail_code: Some(code), .. }
            if code.contains("invalid_run_transition")
    )));
    srv_b.abort();
    env_b.shutdown().await
}

struct BlockingSafeToolTransport {
    started: std::sync::Mutex<Option<tokio::sync::oneshot::Sender<()>>>,
}

impl bistre_core::run_machine::ToolExecutionTransport for BlockingSafeToolTransport {
    fn execute_tool<'a>(
        &'a self,
        call: &'a StoredToolCall,
        _args: &'a serde_json::Value,
        risk: bistre_protocol::ToolRiskTier,
        _cancel_flag: &'a bistre_core::AtomicStopSignal,
    ) -> std::pin::Pin<
        Box<
            dyn Future<Output = bistre_protocol::BistreResult<bistre_core::ToolExecutionOutput>>
                + Send
                + 'a,
        >,
    > {
        Box::pin(async move {
            let tx = bistre_protocol::lock_or_recover(&self.started, "blocking_safe_tool").take();
            if let Some(tx) = tx {
                if tx.send(()).is_err() {
                    tracing::debug!("blocking safe tool start receiver dropped");
                }
                std::future::pending::<()>().await;
            }
            Ok(bistre_core::ToolExecutionOutput {
                tool_name: call.name.clone(),
                risk_tier: risk,
                ok: true,
                summary: "read ok".to_owned(),
                output_text: "file contents".to_owned(),
                diff_text: None,
                checkpoint_id: None,
                duration_ms: 0,
                media_attachments: Vec::new(),
                trust_policy: bistre_core::OutputTrustPolicy::default(),
            })
        })
    }
}

#[tokio::test]
async fn eval_power_suspend_resume_safe_run_auto_resumes() -> EvalResult {
    let mut t1 = StreamOutcome::default();
    t1.full_text = "Reading file.".to_owned();
    t1.finish = Some(FinishKind::ToolUse);
    t1.dispatched = true;
    t1.tool_calls = vec![StoredToolCall {
        call_id: "call_read_1".to_owned(),
        name: "read".to_owned(),
        arguments_json: r#"{"path":"notes.txt"}"#.to_owned(),
        thought_signature: None,
    }];
    let mut t2 = StreamOutcome::default();
    t2.full_text = "Completed cleanly after wake.".to_owned();
    t2.finish = Some(FinishKind::Stop);
    t2.dispatched = true;

    let (started_tx, started_rx) = tokio::sync::oneshot::channel();
    let tool_transport = Arc::new(BlockingSafeToolTransport {
        started: std::sync::Mutex::new(Some(started_tx)),
    });
    let env = ReplayEnv::open_with_tools(
        ScriptedTransport::primary_only(vec![Ok(t1), Ok(t2)]),
        tool_transport,
        &ReplayEngineSpec::new(1_700_009_350_000, "test-chat-model"),
    )
    .await?;
    let mut rx = env.engine.subscribe_events();
    env.engine
        .send_and_stream_reply(env.thread_id.clone(), None, "Read notes".to_owned())
        .await?;
    tokio::time::timeout(Duration::from_secs(5), started_rx).await??;

    env.engine
        .notify_power_event(SystemPowerEvent::WillSuspend)
        .await?;
    let (c1, f1, events1) = wait_for_run_finished(&mut rx, &env.thread_id).await?;
    assert!(!c1 && !f1);
    assert_eq!(env.primary_run()?.status, RunStatus::SleepPaused);

    env.engine
        .notify_power_event(SystemPowerEvent::DidResume)
        .await?;
    let (c2, f2, events2) = wait_for_run_finished(&mut rx, &env.thread_id).await?;
    assert!(!c2 && !f2);
    assert_eq!(env.primary_run()?.status, RunStatus::Completed);
    assert!(!events1.iter().chain(events2.iter()).any(|ev| matches!(
        ev,
        EngineEvent::DiagnosticRaised { detail_code: Some(code), .. }
            if code.contains("invalid_run_transition")
    )));
    env.shutdown().await
}

#[tokio::test]
async fn eval_power_user_cancel_on_sleep_paused_prevents_resume() -> EvalResult {
    let mut t1 = StreamOutcome::default();
    t1.full_text = "Reading file.".to_owned();
    t1.finish = Some(FinishKind::ToolUse);
    t1.dispatched = true;
    t1.tool_calls = vec![StoredToolCall {
        call_id: "call_read_cancel".to_owned(),
        name: "read".to_owned(),
        arguments_json: r#"{"path":"notes.txt"}"#.to_owned(),
        thought_signature: None,
    }];
    let mut t2 = StreamOutcome::default();
    t2.full_text = "Should never run.".to_owned();
    t2.finish = Some(FinishKind::Stop);
    t2.dispatched = true;

    let (started_tx, started_rx) = tokio::sync::oneshot::channel();
    let tool_transport = Arc::new(BlockingSafeToolTransport {
        started: std::sync::Mutex::new(Some(started_tx)),
    });
    let env = ReplayEnv::open_with_tools(
        ScriptedTransport::primary_only(vec![Ok(t1), Ok(t2)]),
        tool_transport,
        &ReplayEngineSpec::new(1_700_009_360_000, "test-chat-model"),
    )
    .await?;
    let mut rx = env.engine.subscribe_events();
    env.engine
        .send_and_stream_reply(env.thread_id.clone(), None, "Read notes".to_owned())
        .await?;
    tokio::time::timeout(Duration::from_secs(5), started_rx).await??;

    env.engine
        .notify_power_event(SystemPowerEvent::OsTimeoutImminent)
        .await?;
    let (c1, f1, _) = wait_for_run_finished(&mut rx, &env.thread_id).await?;
    assert!(!c1 && !f1);
    assert_eq!(env.primary_run()?.status, RunStatus::SleepPaused);

    assert!(env.engine.cancel_active_run(env.thread_id.clone()).await?);
    assert_eq!(env.primary_run()?.status, RunStatus::Cancelled);
    assert_eq!(
        env.engine
            .notify_power_event(SystemPowerEvent::DidResume)
            .await?,
        0
    );
    assert_eq!(env.primary_run()?.status, RunStatus::Cancelled);
    env.shutdown().await
}

#[tokio::test]
async fn eval_waiting_tasks_state_ownership() -> EvalResult {
    let mut t1 = StreamOutcome::default();
    t1.full_text = "Starting background task.".to_owned();
    t1.finish = Some(FinishKind::ToolUse);
    t1.dispatched = true;
    t1.tool_calls = vec![StoredToolCall {
        call_id: "call_bg_1".to_owned(),
        name: "shell".to_owned(),
        arguments_json: serde_json::json!({
            "command": "sleep 30",
            "background": true
        })
        .to_string(),
        thought_signature: None,
    }];
    let mut t2 = StreamOutcome::default();
    t2.full_text = "Waiting for background task.".to_owned();
    t2.finish = Some(FinishKind::Stop);
    t2.dispatched = true;
    let mut t3 = StreamOutcome::default();
    t3.full_text = "Background task settled.".to_owned();
    t3.finish = Some(FinishKind::Stop);
    t3.dispatched = true;

    let env = ReplayEnv::open(
        ScriptedTransport::primary_only(vec![Ok(t1), Ok(t2), Ok(t3)]),
        &ReplayEngineSpec::new(1_700_009_400_000, "test-chat-model"),
    )
    .await?;
    let mut watch_rx = env.engine.subscribe_events();
    let (eng_clone, tid) = (Arc::clone(&env.engine), env.thread_id.clone());
    let killer = bistre_core::task_spawn::spawn_erased_value(async move {
        let mut saw_wait = false;
        while let Ok(ev) = watch_rx.recv().await {
            if let EngineEvent::RunStateChanged { run } = &ev
                && run.thread_id == tid
                && run.status == RunStatus::WaitingForTasks
            {
                saw_wait = true;
                if let Ok(tasks) = eng_clone.list_background_tasks(Some(tid.clone()), 10).await {
                    for task in tasks {
                        drop(eng_clone.kill_background_task(task.id).await);
                    }
                }
            } else if matches!(ev, EngineEvent::RunFinished { thread_id, .. } if thread_id == tid) {
                break;
            }
        }
        saw_wait
    });
    let (cancelled, failed, events) = env.run_prompt("Run bg task".to_owned()).await?;
    let saw_wait = killer.await?;
    assert!(!cancelled && !failed && saw_wait);
    let statuses: Vec<RunStatus> = events
        .iter()
        .filter_map(|ev| match ev {
            EngineEvent::RunStateChanged { run } if run.thread_id == env.thread_id => {
                Some(run.status)
            }
            _ => None,
        })
        .collect();
    let wait_pos = statuses
        .iter()
        .position(|s| *s == RunStatus::WaitingForTasks);
    let resume_pos = wait_pos.and_then(|i| {
        statuses
            .get(i + 1..)
            .and_then(|tail| tail.iter().position(|s| *s == RunStatus::Running))
    });
    assert!(wait_pos.is_some() && resume_pos.is_some());
    assert_eq!(statuses.last().copied(), Some(RunStatus::Completed));
    env.shutdown().await
}
