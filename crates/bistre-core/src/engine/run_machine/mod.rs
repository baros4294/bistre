//! Pure deterministic `AgentRunMachine` state machine kernel re-exports and
//! `bistre-core` persistence/continuation/recovery adapters.

pub mod continuation;
pub(crate) mod interpreter;
pub mod recovery;
pub mod replay;
pub mod transitions;

pub use replay::{
    ManualClock, ProviderStreamRequest, ProviderStreamTransport, ReplayEngineBuilder, RuntimeClock,
};

#[doc(hidden)]
pub use crate::continuation::classify_incomplete;
#[doc(hidden)]
pub use crate::durability::{
    PostDispatchCommit, ToolPreDispatchInput, begin_tool_pre_dispatch, finish_tool_post_dispatch,
};
pub use crate::durability::{RecoveryReport, recover_interrupted_runs};
#[doc(hidden)]
pub use crate::engine::continuation_plan::ContinuationInputs;
#[doc(hidden)]
pub use crate::engine::continuation_segments::record_hop_segment;
pub use crate::replay_policy::{StoredToolCall, TurnOriginMeta};
pub use crate::wire_stream::StreamOutcome;
pub use bistre_protocol::finish::FinishKind;
pub use bistre_protocol::run_machine::{
    AgentRunMachine, ContinuationPlan, ContinuationTier, IncompleteReason, MAX_AUTO_CONTINUATIONS,
    RunEffect, RunEvent, RunKind, RunMachineConfig, RunMachineState, RunPhase, StreamHopResult,
    ToolBatchResult, ToolReplaySafety, classify_tool_replay_safety, llm_step_idempotency_key,
};
