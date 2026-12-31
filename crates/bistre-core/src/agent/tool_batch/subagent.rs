//! Subagent batch adapter: ephemeral output collection under subagent allowlist and cancel
//! constraints without mutating parent conversation nodes.

use crate::providers::AtomicStopSignal;
use std::sync::Arc;

use crate::replay_policy::StoredToolCall;

use super::pipeline::{BatchAdapter, CallGate, CallOutcome};
use super::{SubagentToolBatchOutcome, SubagentToolCallOutcome};

/// Ephemeral sink collecting structured per-call tool outcomes for one subagent step.
pub(super) struct SubagentBatchAdapter<'a> {
    cancel_flag: &'a Arc<AtomicStopSignal>,
    allowed_tools: &'a [String],
    outcomes: Vec<SubagentToolCallOutcome>,
    cancelled: bool,
}

impl<'a> SubagentBatchAdapter<'a> {
    pub(super) fn new(
        cancel_flag: &'a Arc<AtomicStopSignal>,
        allowed_tools: &'a [String],
        capacity: usize,
    ) -> Self {
        Self {
            cancel_flag,
            allowed_tools,
            outcomes: Vec::with_capacity(capacity),
            cancelled: false,
        }
    }

    pub(super) fn into_outcome(self) -> SubagentToolBatchOutcome {
        SubagentToolBatchOutcome {
            outcomes: self.outcomes,
            cancelled: self.cancelled,
        }
    }

    fn push_outcome(&mut self, call: &StoredToolCall, output_text: String, is_error: bool) {
        self.outcomes.push(SubagentToolCallOutcome {
            call_id: call.call_id.clone(),
            tool_name: call.name.clone(),
            output_text,
            is_error,
        });
    }
}

impl BatchAdapter for SubagentBatchAdapter<'_> {
    fn before_parse(&mut self, _call_idx: usize, call: &StoredToolCall) -> CallGate {
        if self.cancelled || self.cancel_flag.is_stopped() {
            self.cancelled = true;
            self.push_outcome(
                call,
                format!("[{} cancelled]: Cancelled by user.", call.name),
                true,
            );
            return CallGate::Skip;
        }
        if !self
            .allowed_tools
            .iter()
            .any(|allowed| allowed == &call.name)
        {
            self.push_outcome(
                call,
                format!("[tool {} denied: outside subagent allowlist]", call.name),
                true,
            );
            return CallGate::Skip;
        }
        CallGate::Proceed
    }

    fn record_outcome<'a>(
        &'a mut self,
        call: &'a StoredToolCall,
        outcome: CallOutcome<'a>,
    ) -> crate::BoxFuture<'a, ()> {
        match outcome {
            CallOutcome::InvalidArgs => self.push_outcome(
                call,
                format!(
                    "[{} error]: Tool arguments are not valid JSON; the call was not run.",
                    call.name
                ),
                true,
            ),
            CallOutcome::AuthRejected {
                message, cancelled, ..
            } => {
                self.cancelled |= cancelled;
                self.push_outcome(call, format!("[{} denied]: {message}", call.name), true);
            }
            #[cfg(feature = "desktop-host")]
            CallOutcome::HookBlocked {
                message, cancelled, ..
            } => {
                self.cancelled |= cancelled;
                self.push_outcome(call, format!("[{} blocked]: {message}", call.name), true);
            }
            CallOutcome::Succeeded {
                out,
                committed_text,
                cancelled,
                ..
            } => {
                self.cancelled |= cancelled;
                self.push_outcome(call, committed_text, !out.ok);
            }
            CallOutcome::Failed { err, cancelled, .. } => {
                self.cancelled |= cancelled;
                self.push_outcome(
                    call,
                    format!("[{} error]: {}", call.name, err.key.as_key()),
                    true,
                );
            }
        }
        Box::pin(std::future::ready(()))
    }
}
