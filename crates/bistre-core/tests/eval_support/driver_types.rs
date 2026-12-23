//! Report, trace, and configuration types for [`super::driver::KernelDriver`].

use bistre_core::run_machine::{ContinuationTier, RunMachineState, RunPhase, StreamOutcome};
use bistre_protocol::{ProviderDialect, RunStatus};
use serde::{Deserialize, Serialize};

/// One recorded transition in a deterministic replay trace.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct TraceEntry {
    pub phase: RunPhase,
    pub status: RunStatus,
    pub step_index: u32,
    pub auto_continue_count: u32,
    pub retry_attempt: u32,
}

/// Complete deterministic execution transcript and trace returned by
/// [`super::driver::KernelDriver::run`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct KernelRunReport {
    pub final_status: RunStatus,
    pub trace: Vec<TraceEntry>,
    pub request_ids: Vec<String>,
    pub continuation_plan_calls: u32,
    pub continuation_tiers: Vec<String>,
    pub final_assistant_text: String,
    pub tool_outputs: Vec<String>,
}

/// Configuration for continuation planning inside [`super::driver::KernelDriver`].
#[expect(
    clippy::struct_excessive_bools,
    reason = "Mirrors independent provider continuation feature flags."
)]
#[derive(Debug, Clone)]
pub(crate) struct KernelContinuationConfig {
    pub dialect: ProviderDialect,
    pub store_enabled: bool,
    pub background_long_decode: bool,
    pub use_stateful_chaining: bool,
    pub persistent_mode: bool,
    pub model_id: String,
    pub provider_id: String,
}

impl Default for KernelContinuationConfig {
    fn default() -> Self {
        Self {
            dialect: ProviderDialect::OpenAi,
            store_enabled: false,
            background_long_decode: false,
            use_stateful_chaining: false,
            persistent_mode: true,
            model_id: "test-chat-model".to_owned(),
            provider_id: "test-provider".to_owned(),
        }
    }
}

pub(super) struct DriverLoopState {
    pub machine: RunMachineState,
    pub parent_id: String,
    pub accumulated: Option<StreamOutcome>,
    pub trace: Vec<TraceEntry>,
    pub request_ids: Vec<String>,
    pub continuation_plan_calls: u32,
    pub continuation_tiers: Vec<String>,
    pub final_assistant_text: String,
    pub tool_outputs: Vec<String>,
}

impl DriverLoopState {
    pub(super) fn new(
        config: bistre_core::run_machine::RunMachineConfig,
        parent_id: String,
    ) -> Self {
        Self {
            machine: RunMachineState::new(config),
            parent_id,
            accumulated: None,
            trace: Vec::new(),
            request_ids: Vec::new(),
            continuation_plan_calls: 0,
            continuation_tiers: Vec::new(),
            final_assistant_text: String::new(),
            tool_outputs: Vec::new(),
        }
    }

    pub(super) fn into_report(self) -> KernelRunReport {
        KernelRunReport {
            final_status: self.machine.status,
            trace: self.trace,
            request_ids: self.request_ids,
            continuation_plan_calls: self.continuation_plan_calls,
            continuation_tiers: self.continuation_tiers,
            final_assistant_text: self.final_assistant_text,
            tool_outputs: self.tool_outputs,
        }
    }

    pub(super) fn record_trace(&mut self) {
        self.trace.push(TraceEntry {
            phase: self.machine.phase,
            status: self.machine.status,
            step_index: self.machine.step_index,
            auto_continue_count: self.machine.auto_continue_count,
            retry_attempt: self.machine.retry_attempt,
        });
    }
}

pub(super) const fn tier_label(tier: &ContinuationTier) -> &'static str {
    match tier {
        ContinuationTier::Tier0TransportResume { .. } => "tier0_transport_resume",
        ContinuationTier::GeminiContinuationToken { .. } => "gemini_continuation_token",
        ContinuationTier::Tier1AServerChain { .. } => "tier1a_server_chain",
        ContinuationTier::Tier1BCStatelessReplay { .. } => "tier1bc_stateless_replay",
        ContinuationTier::Tier1DCleanRetry => "tier1d_clean_retry",
        ContinuationTier::Tier1DUnsignedCarryover { .. } => "tier1d_unsigned_carryover",
        ContinuationTier::Stop => "stop",
    }
}
