//! Parent-turn batch adapter: prefetch dequeue, steering/waiting boundaries, and dispatch
//! preparation delegating SQLite/DAG settlement to `parent_commit`.

#[cfg(feature = "desktop-host")]
use std::collections::HashMap;
use std::time::Instant;

use bistre_protocol::ToolRiskTier;
use bistre_storage::ToolStepSettlement;
use serde_json::{Value, json};

#[cfg(feature = "desktop-host")]
use crate::agent::tool_prefetch::PrefetchedToolCall;
use crate::durability::{ToolPreDispatchInput, ToolPreDispatchOutcome, begin_tool_pre_dispatch};
use crate::events::note_write;
use crate::replay_policy::StoredToolCall;

use super::pipeline::{AuthorizePrep, BatchAdapter, CallGate, CallOutcome, DispatchPrep};
use super::{BatchContext, ToolBatchOutcome, running_tool_summary};

/// Stateful sink for one parent assistant turn's tool batch.
pub(super) struct ParentBatchAdapter<'a, 'b> {
    pub(super) ctx: &'a BatchContext<'a, 'b>,
    assistant_node_id: &'a str,
    pub(super) run_step_seq: &'a mut u32,
    #[cfg(feature = "desktop-host")]
    prefetched: HashMap<usize, PrefetchedToolCall>,
    pub(super) outcome: ToolBatchOutcome,
    #[cfg(feature = "desktop-host")]
    pub(super) current_prefetched: Option<PrefetchedToolCall>,
    pub(super) current_pre_dispatch: Option<ToolPreDispatchOutcome>,
    pub(super) current_started: Option<Instant>,
    pub(super) current_duration_ms: i64,
}

impl<'a, 'b> ParentBatchAdapter<'a, 'b> {
    pub(super) fn new(
        ctx: &'a BatchContext<'a, 'b>,
        assistant_node_id: &'a str,
        initial_parent_id: &str,
        run_step_seq: &'a mut u32,
        #[cfg(feature = "desktop-host")] prefetched: HashMap<usize, PrefetchedToolCall>,
    ) -> Self {
        Self {
            ctx,
            assistant_node_id,
            run_step_seq,
            #[cfg(feature = "desktop-host")]
            prefetched,
            outcome: ToolBatchOutcome {
                last_node_id: initial_parent_id.to_owned(),
                any_succeeded: false,
                all_failed: true,
                cancelled: false,
                waiting_for_user: false,
                steered: false,
            },
            #[cfg(feature = "desktop-host")]
            current_prefetched: None,
            current_pre_dispatch: None,
            current_started: None,
            current_duration_ms: 0,
        }
    }

    pub(super) fn into_outcome(mut self, calls_empty: bool) -> ToolBatchOutcome {
        if !self.outcome.steered
            && !self.outcome.cancelled
            && !self.outcome.waiting_for_user
            && !calls_empty
        {
            self.outcome.steered =
                crate::turn_context::has_pending_steer_lane(self.ctx.storage, self.ctx.thread_id);
        }
        self.outcome.all_failed = !calls_empty && self.outcome.all_failed;
        self.outcome
    }
}

impl BatchAdapter for ParentBatchAdapter<'_, '_> {
    fn before_parse(
        &mut self,
        #[cfg(feature = "desktop-host")] call_idx: usize,
        #[cfg(not(feature = "desktop-host"))] _call_idx: usize,
        _call: &StoredToolCall,
    ) -> CallGate {
        self.current_pre_dispatch = None;
        self.current_started = None;
        self.current_duration_ms = 0;
        #[cfg(feature = "desktop-host")]
        {
            let hit = self.prefetched.remove(&call_idx);
            *self.run_step_seq = hit
                .as_ref()
                .map_or_else(|| self.run_step_seq.saturating_add(1), |p| p.step_seq);
            self.current_prefetched = hit;
        }
        #[cfg(not(feature = "desktop-host"))]
        {
            *self.run_step_seq = self.run_step_seq.saturating_add(1);
        }
        CallGate::Proceed
    }

