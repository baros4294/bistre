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
        }),
    );
    assert_eq!(s2.phase, RunPhase::WaitingForTasks);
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
