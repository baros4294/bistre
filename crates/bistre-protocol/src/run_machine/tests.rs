use super::*;
use crate::MoneyMicros;
use crate::replay_types::StoredToolCall;

fn test_config(kind: RunKind, max_steps: u32, max_retries: u32) -> RunMachineConfig {
    RunMachineConfig {
        run_id: "run-1".to_owned(),
        thread_id: "thread-1".to_owned(),
        kind,
        max_steps,
        max_transport_retries: max_retries,
        max_consecutive_tool_failures: 3,
    }
}

fn sample_call(call_id: &str, name: &str) -> StoredToolCall {
    StoredToolCall {
        call_id: call_id.to_owned(),
        name: name.to_owned(),
        arguments_json: r#"{"path":"README.md"}"#.to_owned(),
        thought_signature: None,
    }
}

#[test]
fn start_step_in_finalizing_stays_finalizing() {
    let mut state = RunMachineState::new(test_config(RunKind::Subagent, 8, 2));
    state.consecutive_tool_failures = 2;
    let (state, effects) = AgentRunMachine::step(
        state,
        RunEvent::ToolBatchCompleted(ToolBatchResult {
            any_succeeded: false,
            all_failed: true,
            cancelled: false,
            waiting_for_user: false,
            steered: false,
        }),
    );
    assert_eq!(state.phase, RunPhase::Finalizing);
    assert!(effects.iter().any(|e| matches!(
        e,
        RunEffect::FinalizeRun {
            final_status: RunStatus::Failed,
            ..
        }
    )));

    let (after_start, start_effects) = AgentRunMachine::step(state, RunEvent::StartStep);
    assert_eq!(after_start.phase, RunPhase::Finalizing);
    assert_eq!(start_effects, Vec::new());

    let (terminal, fin_effects) = AgentRunMachine::step(after_start, RunEvent::FinalizeCompleted);
    assert_eq!(terminal.phase, RunPhase::Terminal(RunStatus::Failed));
    assert!(fin_effects.iter().any(|e| matches!(
        e,
        RunEffect::TransitionStatus {
            to: RunStatus::Failed,
            ..
        }
    )));
}

#[test]
fn context_compacted_resets_to_preparing() {
    let mut state = RunMachineState::new(test_config(RunKind::Primary, 10, 3));
    state.phase = RunPhase::Streaming;
    state.auto_continue_count = 2;
    state.short_retry_count = 1;
    state.retry_attempt = 2;
    state.incomplete_reason = Some(IncompleteReason::StreamInterrupted);

    let (next, effects) = AgentRunMachine::step(state, RunEvent::ContextCompacted);
    assert_eq!(next.phase, RunPhase::Preparing);
    assert_eq!(next.auto_continue_count, 0);
    assert_eq!(next.short_retry_count, 0);
    assert_eq!(next.retry_attempt, 0);
    assert_eq!(next.incomplete_reason, None);
    assert!(next.pending_continuation.is_none());
    assert_eq!(effects, Vec::new());
}

#[test]
fn tool_cycle_breaker_triggers_finalizing() {
    let mut state = RunMachineState::new(test_config(RunKind::Primary, 20, 2));
    let calls = vec![sample_call("c1", "read")];
    for idx in 0..3 {
        assert!(!state.will_gate_tools(&calls, false));
        let (s1, _) = AgentRunMachine::step(state, RunEvent::StartStep);
        let (s2, fx) = AgentRunMachine::step(
            s1,
            RunEvent::StreamCompleted(StreamHopResult {
                assistant_node_id: Some(format!("asst-{idx}")),
                pending_tool_calls: calls.clone(),
                paused_turn: false,
                cancelled: false,
                cost_delta: MoneyMicros::ZERO,
                incomplete_reason: None,
                continuation_plan: None,
                check_steering: false,
                commit_failed_key: None,
            }),
        );
        assert!(matches!(
            fx.as_slice(),
            [RunEffect::ExecuteToolBatch { .. }]
        ));
        let (s3, _) = AgentRunMachine::step(
            s2,
            RunEvent::ToolBatchCompleted(ToolBatchResult {
                any_succeeded: true,
                all_failed: false,
                cancelled: false,
                waiting_for_user: false,
                steered: false,
            }),
        );
        state = s3;
    }

    assert!(state.will_gate_tools(&calls, false));
    let (s1, _) = AgentRunMachine::step(state, RunEvent::StartStep);
    let (s2, fx) = AgentRunMachine::step(
        s1,
        RunEvent::StreamCompleted(StreamHopResult {
            assistant_node_id: Some("asst-cycle".to_owned()),
            pending_tool_calls: calls,
            paused_turn: false,
            cancelled: false,
            cost_delta: MoneyMicros::ZERO,
            incomplete_reason: None,
            continuation_plan: None,
            check_steering: false,
            commit_failed_key: None,
        }),
    );
    assert_eq!(s2.phase, RunPhase::Finalizing);
    assert!(fx.iter().any(|e| matches!(
        e,
        RunEffect::EmitDiagnostic {
            key: DiagnosticKey::InternalError,
            detail_code: Some(code),
        } if code == "tool_loop_breaker"
    )));
}

