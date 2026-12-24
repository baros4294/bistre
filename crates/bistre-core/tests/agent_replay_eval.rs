//! Deterministic offline golden replay evaluation suite exercising production
//! `InProcessEngine`, `DurableRun`, `execute_tool_batch`, `run_commit.rs`,
//! `reactive_wakeup.rs`, `agent/subagent/runner.rs`, `agent/delegate.rs`,
//! `agent/subagent/control.rs`, `agent/subagent/worktree.rs`, and `mcp/agent_dispatch.rs`.

mod eval_support;

use std::sync::Arc;
use std::time::Duration;

use bistre_core::run_machine::continuation::{
    ContinuationDispatch, materialize_continuation_dispatch,
};
use bistre_core::run_machine::transitions::{transition_agent_run, validate_run_status_transition};
use bistre_core::run_machine::{
    ContinuationPlan, ContinuationTier, FinishKind, IncompleteReason, ManualClock, StoredToolCall,
    StreamOutcome, TurnOriginMeta,
};
use bistre_core::{InProcessEngine, VaultKey};
use bistre_protocol::{
    DiagnosticKey, EngineEvent, NodeRole, ProviderDialect, RunStatus, SteeringLane,
    SubagentControlAction, SubagentControlRequest, SubagentInspectMode, SystemPowerEvent,
    ThreadMode, ToolApprovalDecision, TrustPreset,
};
use bistre_storage::{AgentRunUpdate, ToolIntentState};
use eval_support::{
    ContinuationFixture, CrashPowerFixture, EvalResult, McpFailoverFixture,
    OverflowCompactionFixture, PlanModeFixture, PrefetchFixture, ReleaseGate, ReplayEnv,
    RunFixture, ScriptedTransport, SteerFixture, SubagentDelegationFixture,
    ToolFailureBreakerFixture, WaitingApprovalFixture, WorktreeConflictFixture,
    build_replay_engine, build_turns, configure_provider_continuation, has_run_status,
    init_git_repo, latest_assistant_text, load_fixture, parse_dialect, spawn_mcp_failover_server,
    wait_for_run_finished, write_sandbox_file, write_workspace_files,
};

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
        fx.initial_clock_ms,
        transport,
        ProviderDialect::OpenAi,
        &fx.model,
        TrustPreset::UnchainedSandbox,
        ThreadMode::Act,
        true,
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
async fn eval_subagent_delegation_end_to_end() -> EvalResult {
    let fx: SubagentDelegationFixture = load_fixture("v1_subagent_delegation.json")?;
    assert_eq!(fx.schema_version, 1);
    let gate = ReleaseGate::new();
    let transport = ScriptedTransport::with_subagents(
        build_turns(&fx.parent_turns),
        vec![build_turns(&fx.subagent_turns)],
        Some(Arc::clone(&gate)),
    );
    let env = ReplayEnv::open(
        fx.initial_clock_ms,
        transport,
        ProviderDialect::OpenAi,
        &fx.model,
        TrustPreset::UnchainedSandbox,
        ThreadMode::Act,
        true,
    )
    .await?;
    write_workspace_files(env.ws_path()?, &fx.workspace_files)?;
    env.engine.storage().set_kv_meta(
        "agent.tool_permissions".to_owned(),
        r#"{"agent_delegate":"on"}"#.to_owned(),
    )?;
    let mut gate_rx = env.engine.subscribe_events();
    let (tid, gate_clone) = (env.thread_id.clone(), Arc::clone(&gate));
    let releaser = tokio::spawn(async move {
        while let Ok(ev) = gate_rx.recv().await {
            if matches!(&ev, EngineEvent::RunStateChanged { run } if run.thread_id == tid && run.status == RunStatus::WaitingForTasks)
            {
                gate_clone.release();
            }
            if matches!(&ev, EngineEvent::RunFinished { thread_id, .. } if thread_id == &tid) {
                break;
            }
        }
    });
    let (cancelled, failed, events) = env.run_prompt(fx.user_prompt.clone()).await?;
    releaser.await?;
    assert!(!cancelled && !failed);
    assert_eq!(
        has_run_status(&events, RunStatus::WaitingForTasks),
        fx.expected.expect_waiting_for_tasks
    );
    assert_eq!(env.primary_run()?.status.as_str(), fx.expected.final_status);
    assert_eq!(env.assistant_text()?, fx.expected.final_assistant_text);
    let runs = env
        .engine
        .storage()
        .list_agent_runs(Some(&env.thread_id), false, 20)?;
    let child = runs
        .iter()
        .find(|r| r.parent_run_id.is_some())
        .ok_or("missing child run")?;
    assert_eq!(child.status.as_str(), fx.expected.expected_subagent_status);
    let states: Vec<String> = env
        .engine
        .storage()
        .list_tool_execution_intents(&child.id)?
        .iter()
        .map(|i| format!("{:?}", i.state))
        .collect();
    assert_eq!(states, fx.expected.expected_subagent_intent_states);
    let inspect = env
        .engine
        .control_subagent(SubagentControlRequest {
            sub_run_id: child.id.clone(),
            action: SubagentControlAction::Inspect,
            message: None,
            interrupt: false,
            mode: SubagentInspectMode::Index,
            step_range: None,
            max_chars: None,
        })
        .await?;
    assert!(inspect.ok);
    env.shutdown().await
}

