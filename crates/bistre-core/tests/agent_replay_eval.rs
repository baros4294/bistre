//! Deterministic golden replay evaluation suite for `AgentRunMachine`.
//!
//! Runs versioned JSON fixtures under `crates/bistre-core/fixtures/evals/` with injected
//! `ManualClock`, `SequentialIdGen`, scripted `LlmTransport`, and scripted `ToolRuntime`
//! (zero external network calls, zero wall-clock sleeps).

mod eval_support;

use std::collections::HashMap;

use bistre_core::InProcessEngine;
use bistre_core::run_machine::continuation::{
    ContinuationDispatch, materialize_continuation_dispatch,
};
use bistre_core::run_machine::recovery::consume_boot_recovery_report;
use bistre_core::run_machine::transitions::{transition_agent_run, validate_run_status_transition};
use bistre_core::run_machine::{
    ContinuationPlan, ContinuationTier, FinishKind, IncompleteReason, RunKind, RunMachineConfig,
    StreamOutcome, ToolReplaySafety, TurnOriginMeta, classify_tool_replay_safety,
    recover_interrupted_runs,
};
use bistre_crypto::VaultKey;
use bistre_protocol::{
    DiagnosticKey, EngineEvent, NodeRole, ProviderDialect, RunStatus, SystemPowerEvent, ThreadMode,
    ToolRiskTier,
};
use bistre_storage::{AgentRunUpdate, AtomicToolPreDispatch, ToolIntentState};
use eval_support::driver::{KernelContinuationConfig, KernelRunReport};
use eval_support::{
    ContinuationFixture, EvalResult, PrefetchFixture, RecoveryFixture, RunFixture, build_turns,
    create_eval_run, load_fixture, make_driver, parse_dialect, setup_eval_thread,
};
use tokio::sync::broadcast;

async fn run_multi_step_once(
    fx: &RunFixture,
) -> EvalResult<(KernelRunReport, Vec<bistre_protocol::NodeRecord>, String)> {
    let (_dir, storage, thread_id, root_node_id) = setup_eval_thread(&fx.user_prompt)?;
    let run = create_eval_run(
        &storage,
        &thread_id,
        None,
        Some(root_node_id.clone()),
        fx.max_steps,
    )?;
    let outputs = fx
        .tool_outputs
        .iter()
        .map(|(k, v)| (k.clone(), (v.ok, v.output_text.clone())))
        .collect();
    let driver = make_driver(
        &storage,
        fx.initial_clock_ms,
        "eval",
        build_turns(&fx.llm_turns),
        outputs,
        KernelContinuationConfig {
            model_id: fx.model.clone(),
            provider_id: fx.provider_id.clone(),
            ..KernelContinuationConfig::default()
        },
    );
    let report = driver
        .run(
            RunMachineConfig {
                run_id: run.id.clone(),
                thread_id: thread_id.clone(),
                kind: RunKind::Primary,
                max_steps: fx.max_steps,
                max_transport_retries: fx.max_transport_retries,
                max_consecutive_tool_failures: 3,
            },
            root_node_id,
        )
        .await?;
    let nodes = storage.list_nodes(&thread_id)?;
    Ok((report, nodes, run.id))
}