#[test]
fn steering_wakeup_advances_step_or_finalizes() {
    let state = RunMachineState::new(test_config(RunKind::Primary, 10, 2));
    let (s1, _) = AgentRunMachine::step(state, RunEvent::StartStep);
    let (s2, fx) = AgentRunMachine::step(
        s1,
        RunEvent::StreamCompleted(StreamHopResult {
            assistant_node_id: Some("asst-1".to_owned()),
            pending_tool_calls: Vec::new(),
            paused_turn: false,
            cancelled: false,
            cost_delta: MoneyMicros::ZERO,
            incomplete_reason: None,
            continuation_plan: None,
            check_steering: true,
            commit_failed_key: None,
        }),
    );
    assert_eq!(s2.phase, RunPhase::Streaming);
    assert_eq!(s2.status, RunStatus::Running);
    assert_eq!(fx, vec![RunEffect::ResolveSteering]);

    let (s3, fx3) = AgentRunMachine::step(
        s2,
        RunEvent::SteeringResolved {
            has_work: true,
            cancelled: false,
            failed_key: None,
        },
    );
    assert_eq!(s3.phase, RunPhase::Preparing);
    assert_eq!(s3.step_index, 1);
    assert_eq!(fx3, Vec::new());

    let (s4, fx4) = AgentRunMachine::step(
        s3,
        RunEvent::SteeringResolved {
            has_work: false,
            cancelled: false,
            failed_key: None,
        },
    );
    assert_eq!(s4.phase, RunPhase::Finalizing);
    assert!(matches!(
        fx4.as_slice(),
        [RunEffect::FinalizeRun {
            final_status: RunStatus::Completed,
            ..
        }]
    ));
}

#[test]
fn disposition_maps_incomplete_to_resumable_interrupted() {
    assert_eq!(
        RunDisposition::classify(false, None, None).run_status(),
        RunStatus::Completed
    );
    assert_eq!(
        RunDisposition::classify(true, Some("err".to_owned()), None).run_status(),
        RunStatus::Cancelled
    );
    assert_eq!(
        RunDisposition::classify(false, Some("provider_request_failed".to_owned()), None)
            .run_status(),
        RunStatus::Failed
    );
    let incomplete =
        RunDisposition::classify(false, None, Some(IncompleteReason::StreamInterrupted));
    assert_eq!(incomplete.run_status(), RunStatus::Interrupted);
    assert!(
        validate_run_status_transition("r1", RunStatus::Interrupted, RunStatus::Running).is_ok()
    );
    assert!(
        validate_run_status_transition("r1", RunStatus::Completed, RunStatus::Running).is_err()
    );

    let state = RunMachineState::new(test_config(RunKind::Primary, 10, 2));
    let (s1, _) = AgentRunMachine::step(state, RunEvent::StartStep);
    let (s2, fx) = AgentRunMachine::step(
        s1,
        RunEvent::StreamInterruptedPartial {
            reason: IncompleteReason::StreamInterrupted,
        },
    );
    assert_eq!(s2.phase, RunPhase::Finalizing);
    assert!(matches!(
        fx.as_slice(),
        [RunEffect::FinalizeRun {
            final_status: RunStatus::Interrupted,
            error_key: Some(_),
            ..
        }]
    ));
}

#[test]
fn commit_failure_preserves_cost_delta_and_finalizes_failed() {
    let mut state = RunMachineState::new(test_config(RunKind::Primary, 10, 2));
    state.total_cost = MoneyMicros::from_micros(1_000);
    let (s1, _) = AgentRunMachine::step(state, RunEvent::StartStep);
    let (s2, fx) = AgentRunMachine::step(
        s1,
        RunEvent::StreamCompleted(StreamHopResult {
            cost_delta: MoneyMicros::from_micros(2_500),
            commit_failed_key: Some("storage_write_failed".to_owned()),
            ..StreamHopResult::default()
        }),
    );
    assert_eq!(s2.phase, RunPhase::Finalizing);
    assert_eq!(s2.total_cost, MoneyMicros::from_micros(3_500));
    assert_eq!(
        fx,
        vec![RunEffect::FinalizeRun {
            final_status: RunStatus::Failed,
            error_key: Some("storage_write_failed".to_owned()),
            step_index: 0,
            total_cost: MoneyMicros::from_micros(3_500),
        }]
    );
}

#[test]
fn sleep_paused_allows_live_worker_completion_and_parking() {
    for target in [
        RunStatus::Completed,
        RunStatus::Incomplete,
        RunStatus::WaitingApproval,
        RunStatus::WaitingForTasks,
    ] {
        assert!(
            validate_run_status_transition("r-sleep", RunStatus::SleepPaused, target).is_ok(),
            "SleepPaused -> {target:?} should be allowed"
        );
    }
}

