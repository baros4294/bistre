//! Subagent batch adapter: ephemeral output collection under subagent allowlist and cancel
//! constraints without mutating parent conversation nodes.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use crate::replay_policy::StoredToolCall;

use super::SubagentToolBatchOutcome;
use super::pipeline::{BatchAdapter, CallGate, CallOutcome};

/// Ephemeral sink collecting formatted tool outputs for one subagent step.
pub(super) struct SubagentBatchAdapter<'a> {
    cancel_flag: &'a Arc<AtomicBool>,
    allowed_tools: &'a [String],
    outputs: Vec<String>,
    cancelled: bool,
}

impl<'a> SubagentBatchAdapter<'a> {
    pub(super) fn new(
        cancel_flag: &'a Arc<AtomicBool>,
        allowed_tools: &'a [String],
        capacity: usize,
    ) -> Self {
        Self {
            cancel_flag,
            allowed_tools,
            outputs: Vec::with_capacity(capacity),
            cancelled: false,
        }
    }

    pub(super) fn into_outcome(self) -> SubagentToolBatchOutcome {
        SubagentToolBatchOutcome {
            outputs: self.outputs,
            cancelled: self.cancelled,
        }
    }
}

impl BatchAdapter for SubagentBatchAdapter<'_> {
    fn before_parse(&mut self, _call_idx: usize, call: &StoredToolCall) -> CallGate {
        if self.cancelled || self.cancel_flag.load(Ordering::SeqCst) {
            self.cancelled = true;
            self.outputs
                .push(format!("[{} cancelled]: Cancelled by user.", call.name));
            return CallGate::Skip;
        }
        if !self
            .allowed_tools
            .iter()
            .any(|allowed| allowed == &call.name)
        {
            self.outputs.push(format!(
                "[tool {} denied: outside subagent allowlist]",
                call.name
            ));
            return CallGate::Skip;
        }
        CallGate::Proceed
    }

    fn record_outcome(&mut self, call: &StoredToolCall, outcome: CallOutcome<'_>) {
        match outcome {
            CallOutcome::InvalidArgs => self.outputs.push(format!(
                "[{} error]: Tool arguments are not valid JSON; the call was not run.",
                call.name
            )),
            CallOutcome::AuthRejected {
                message, cancelled, ..
            } => {
                self.cancelled |= cancelled;
                self.outputs
                    .push(format!("[{} denied]: {message}", call.name));
            }
            CallOutcome::HookBlocked {
                message, cancelled, ..
            } => {
                self.cancelled |= cancelled;
                self.outputs
                    .push(format!("[{} blocked]: {message}", call.name));
            }
            CallOutcome::Succeeded {
                committed_text,
                cancelled,
                ..
            } => {
                self.cancelled |= cancelled;
                self.outputs
                    .push(format!("[{}]: {committed_text}", call.name));
            }
            CallOutcome::Failed { err, cancelled, .. } => {
                self.cancelled |= cancelled;
                self.outputs
                    .push(format!("[{} error]: {}", call.name, err.key.as_key()));
            }
        }
    }
}