#[tokio::test]
async fn eval_tool_loop_deterministic() -> EvalResult {
    let fx: RunFixture = load_fixture("v1_multistep_tool_loop.json")?;
    assert_eq!(fx.schema_version, 1);

    let (report_a, nodes_a, run_id_a) = run_multi_step_once(&fx).await?;
    let (report_b, _nodes_b, run_id_b) = run_multi_step_once(&fx).await?;

    assert_eq!(report_a.final_status.as_str(), fx.expected.final_status);
    assert_eq!(
        report_a.final_assistant_text,
        fx.expected.final_assistant_text
    );
    assert_eq!(
        report_a.request_ids.len(),
        fx.expected.request_id_suffixes.len()
    );
    for (req_id, suffix) in report_a
        .request_ids
        .iter()
        .zip(&fx.expected.request_id_suffixes)
    {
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

    let norm_a = serde_json::to_string(&report_a)?.replace(&run_id_a, "<RUN>");
    let norm_b = serde_json::to_string(&report_b)?.replace(&run_id_b, "<RUN>");
    assert_eq!(norm_a, norm_b);
    Ok(())
}

#[tokio::test]
async fn eval_subagent_delegation_kernel() -> EvalResult {
    let fx: RunFixture = load_fixture("v1_subagent_delegation.json")?;
    assert_eq!(fx.schema_version, 1);

    let (_dir, storage, thread_id, root_node_id) = setup_eval_thread(&fx.user_prompt)?;
    let parent_run = create_eval_run(&storage, &thread_id, None, Some(root_node_id.clone()), 8)?;
    let sub_run = create_eval_run(
        &storage,
        &thread_id,
        Some(parent_run.id),
        Some(root_node_id.clone()),
        fx.max_steps,
    )?;
    let outputs = fx
        .tool_outputs
        .iter()
        .map(|(k, v)| (k.clone(), (v.ok, v.output_text.clone())))
        .collect();
    let driver = make_driver(
        &storage,
        fx.initial_clock_ms,
        "sub",
        build_turns(&fx.llm_turns),
        outputs,
        KernelContinuationConfig {
            model_id: fx.model.clone(),
            provider_id: fx.provider_id.clone(),
            ..KernelContinuationConfig::default()
        },
    );
    let report = driver
        .run(
            RunMachineConfig {
                run_id: sub_run.id.clone(),
                thread_id,
                kind: RunKind::Subagent,
                max_steps: fx.max_steps,
                max_transport_retries: fx.max_transport_retries,
                max_consecutive_tool_failures: 3,
            },
            root_node_id,
        )
        .await?;

    assert_eq!(report.final_status.as_str(), fx.expected.final_status);
    assert_eq!(
        report.final_assistant_text,
        fx.expected.final_assistant_text
    );
    let intents = storage.list_tool_execution_intents(&sub_run.id)?;
    let states: Vec<String> = intents.iter().map(|i| format!("{:?}", i.state)).collect();
    assert_eq!(states, fx.expected.intent_states);
    Ok(())
}

#[tokio::test]
async fn eval_continuation_tiers_single_pass() -> EvalResult {
    let fx: ContinuationFixture = load_fixture("v1_continuation_tiers.json")?;
    assert_eq!(fx.schema_version, 1);

    for case in &fx.cases {
        let (_dir, storage, thread_id, root_node_id) = setup_eval_thread(&case.name)?;
        let run = create_eval_run(&storage, &thread_id, None, Some(root_node_id.clone()), 4)?;
        let mut hop1 = StreamOutcome::default();
        hop1.full_text.clone_from(&case.hop1_text);
        hop1.provider_response_id.clone_from(&case.hop1_response_id);
        hop1.last_sequence_number = case.hop1_seq;
        hop1.continuation_token
            .clone_from(&case.hop1_continuation_token);
        hop1.background_in_progress = case.background_long_decode;
        hop1.store_enabled = case.store_enabled;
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
        let driver = make_driver(
            &storage,
            fx.initial_clock_ms,
            "cont",
            vec![Ok(hop1), Ok(hop2)],
            HashMap::new(),
            KernelContinuationConfig {
                dialect: parse_dialect(&case.dialect),
                store_enabled: case.store_enabled,
                background_long_decode: case.background_long_decode,
                use_stateful_chaining: case.use_stateful_chaining,
                persistent_mode: true,
                model_id: fx.model.clone(),
                provider_id: fx.provider_id.clone(),
            },
        );
        let report = driver
            .run(
                RunMachineConfig {
                    run_id: run.id.clone(),
                    thread_id,
                    kind: RunKind::Primary,
                    max_steps: 4,
                    max_transport_retries: 1,
                    max_consecutive_tool_failures: 3,
                },
                root_node_id,
            )
            .await?;

        assert_eq!(report.final_status, RunStatus::Completed);
        assert_eq!(report.continuation_plan_calls, case.expected_plan_calls);
        assert_eq!(report.continuation_tiers, vec![case.expected_tier.clone()]);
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

#[test]
fn eval_prefetch_durability_transitions() -> EvalResult {
    let fx: PrefetchFixture = load_fixture("v1_prefetch_durability.json")?;
    assert_eq!(fx.schema_version, 1);

    let (_dir, storage, thread_id, root_node_id) = setup_eval_thread("prefetch test")?;
    let run = create_eval_run(&storage, &thread_id, None, Some(root_node_id), 4)?;

    for (idx, call) in fx.prefetch_calls.iter().enumerate() {
        let replay_safe = classify_tool_replay_safety(&call.name) == ToolReplaySafety::ReplaySafe;
        storage.commit_tool_pre_dispatch(AtomicToolPreDispatch {
            run_id: run.id.clone(),
            step_index: u32::try_from(idx)?,
            tool_call_id: call.call_id.clone(),
            tool_name: call.name.clone(),
            risk_tier: ToolRiskTier::Tier0ReadOnly,
            idempotency_key: format!("{}:tool:{}", run.id, call.call_id),
            arguments_json: call.arguments_json.clone(),
            replay_safe,
            now_ms: fx.initial_clock_ms,
        })?;
    }
    let intents = storage.list_tool_execution_intents(&run.id)?;
    assert_eq!(intents.len(), fx.expected.expected_intent_count);
    assert!(
        intents
            .iter()
            .all(|i| i.state == ToolIntentState::Executing)
    );

    let completed = transition_agent_run(
        &storage,
        &run.id,
        AgentRunUpdate {
            status: Some(RunStatus::Completed),
            ..AgentRunUpdate::default()
        },
    )?;
    assert_eq!(completed.status, RunStatus::Completed);

    assert!(
        validate_run_status_transition(&run.id, RunStatus::Completed, RunStatus::Running).is_err()
    );
    let err = transition_agent_run(
        &storage,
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
    let stored = storage
        .get_agent_run(&run.id)?
        .ok_or("run missing after rejected transition")?;
    assert_eq!(stored.status, RunStatus::Completed);
    Ok(())
}

#[tokio::test]
async fn eval_crash_power_recovery_unified() -> EvalResult {
    let fx: RecoveryFixture = load_fixture("v1_crash_power_recovery.json")?;
    assert_eq!(fx.schema_version, 1);

    let (_dir, storage, thread_id, root_node_id) = setup_eval_thread("boot crash test")?;
    let boot_run = create_eval_run(&storage, &thread_id, None, Some(root_node_id), 4)?;
    storage.commit_tool_pre_dispatch(AtomicToolPreDispatch {
        run_id: boot_run.id.clone(),
        step_index: 0,
        tool_call_id: fx.boot_recovery.safe_call_id.clone(),
        tool_name: fx.boot_recovery.safe_tool_name.clone(),
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        idempotency_key: format!("{}:tool:{}", boot_run.id, fx.boot_recovery.safe_call_id),
        arguments_json: "{}".to_owned(),
        replay_safe: true,
        now_ms: fx.initial_clock_ms,
    })?;
    storage.commit_tool_pre_dispatch(AtomicToolPreDispatch {
        run_id: boot_run.id.clone(),
        step_index: 1,
        tool_call_id: fx.boot_recovery.unsafe_call_id.clone(),
        tool_name: fx.boot_recovery.unsafe_tool_name.clone(),
        risk_tier: ToolRiskTier::Tier1ReversibleEdit,
        idempotency_key: format!("{}:tool:{}", boot_run.id, fx.boot_recovery.unsafe_call_id),
        arguments_json: "{}".to_owned(),
        replay_safe: false,
        now_ms: fx.initial_clock_ms,
    })?;
    let (events_tx, _) = broadcast::channel::<EngineEvent>(32);
    let report = recover_interrupted_runs(&storage, &events_tx)?;
    assert_eq!(report.replayable_tool_intents.len(), 1);
    assert_eq!(report.indeterminate_tool_intents, 1);
    let outcome = consume_boot_recovery_report(&storage, &events_tx, report, fx.initial_clock_ms)?;
    assert_eq!(outcome.replayed_safe_intents, Vec::<String>::new());
    assert_eq!(outcome.indeterminate_intents, 1);
    let intents_after = storage.list_tool_execution_intents(&boot_run.id)?;
    assert!(
        intents_after
            .iter()
            .all(|i| i.state != ToolIntentState::Completed)
    );

    let dir = tempfile::tempdir()?;
    let engine = InProcessEngine::open(dir.path(), Some(VaultKey::from_slice(&[7_u8; 32])?))?;
    let t1 = engine
        .create_thread(None, "edit-halt".to_owned(), ThreadMode::Act, None, None)
        .await?;
    let edit_run = create_eval_run(&engine.storage(), &t1.id, None, None, 4)?;
    engine
        .storage()
        .commit_tool_pre_dispatch(AtomicToolPreDispatch {
            run_id: edit_run.id.clone(),
            step_index: 0,
            tool_call_id: fx.power_recovery.non_idempotent_call_id.clone(),
            tool_name: fx.power_recovery.non_idempotent_tool_name.clone(),
            risk_tier: ToolRiskTier::Tier1ReversibleEdit,
            idempotency_key: format!(
                "{}:tool:{}",
                edit_run.id, fx.power_recovery.non_idempotent_call_id
            ),
            arguments_json: "{}".to_owned(),
            replay_safe: false,
            now_ms: fx.initial_clock_ms,
        })?;
    engine.reconcile_power_event(SystemPowerEvent::WillSuspend)?;
    engine.reconcile_power_event(SystemPowerEvent::DidResume)?;
    engine.shutdown().await?;

    let after = engine
        .storage()
        .get_agent_run(&edit_run.id)?
        .ok_or("edit_run missing")?;
    assert_eq!(
        after.status.as_str(),
        fx.power_recovery.expected_edit_status
    );
    let stranded = engine
        .storage()
        .list_agent_runs(None, true, 50)?
        .into_iter()
        .filter(|r| r.status == RunStatus::Running)
        .count();
    assert_eq!(stranded, 0);
    Ok(())
}