#[test]
fn wait_state_events_own_phase_status_transitions() {
    let mut state = RunMachineState::new(test_config(RunKind::Primary, 10, 2));
    state.phase = RunPhase::ExecutingTools;

    let (wait_ap, fx_ap) = AgentRunMachine::step(state, RunEvent::ToolApprovalRequested);
    assert_eq!(wait_ap.phase, RunPhase::WaitingApproval);
    assert_eq!(wait_ap.status, RunStatus::WaitingApproval);
    assert_eq!(
        fx_ap,
        vec![RunEffect::TransitionStatus {
            from: RunStatus::Running,
            to: RunStatus::WaitingApproval,
            error_key: None,
        }]
    );

    let (resumed, fx_res) = AgentRunMachine::step(
        wait_ap.clone(),
        RunEvent::ToolApprovalResolved { cancelled: false },
    );
    assert_eq!(resumed.phase, RunPhase::ExecutingTools);
    assert_eq!(resumed.status, RunStatus::Running);
    assert_eq!(
        fx_res,
        vec![RunEffect::TransitionStatus {
            from: RunStatus::WaitingApproval,
            to: RunStatus::Running,
            error_key: None,
        }]
    );

    let (cancelled, fx_can) =
        AgentRunMachine::step(wait_ap, RunEvent::ToolApprovalResolved { cancelled: true });
    assert_eq!(cancelled.phase, RunPhase::Finalizing);
    assert!(cancelled.cancelled);
    assert!(matches!(
        fx_can.as_slice(),
        [RunEffect::FinalizeRun {
            final_status: RunStatus::Cancelled,
            ..
        }]
    ));

    let (wait_t, fx_wt) = AgentRunMachine::step(resumed, RunEvent::WaitingForTasksEntered);
    assert_eq!(wait_t.phase, RunPhase::WaitingForTasks);
    assert_eq!(wait_t.status, RunStatus::WaitingForTasks);
    assert_eq!(
        fx_wt,
        vec![RunEffect::TransitionStatus {
            from: RunStatus::Running,
            to: RunStatus::WaitingForTasks,
            error_key: None,
        }]
    );

    let (woke, fx_woke) = AgentRunMachine::step(
        wait_t,
        RunEvent::TasksWokeUp {
            has_work: true,
            cancelled: false,
        },
    );
    assert_eq!(woke.phase, RunPhase::Preparing);
    assert_eq!(woke.status, RunStatus::Running);
    assert_eq!(woke.step_index, 1);
    assert_eq!(
        fx_woke,
        vec![RunEffect::TransitionStatus {
            from: RunStatus::WaitingForTasks,
            to: RunStatus::Running,
            error_key: None,
        }]
    );
}

#[test]
fn hydrated_tool_batch_dispatches_execute_before_invoke_llm() {
    let mut state = RunMachineState::new(test_config(RunKind::Primary, 8, 2));
    state.hydrate_tool_batch(HydratedToolBatch {
        assistant_node_id: "asst-1".to_owned(),
        calls: vec![sample_call("c1", "read")],
    });
    assert_eq!(state.phase, RunPhase::ExecutingTools);
    assert_eq!(state.status, RunStatus::Running);

    let (next, effects) = AgentRunMachine::step(state, RunEvent::ResumeToolBatch);
    assert_eq!(next.phase, RunPhase::ExecutingTools);
    assert!(next.pending_tool_batch.is_none());
    assert_eq!(
        effects,
        vec![RunEffect::ExecuteToolBatch {
            assistant_node_id: "asst-1".to_owned(),
            calls: vec![sample_call("c1", "read")],
        }]
    );

    let (after_tools, after_fx) = AgentRunMachine::step(
        next,
        RunEvent::ToolBatchCompleted(ToolBatchResult {
            any_succeeded: true,
            all_failed: false,
            cancelled: false,
            waiting_for_user: false,
            steered: false,
        }),
    );
    assert_eq!(after_tools.phase, RunPhase::Preparing);
    assert_eq!(after_tools.step_index, 1);
    assert_eq!(after_fx, Vec::new());
}

#[test]
fn hydrated_backoff_wait_dispatches_wait_and_transitions_to_preparing() {
    let mut state = RunMachineState::new(test_config(RunKind::Primary, 8, 2));
    state.hydrate_backoff_wait(1_700_060_000);
    assert_eq!(state.phase, RunPhase::BackoffWait);
    assert_eq!(state.status, RunStatus::BackoffWait);

    let (waiting, wait_fx) =
        AgentRunMachine::step(state, RunEvent::ResumeBackoff { wait_ms: 60_000 });
    assert_eq!(waiting.phase, RunPhase::BackoffWait);
    assert!(waiting.pending_backoff_until_ms.is_none());
    assert_eq!(
        wait_fx,
        vec![RunEffect::WaitBackoff {
            wait_ms: 60_000,
            retry_attempt: 0,
        }]
    );

    let (ready, ready_fx) = AgentRunMachine::step(waiting, RunEvent::BackoffElapsed);
    assert_eq!(ready.phase, RunPhase::Preparing);
    assert_eq!(ready.status, RunStatus::Running);
    assert_eq!(
        ready_fx,
        vec![RunEffect::TransitionStatus {
            from: RunStatus::BackoffWait,
            to: RunStatus::Running,
            error_key: None,
        }]
    );
}
