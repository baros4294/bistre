//! Pure state, event, and effect data structures for [`super::AgentRunMachine`].

use bistre_protocol::{DiagnosticKey, MoneyMicros, RunStatus};
use serde::{Deserialize, Serialize};

use crate::continuation::IncompleteReason;
use crate::engine::continuation_plan::ContinuationPlan;
use crate::replay_policy::StoredToolCall;

/// Whether a run is a top-level user conversation run or a delegated subagent helper run.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RunKind {
    Primary,
    Subagent,
}

/// Deterministic lifecycle phase owned by [`super::AgentRunMachine`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RunPhase {
    Preparing,
    Streaming,
    Continuing,
    ExecutingTools,
    WaitingApproval,
    WaitingForTasks,
    BackoffWait,
    Finalizing,
    Terminal(RunStatus),
}

impl RunPhase {
    /// Returns the durable [`RunStatus`] corresponding to this phase.
    #[must_use]
    pub const fn run_status(self) -> RunStatus {
        match self {
            Self::Preparing | Self::Streaming | Self::Continuing | Self::ExecutingTools => {
                RunStatus::Running
            }
            Self::WaitingApproval => RunStatus::WaitingApproval,
            Self::WaitingForTasks => RunStatus::WaitingForTasks,
            Self::BackoffWait => RunStatus::BackoffWait,
            Self::Finalizing => RunStatus::Running,
            Self::Terminal(status) => status,
        }
    }

    /// Returns `true` when the machine has reached a terminal phase.
    #[must_use]
    pub const fn is_terminal(self) -> bool {
        matches!(self, Self::Terminal(_))
    }
}

/// Immutable run configuration supplied when constructing [`RunMachineState`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RunMachineConfig {
    pub run_id: String,
    pub thread_id: String,
    pub kind: RunKind,
    pub max_steps: u32,
    pub max_transport_retries: u32,
    pub max_consecutive_tool_failures: u32,
}

/// Pure, serializable state snapshot of one primary or subagent run.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RunMachineState {
    pub config: RunMachineConfig,
    pub phase: RunPhase,
    pub status: RunStatus,
    pub step_index: u32,
    pub run_step_seq: u32,
    pub auto_continue_count: u32,
    pub retry_attempt: u32,
    pub short_retry_count: u32,
    pub consecutive_tool_failures: u32,
    pub total_cost: MoneyMicros,
    pub cancelled: bool,
    pub failed_key: Option<String>,
    pub incomplete_reason: Option<IncompleteReason>,
    pub pending_continuation: Option<ContinuationPlan>,
}

impl RunMachineState {
    /// Initializes a new run state starting in [`RunPhase::Preparing`].
    #[must_use]
    pub const fn new(config: RunMachineConfig) -> Self {
        Self {
            config,
            phase: RunPhase::Preparing,
            status: RunStatus::Running,
            step_index: 0,
            run_step_seq: 0,
            auto_continue_count: 0,
            retry_attempt: 0,
            short_retry_count: 0,
            consecutive_tool_failures: 0,
            total_cost: MoneyMicros::ZERO,
            cancelled: false,
            failed_key: None,
            incomplete_reason: None,
            pending_continuation: None,
        }
    }

    /// Computes the deterministic LLM `request_id` and `run_steps` idempotency key for the
    /// current `(run_id, step_index, auto_continue_count, retry_attempt)` tuple.
    #[must_use]
    pub fn current_llm_idempotency_key(&self) -> String {
        llm_step_idempotency_key(
            &self.config.run_id,
            self.step_index,
            self.auto_continue_count,
            self.retry_attempt,
        )
    }
}

/// Formats the canonical LLM `request_id` and `run_steps` idempotency key from the exact
/// 4-tuple `(run_id, step_index, auto_continue_count, retry_attempt)`.
#[must_use]
pub fn llm_step_idempotency_key(
    run_id: &str,
    step_index: u32,
    auto_continue_count: u32,
    retry_attempt: u32,
) -> String {
    format!("{run_id}:llm:{step_index}:c{auto_continue_count}:r{retry_attempt}")
}

/// Summary of one completed LLM hop fed into [`super::AgentRunMachine::step`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StreamHopResult {
    pub assistant_node_id: Option<String>,
    pub pending_tool_calls: Vec<StoredToolCall>,
    pub paused_turn: bool,
    pub cancelled: bool,
    pub cost_delta: MoneyMicros,
    pub incomplete_reason: Option<IncompleteReason>,
    pub continuation_plan: Option<ContinuationPlan>,
}

/// Summary of one completed tool batch fed into [`super::AgentRunMachine::step`].
#[expect(
    clippy::struct_excessive_bools,
    reason = "Independent outcome flags summarizing one tool batch."
)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ToolBatchResult {
    pub any_succeeded: bool,
    pub all_failed: bool,
    pub cancelled: bool,
    pub waiting_for_user: bool,
}

/// Events consumed by [`super::AgentRunMachine::step`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RunEvent {
    StartStep,
    StreamCompleted(StreamHopResult),
    StreamFailed {
        error_key: DiagnosticKey,
        retryable: bool,
        backoff_ms: Option<u64>,
    },
    BackoffElapsed,
    ToolApprovalRequested,
    ToolApprovalResolved {
        cancelled: bool,
    },
    ToolBatchCompleted(ToolBatchResult),
    WaitingForTasksEntered,
    TasksWokeUp {
        has_work: bool,
        cancelled: bool,
    },
    CancelRequested,
    FinalizeCompleted,
}

/// Typed side effects emitted by [`super::AgentRunMachine::step`] for the runtime executor.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RunEffect {
    TransitionStatus {
        from: RunStatus,
        to: RunStatus,
        error_key: Option<String>,
    },
    InvokeLlm {
        request_id: String,
        idempotency_key: String,
        step_index: u32,
        continuation: Option<ContinuationPlan>,
    },
    ExecuteToolBatch {
        assistant_node_id: String,
        calls: Vec<StoredToolCall>,
    },
    WaitBackoff {
        wait_ms: u64,
        retry_attempt: u32,
    },
    EmitDiagnostic {
        key: DiagnosticKey,
        detail_code: Option<String>,
    },
    FinalizeRun {
        final_status: RunStatus,
        error_key: Option<String>,
        step_index: u32,
        total_cost: MoneyMicros,
    },
}