#[tokio::test]
async fn eval_continuation_tiers_single_pass() -> EvalResult {
    let fx: ContinuationFixture = load_fixture("v1_continuation_tiers.json")?;
    assert_eq!(fx.schema_version, 1);
    for case in &fx.cases {
        let mut hop1 = StreamOutcome::default();
        hop1.full_text.clone_from(&case.hop1_text);
        hop1.provider_response_id.clone_from(&case.hop1_response_id);
        hop1.last_sequence_number = case.hop1_seq;
        hop1.continuation_token
            .clone_from(&case.hop1_continuation_token);
        hop1.background_in_progress = case.background_long_decode;
        hop1.store_enabled = case.store_enabled;
        hop1.dispatched = true;
        if case.background_long_decode {
            hop1.interrupted = true;
        } else if case.hop1_continuation_token.is_some() {
            hop1.finish = Some(FinishKind::Continuation);
        } else {
            hop1.finish = Some(FinishKind::Length);
        }
        let mut hop2 = StreamOutcome::default();
        hop2.full_text.clone_from(&case.hop2_text);
        hop2.finish = Some(FinishKind::Stop);
        hop2.dispatched = true;
        let transport = ScriptedTransport::primary_only(vec![Ok(hop1), Ok(hop2)]);
        let env = ReplayEnv::open(
            fx.initial_clock_ms,
            transport,
            parse_dialect(&case.dialect),
            &fx.model,
            TrustPreset::Off,
            ThreadMode::Act,
            false,
        )
        .await?;
        configure_provider_continuation(
            &env.engine,
            &env.provider_id,
            case.store_enabled,
            case.background_long_decode,
            case.use_stateful_chaining,
        )
        .await?;
        env.engine.storage().set_kv_meta(
            format!(
                "{}{}",
                bistre_core::goal::PERSISTENT_KEY_PREFIX,
                env.thread_id
            ),
            "1".to_owned(),
        )?;
        let (cancelled, failed, _) = env.run_prompt(case.name.clone()).await?;
        assert!(!cancelled && !failed);
        assert_eq!(env.primary_run()?.status, RunStatus::Completed);
        let tiers: Vec<String> = env
            .transport
            .recorded_requests()
            .await
            .into_iter()
            .filter_map(|r| r.continuation_tier)
            .collect();
        assert_eq!(u32::try_from(tiers.len())?, case.expected_plan_calls);
        assert_eq!(tiers, vec![case.expected_tier.clone()]);
        env.shutdown().await?;
    }
    Ok(())
}

