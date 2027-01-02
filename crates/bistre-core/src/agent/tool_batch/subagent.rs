//! Subagent batch adapter: ephemeral output collection with concurrent read-only segment
//! prefetching under subagent allowlist and cancel constraints without mutating parent nodes.

#[cfg(feature = "desktop-host")]
use std::collections::HashMap;

#[cfg(feature = "desktop-host")]
use bistre_protocol::{BistreResult, ToolRiskTier};

#[cfg(feature = "desktop-host")]
use crate::agent::tool_prefetch::prefetch_subagent_segment_reads;
use crate::replay_policy::StoredToolCall;
#[cfg(feature = "desktop-host")]
use crate::tools::ToolExecutionOutput;

#[cfg(feature = "desktop-host")]
use super::pipeline::{AuthorizePrep, DispatchPrep};
use super::pipeline::{BatchAdapter, CallGate, CallOutcome};
use super::{BatchContext, SubagentToolBatchOutcome, SubagentToolCallOutcome};

/// Ephemeral sink collecting structured per-call tool outcomes for one subagent step.
pub(super) struct SubagentBatchAdapter<'a, 'b> {
    ctx: &'a BatchContext<'a, 'b>,
    allowed_tools: &'a [String],
    #[cfg(feature = "desktop-host")]
    prefetched: HashMap<usize, BistreResult<ToolExecutionOutput>>,
    #[cfg(feature = "desktop-host")]
    current_prefetched: Option<BistreResult<ToolExecutionOutput>>,
    #[cfg(feature = "desktop-host")]
    next_segment_scan_idx: usize,
    outcomes: Vec<SubagentToolCallOutcome>,
    cancelled: bool,
}

impl<'a, 'b> SubagentBatchAdapter<'a, 'b> {
    pub(super) fn new(
        ctx: &'a BatchContext<'a, 'b>,
        allowed_tools: &'a [String],
        capacity: usize,
    ) -> Self {
        Self {
            ctx,
            allowed_tools,
            #[cfg(feature = "desktop-host")]
            prefetched: HashMap::new(),
            #[cfg(feature = "desktop-host")]
            current_prefetched: None,
            #[cfg(feature = "desktop-host")]
            next_segment_scan_idx: 0,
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

impl BatchAdapter for SubagentBatchAdapter<'_, '_> {
    #[cfg(feature = "desktop-host")]
    fn prepare_segment<'a>(
        &'a mut self,
        call_idx: usize,
        calls: &'a [StoredToolCall],
    ) -> crate::BoxFuture<'a, ()> {
        Box::pin(async move {
            if self.cancelled
                || self.ctx.cancel_flag.is_stopped()
                || self.prefetched.contains_key(&call_idx)
                || call_idx < self.next_segment_scan_idx
            {
                return;
            }
            let hits = prefetch_subagent_segment_reads(
                self.ctx.storage,
                self.ctx.services,
                self.ctx.catalog,
                self.ctx.cancel_flag,
                self.ctx.thread_id,
                self.ctx.run_id,
                self.ctx.run_policy,
                calls,
                call_idx,
                self.allowed_tools,
            )
            .await;
            self.next_segment_scan_idx = hits
                .keys()
                .copied()
                .max()
                .map_or(call_idx.saturating_add(1), |m| m.saturating_add(1));
            self.prefetched.extend(hits);
        })
    }

    fn before_parse(
        &mut self,
        #[cfg(feature = "desktop-host")] call_idx: usize,
        #[cfg(not(feature = "desktop-host"))] _call_idx: usize,
        call: &StoredToolCall,
    ) -> CallGate {
        #[cfg(feature = "desktop-host")]
        {
            self.current_prefetched = self.prefetched.remove(&call_idx);
        }
        if self.cancelled || self.ctx.cancel_flag.is_stopped() {
            #[cfg(feature = "desktop-host")]
            {
                self.current_prefetched = None;
            }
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
            #[cfg(feature = "desktop-host")]
            {
                self.current_prefetched = None;
            }
            self.push_outcome(
                call,
                format!("[tool {} denied: outside subagent allowlist]", call.name),
                true,
            );
            return CallGate::Skip;
        }
        CallGate::Proceed
    }

    #[cfg(feature = "desktop-host")]
    fn before_authorize<'a>(
        &'a mut self,
        _call_idx: usize,
        _call: &'a StoredToolCall,
        _risk: ToolRiskTier,
    ) -> crate::BoxFuture<'a, AuthorizePrep> {
        Box::pin(std::future::ready(AuthorizePrep::Proceed {
            skip_approval_for_prefetch: self.current_prefetched.is_some(),
        }))
    }

    #[cfg(feature = "desktop-host")]
    fn prepare_dispatch<'a>(
        &'a mut self,
        _call: &'a StoredToolCall,
        _risk: ToolRiskTier,
    ) -> crate::BoxFuture<'a, DispatchPrep> {
        if let Some(hit) = self.current_prefetched.take() {
            return Box::pin(std::future::ready(DispatchPrep::Prefetched(hit)));
        }
        Box::pin(std::future::ready(DispatchPrep::RunLive {
            assistant_node_id: None,
        }))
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
