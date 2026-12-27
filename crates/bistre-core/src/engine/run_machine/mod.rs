//! Pure deterministic `AgentRunMachine` state machine kernel re-exports and
//! `bistre-core` persistence/continuation/recovery adapters.

pub(crate) mod interpreter;
pub mod recovery;
pub mod replay;
pub mod transitions;
pub mod wire_replay;
pub(crate) mod wire_tap;

pub use replay::{
    ManualClock, ProviderStreamRequest, ProviderStreamTransport, ReplayEngineBuilder, RuntimeClock,
};
pub use wire_replay::{
    ToolExecutionTransport, WireReplayDriver, fingerprint_history_request,
    replay_turn_through_wire_parser,
};
pub use wire_tap::hash_tools_wire;

#[doc(hidden)]
pub use crate::durability::{
    PostDispatchCommit, ToolPreDispatchInput, begin_tool_pre_dispatch, finish_tool_post_dispatch,
};
pub use crate::durability::{RecoveryReport, recover_interrupted_runs};
pub use crate::providers::AtomicStopSignal;
pub use crate::replay_policy::{StoredToolCall, TurnOriginMeta};
pub use crate::wire_stream::StreamOutcome;
pub use bistre_protocol::finish::FinishKind;
pub use bistre_protocol::run_machine::{
    AgentRunMachine, ContinuationPlan, ContinuationTier, HydratedToolBatch, IncompleteReason,
    MAX_AUTO_CONTINUATIONS, RunEffect, RunEvent, RunKind, RunMachineConfig, RunMachineState,
    RunPhase, StreamHopResult, ToolBatchResult, ToolReplaySafety, classify_tool_replay_safety,
    llm_step_idempotency_key,
};