#[test]
fn eval_continuation_dispatch_first_class_variants() -> EvalResult {
    let fx: ContinuationFixture = load_fixture("v1_continuation_tiers.json")?;
    let mut history = Vec::new();
    let acc = StreamOutcome::default();
    let origin = TurnOriginMeta {
        dialect: ProviderDialect::OpenAi,
        provider_id: fx.provider_id,
        model_id: fx.model,
        system_hash: "sys".to_owned(),
        tools_hash: "tools".to_owned(),
    };
    let tier0 = materialize_continuation_dispatch(
        &mut history,
        "eval-thread",
        &acc,
        &ContinuationPlan {
            tier: ContinuationTier::Tier0TransportResume {
                server_id: "resp-1".to_owned(),
                last_sequence_number: Some(7),
                last_event_id: None,
            },
            reason: IncompleteReason::LengthTruncated,
            hop_index: 1,
        },
        &origin,
        fx.initial_clock_ms,
    );
    assert!(matches!(
        tier0,
        ContinuationDispatch::Tier0TransportResume {
            last_sequence_number: Some(7),
            ..
        }
    ));
    let gemini = materialize_continuation_dispatch(
        &mut history,
        "eval-thread",
        &acc,
        &ContinuationPlan {
            tier: ContinuationTier::GeminiContinuationToken {
                token: "tok-1".to_owned(),
                previous_interaction_id: Some("int-1".to_owned()),
            },
            reason: IncompleteReason::LengthTruncated,
            hop_index: 1,
        },
        &origin,
        fx.initial_clock_ms,
    );
    assert!(matches!(
        gemini,
        ContinuationDispatch::GeminiContinuationToken { .. }
    ));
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
        fx.initial_clock_ms,
        ScriptedTransport::primary_only(vec![Ok(turn1), Ok(turn2)]),
        ProviderDialect::OpenAi,
        &fx.model,
        TrustPreset::UnchainedSandbox,
        ThreadMode::Act,
        true,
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
        fx.initial_clock_ms,
        ScriptedTransport::primary_only(build_turns(&fx.llm_turns)),
        ProviderDialect::OpenAi,
        &fx.model,
        TrustPreset::UnchainedSandbox,
        ThreadMode::Act,
        true,
    )
    .await?;
    write_workspace_files(env.ws_path()?, &fx.workspace_files)?;
    env.engine
        .enqueue_steering(
            env.thread_id.clone(),
            fx.steer_message.clone(),
            SteeringLane::Steer,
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
    case: &eval_support::ApprovalCase,
    decision: ToolApprovalDecision,
) -> EvalResult {
    let env = ReplayEnv::open(
        fx.initial_clock_ms,
        ScriptedTransport::primary_only(build_turns(&case.llm_turns)),
        ProviderDialect::OpenAi,
        &fx.model,
        TrustPreset::Strict,
        ThreadMode::Act,
        true,
    )
    .await?;
    write_workspace_files(env.ws_path()?, &fx.workspace_files)?;
    let mut approve_rx = env.engine.subscribe_events();
    let (eng_clone, tid) = (Arc::clone(&env.engine), env.thread_id.clone());
    let responder = tokio::spawn(async move {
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
    let (cancelled, failed, _) = env.run_prompt(case.user_prompt.clone()).await?;
    let saw_waiting = responder.await?;
    assert!(!cancelled && !failed && saw_waiting);
    assert_eq!(env.assistant_text()?, case.expected_assistant_text);
    assert_eq!(
        std::fs::read_to_string(env.ws_path()?.join("target.txt"))?,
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
            fx.initial_clock_ms,
            ScriptedTransport::primary_only(build_turns(&case.llm_turns)),
            ProviderDialect::OpenAi,
            &fx.model,
            TrustPreset::UnchainedSandbox,
            ThreadMode::Plan,
            true,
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
async fn eval_mid_turn_overflow_compaction() -> EvalResult {
    let fx: OverflowCompactionFixture = load_fixture("v1_overflow_compaction.json")?;
    assert_eq!(fx.schema_version, 1);
    let env = ReplayEnv::open(
        fx.initial_clock_ms,
        ScriptedTransport::primary_only(build_turns(&fx.llm_turns)),
        ProviderDialect::OpenAi,
        &fx.model,
        TrustPreset::Off,
        ThreadMode::Act,
        false,
    )
    .await?;
    let mut parent = None;
    for idx in 0..fx.seed_pairs {
        let u = env
            .engine
            .append_node(
                env.thread_id.clone(),
                parent,
                NodeRole::User,
                format!("Turn {idx}: {}", "x".repeat(400)),
                None,
            )
            .await?;
        let a = env
            .engine
            .append_node(
                env.thread_id.clone(),
                Some(u.id),
                NodeRole::Assistant,
                format!("Ack {idx}: {}", "y".repeat(400)),
                None,
            )
            .await?;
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
    assert_eq!(
        env.transport.recorded_requests().await.len(),
        fx.expected.expected_llm_calls
    );
    let nodes = env.engine.storage().list_nodes(&env.thread_id)?;
    assert!(nodes.iter().any(|n| n.role == NodeRole::CompactionSummary));
    env.shutdown().await
}

#[tokio::test]
async fn eval_tool_failure_breaker() -> EvalResult {
    let fx: ToolFailureBreakerFixture = load_fixture("v1_tool_failure_breaker.json")?;
    assert_eq!(fx.schema_version, 1);
    let env = ReplayEnv::open(
        fx.initial_clock_ms,
        ScriptedTransport::primary_only(build_turns(&fx.llm_turns)),
        ProviderDialect::OpenAi,
        &fx.model,
        TrustPreset::UnchainedSandbox,
        ThreadMode::Act,
        true,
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
async fn eval_subagent_worktree_conflict_merging() -> EvalResult {
    let fx: WorktreeConflictFixture = load_fixture("v1_subagent_worktree_conflict.json")?;
    assert_eq!(fx.schema_version, 1);
    let transport = ScriptedTransport::with_subagents(
        build_turns(&fx.parent_turns),
        vec![
            build_turns(&fx.worker_a_turns),
            build_turns(&fx.worker_b_turns),
        ],
        None,
    );
    let env = ReplayEnv::open(
        fx.initial_clock_ms,
        transport,
        ProviderDialect::OpenAi,
        &fx.model,
        TrustPreset::UnchainedSandbox,
        ThreadMode::Act,
        true,
    )
    .await?;
    init_git_repo(env.ws_path()?, &fx.base_file_path, &fx.base_file_content).await?;
    env.engine.storage().set_kv_meta(
        "agent.tool_permissions".to_owned(),
        r#"{"agent_delegate":"on"}"#.to_owned(),
    )?;
    let (cancelled, failed, _) = env.run_prompt(fx.user_prompt.clone()).await?;
    assert!(!cancelled && !failed);
    assert_eq!(env.primary_run()?.status.as_str(), fx.expected.final_status);
    let workers: Vec<_> = env
        .engine
        .storage()
        .list_agent_runs(Some(&env.thread_id), false, 20)?
        .into_iter()
        .filter(|r| r.parent_run_id.is_some())
        .collect();
    assert_eq!(workers.len(), fx.expected.expected_worker_count);
    let w0 = workers.first().ok_or("missing worker 0")?;
    let w1 = workers.get(1).ok_or("missing worker 1")?;
    assert!(
        env.engine
            .apply_subagent_worktree(w0.id.clone())
            .await?
            .applied
    );
    let second = env.engine.apply_subagent_worktree(w1.id.clone()).await?;
    assert_eq!(
        !second.applied,
        fx.expected.expected_conflict_on_second_apply
    );
    let content = std::fs::read_to_string(env.ws_path()?.join(&fx.base_file_path))?;
    assert!(!content.contains("<<<<<<<"));
    assert!(
        env.engine
            .discard_subagent_worktree(w1.id.clone())
            .await?
            .discarded
    );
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
        fx.initial_clock_ms,
        ScriptedTransport::primary_only(build_turns(&fx.boot_recovery.pre_crash_turns)),
        ProviderDialect::OpenAi,
        &fx.model,
        TrustPreset::UnchainedSandbox,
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
        fx.initial_clock_ms,
        ScriptedTransport::primary_only(build_turns(&fx.power_recovery.turns)),
        ProviderDialect::OpenAi,
        &fx.model,
        TrustPreset::Strict,
        ThreadMode::Act,
        true,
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
        fx.initial_clock_ms,
        ScriptedTransport::primary_only(build_turns(&fx.llm_turns)),
        ProviderDialect::OpenAi,
        &fx.model,
        TrustPreset::UnchainedSandbox,
        ThreadMode::Act,
        false,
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