    fn before_authorize(
        &mut self,
        call_idx: usize,
        call: &StoredToolCall,
        risk: ToolRiskTier,
    ) -> AuthorizePrep {
        if !self.outcome.steered
            && call_idx > 0
            && !self.outcome.cancelled
            && !self.outcome.waiting_for_user
        {
            self.outcome.steered =
                crate::turn_context::has_pending_steer_lane(self.ctx.storage, self.ctx.thread_id);
        }
        if self.outcome.steered
            || self.outcome.waiting_for_user
            || self.ctx.cancel_flag.is_stopped()
        {
            if !self.outcome.steered && !self.outcome.waiting_for_user {
                self.outcome.cancelled = true;
            }
            let msg = if self.outcome.steered {
                "Skipped: user sent a steering message."
            } else if self.outcome.waiting_for_user {
                "Not run: the run stopped to wait for the user's answer."
            } else {
                "Cancelled by user before tool execution."
            };
            self.settle_prefetched_or_reject(
                call,
                risk,
                "cancelled",
                &json!({ "error": msg }),
                msg,
            );
            return AuthorizePrep::Skip;
        }
        #[cfg(feature = "desktop-host")]
        let skip_approval_for_prefetch = self.current_prefetched.is_some();
        #[cfg(not(feature = "desktop-host"))]
        let skip_approval_for_prefetch = false;
        AuthorizePrep::Proceed {
            skip_approval_for_prefetch,
        }
    }

    fn on_starting(&mut self, call: &StoredToolCall, parsed_args: &Value, risk: ToolRiskTier) {
        self.emit_update(
            call,
            risk,
            "running",
            (running_tool_summary(&call.name, parsed_args), String::new()),
            0,
        );
        self.current_started = Some(Instant::now());
    }

    fn prepare_dispatch(&mut self, call: &StoredToolCall, risk: ToolRiskTier) -> DispatchPrep {
        #[cfg(feature = "desktop-host")]
        if let Some(hit) = self.current_prefetched.take() {
            self.current_pre_dispatch = Some(hit.pre_dispatch);
            self.current_duration_ms = hit.duration_ms;
            return DispatchPrep::Prefetched(hit.outcome);
        }
        match begin_tool_pre_dispatch(
            self.ctx.storage,
            &ToolPreDispatchInput {
                run_id: self.ctx.run_id,
                step_index: *self.run_step_seq,
                call_id: &call.call_id,
                tool_name: &call.name,
                risk_tier: risk,
                arguments_json: &call.arguments_json,
                now_ms: self.ctx.services.now_unix_ms(),
            },
        ) {
            Ok(outcome) => {
                self.current_pre_dispatch = Some(outcome);
                DispatchPrep::RunLive {
                    assistant_node_id: Some(self.assistant_node_id.to_owned()),
                }
            }
            Err(err) => {
                note_write::<()>("tool_pre_dispatch", Err(err));
                self.commit_failed(
                    call,
                    risk,
                    None,
                    ToolStepSettlement::Skip,
                    "Tool execution aborted: durable intent journal unavailable.",
                    0,
                );
                DispatchPrep::Abort
            }
        }
    }

    fn record_outcome(&mut self, call: &StoredToolCall, outcome: CallOutcome<'_>) {
        match outcome {
            CallOutcome::InvalidArgs => {
                #[cfg(feature = "desktop-host")]
                {
                    self.current_prefetched = None;
                }
                self.commit_failed(
                    call,
                    ToolRiskTier::Tier0ReadOnly,
                    None,
                    ToolStepSettlement::Skip,
                    "Tool arguments are not valid JSON; the call was not run.",
                    0,
                );
            }
            CallOutcome::AuthRejected {
                risk,
                message,
                cancelled,
            } => {
                self.outcome.cancelled |= cancelled;
                self.settle_prefetched_or_reject(
                    call,
                    risk,
                    "failed",
                    &json!({ "error": message }),
                    &message,
                );
            }
            #[cfg(feature = "desktop-host")]
            CallOutcome::HookBlocked {
                risk,
                message,
                cancelled,
            } => self.commit_hook_blocked(call, risk, &message, cancelled),
            CallOutcome::Succeeded {
                parsed_args,
                out,
                spilled,
                committed_text,
                cancelled,
            } => {
                self.finish_dispatch_timing(cancelled);
                self.commit_success(call, &parsed_args, *out, spilled, &committed_text);
            }
            CallOutcome::Failed {
                tool_name,
                risk,
                err,
                approval_feedback,
                cancelled,
            } => {
                self.finish_dispatch_timing(cancelled);
                self.commit_error(call, tool_name, risk, &err, approval_feedback.as_deref());
            }
        }
    }
}
