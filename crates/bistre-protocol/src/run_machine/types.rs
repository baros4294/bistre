//! Pure state, event, effect, and tool replay safety data structures for [`super::AgentRunMachine`].

use std::collections::VecDeque;

use serde::{Deserialize, Serialize};

use super::continuation_types::{ContinuationPlan, IncompleteReason};
use super::stream_stitch::{canonical_tool_batch_signature, detect_tool_cycle};
use crate::replay_types::StoredToolCall;
use crate::{DiagnosticKey, MoneyMicros, RunStatus};

/// Canonical read-only observation tools safe to re-run without duplicating side effects.
pub const REPLAY_SAFE_TOOLS: [&str; 8] = [
    "read",
    "grep",
    "glob",
    "diff",
    "skill_load",
    "mcp_schema",
    "history_search",
    "history_open",
];

/// Whether a tool call is safe to re-run automatically if the host crashed mid-call.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ToolReplaySafety {
    /// Pure or read-only observation (`read`, `grep`, `glob`, `diff`, `skill_load`,
    /// `mcp_schema`, `history_search`, `history_open`): safe to replay without duplicating side effects.
    ReplaySafe,
    /// Side-effecting or external (`edit`, `shell`, `web_fetch`, `web_search`, `computer_use`,
    /// `agent_memory`, `mcp:*`): never auto-replayed after a crash.
    NonIdempotent,
}

/// Classifies whether `tool_name` may be safely replayed after an unexpected process crash.
#[must_use]
pub fn classify_tool_replay_safety(tool_name: &str) -> ToolReplaySafety {
    if REPLAY_SAFE_TOOLS.contains(&tool_name) {
        ToolReplaySafety::ReplaySafe
    } else {
        ToolReplaySafety::NonIdempotent
    }
}

/// Whether a run is a top-level user conversation run or a delegated subagent helper run.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
#[serde(rename_all = "snake_case")]
pub enum RunKind {
    Primary,
    Subagent,
    #[serde(other)]
    Unknown,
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

/// Hydrated pending tool batch reconstructed from durable intents and assistant wire metadata.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HydratedToolBatch {
    pub assistant_node_id: String,
    pub calls: Vec<StoredToolCall>,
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
    pub pending_tool_batch: Option<HydratedToolBatch>,
    pub pending_backoff_until_ms: Option<i64>,
    pub tool_batch_history: VecDeque<String>,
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
            pending_tool_batch: None,
            pending_backoff_until_ms: None,
            tool_batch_history: VecDeque::new(),
        }
    }

    /// Hydrates the state machine directly into [`RunPhase::ExecutingTools`] for pending tool replay.
    pub fn hydrate_tool_batch(&mut self, batch: HydratedToolBatch) {
        self.phase = RunPhase::ExecutingTools;
        self.status = RunStatus::Running;
        self.pending_tool_batch = Some(batch);
        self.pending_backoff_until_ms = None;
    }

    /// Hydrates the state machine directly into [`RunPhase::BackoffWait`] for a durable retry deadline.
    pub fn hydrate_backoff_wait(&mut self, retry_after_ms: i64) {
        self.phase = RunPhase::BackoffWait;
        self.status = RunStatus::BackoffWait;
        self.pending_tool_batch = None;
        self.pending_backoff_until_ms = Some(retry_after_ms);
    }

    /// Returns `true` when the machine will reject `calls` or `paused_turn` due to `max_steps`
    /// or a detected tool-call cycle, allowing callers to strip unexecuted tool calls on commit.
    #[must_use]
    pub fn will_gate_tools(&self, calls: &[StoredToolCall], paused_turn: bool) -> bool {
        if self.config.max_steps > 0
            && self.step_index >= self.config.max_steps
            && (!calls.is_empty() || paused_turn)
        {
            return true;
        }
        if !calls.is_empty() {
            let sig = canonical_tool_batch_signature(calls);
            return detect_tool_cycle(&self.tool_batch_history, &sig);
        }
        false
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
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct StreamHopResult {
    pub assistant_node_id: Option<String>,
    pub pending_tool_calls: Vec<StoredToolCall>,
    pub paused_turn: bool,
    pub cancelled: bool,
    pub cost_delta: MoneyMicros,
    pub incomplete_reason: Option<IncompleteReason>,
    pub continuation_plan: Option<ContinuationPlan>,
    pub check_steering: bool,
    pub commit_failed_key: Option<String>,
}

/// Summary of one completed tool batch fed into [`super::AgentRunMachine::step`].
#[expect(
    clippy::struct_excessive_bools,
    reason = "Independent outcome flags summarizing one tool batch."
)]
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct ToolBatchResult {
    pub any_succeeded: bool,
    pub all_failed: bool,
    pub cancelled: bool,
    pub waiting_for_user: bool,
    pub steered: bool,
}

/// Events consumed by [`super::AgentRunMachine::step`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RunEvent {
    StartStep,
    ResumeToolBatch,
    ResumeBackoff {
        wait_ms: u64,
    },
    StreamCompleted(StreamHopResult),
    StreamFailed {
        error_key: DiagnosticKey,
        detail_code: Option<String>,
        retryable: bool,
        backoff_ms: Option<u64>,
    },
    StreamInterruptedPartial {
        reason: IncompleteReason,
    },
    ContextCompacted,
    StepFailed {
        error_key: DiagnosticKey,
        detail_code: Option<String>,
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
    SteeringResolved {
        has_work: bool,
        cancelled: bool,
        failed_key: Option<String>,
    },
    CancelRequested,
    FinalizeCompleted,
}

impl RunEvent {
    #[must_use]
    pub const fn stream_failed(
        error_key: DiagnosticKey,
        detail_code: Option<String>,
        backoff_ms: Option<u64>,
    ) -> Self {
        Self::StreamFailed {
            error_key,
            detail_code,
            retryable: backoff_ms.is_some(),
            backoff_ms,
        }
    }

    #[must_use]
    pub const fn steering(has_work: bool, cancelled: bool, failed_key: Option<String>) -> Self {
        Self::SteeringResolved {
            has_work,
            cancelled,
            failed_key,
        }
    }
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
    ResolveSteering,
    FinalizeRun {
        final_status: RunStatus,
        error_key: Option<String>,
        step_index: u32,
        total_cost: MoneyMicros,
    },
}
