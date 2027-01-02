//! Parent-turn batch adapter: prefetch dequeue, steering/waiting boundaries, and dispatch
//! preparation delegating SQLite/DAG settlement to `parent_commit`.

#[cfg(feature = "desktop-host")]
use std::collections::HashMap;
use std::sync::Arc;
use std::time::Instant;

use bistre_protocol::ToolRiskTier;
use bistre_storage::{ToolIntentState, ToolStepSettlement};
use serde_json::Value;

#[cfg(feature = "desktop-host")]
use crate::agent::tool_prefetch::{
    PrefetchedToolCall, SpeculativePrefetcher, prefetch_segment_reads,
};
use crate::durability::{
    PostDispatchCommit, ToolPreDispatchInput, ToolPreDispatchOutcome, begin_tool_pre_dispatch,
    finish_tool_post_dispatch,
};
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
    #[cfg(feature = "desktop-host")]
    speculative: Option<SpeculativePrefetcher>,
    #[cfg(feature = "desktop-host")]
    next_segment_scan_idx: usize,
    pub(super) outcome: ToolBatchOutcome,
    #[cfg(feature = "desktop-host")]
    pub(super) current_prefetched: Option<PrefetchedToolCall>,
    pub(super) current_pre_dispatch: Option<ToolPreDispatchOutcome>,
    current_call_id: Option<String>,
    pub(super) current_started: Option<Instant>,
    pub(super) current_duration_ms: i64,
}

impl<'a, 'b> ParentBatchAdapter<'a, 'b> {
    pub(super) fn new(
        ctx: &'a BatchContext<'a, 'b>,
        assistant_node_id: &'a str,
        initial_parent_id: &str,
        run_step_seq: &'a mut u32,
        #[cfg(feature = "desktop-host")] speculative: Option<SpeculativePrefetcher>,
    ) -> Self {
        Self {
            ctx,
            assistant_node_id,
            run_step_seq,
            #[cfg(feature = "desktop-host")]
            prefetched: HashMap::new(),
            #[cfg(feature = "desktop-host")]
            speculative,
            #[cfg(feature = "desktop-host")]
            next_segment_scan_idx: 0,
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
            current_call_id: None,
            current_started: None,
            current_duration_ms: 0,
        }
    }

    pub(super) fn into_outcome(mut self, calls_empty: bool) -> ToolBatchOutcome {
        self.outcome.all_failed = !calls_empty && self.outcome.all_failed;
        std::mem::replace(
            &mut self.outcome,
            ToolBatchOutcome {
                last_node_id: String::new(),
                any_succeeded: false,
                all_failed: false,
                cancelled: false,
                waiting_for_user: false,
                steered: false,
            },
        )
    }

    async fn prepare_live_dispatch(
        &mut self,
        call: &StoredToolCall,
        risk: ToolRiskTier,
    ) -> DispatchPrep {
        let thread_id = self.ctx.thread_id.to_owned();
        let run_id = self.ctx.run_id.to_owned();
        let step_index = *self.run_step_seq;
        let call_owned = call.clone();
        let now_ms = self.ctx.services.now_unix_ms();
        let events_tx = self.ctx.events_tx.clone();
        let parent_id = self.outcome.last_node_id.clone();
        let check_steer = self.should_check_steer();
        let joined = crate::off_worker::off_worker(self.ctx.storage, move |st| {
            match begin_tool_pre_dispatch(
                st,
                &ToolPreDispatchInput {
                    run_id: &run_id,
                    step_index,
                    call_id: &call_owned.call_id,
                    tool_name: &call_owned.name,
                    risk_tier: risk,
                    arguments_json: &call_owned.arguments_json,
                    now_ms,
                },
            ) {
                Ok(outcome) => Ok(Ok(outcome)),
                Err(err) => {
                    note_write::<()>("tool_pre_dispatch", Err(err));
                    let next_id = finish_tool_post_dispatch(
                        st,
                        &events_tx,
                        PostDispatchCommit {
                            thread_id: &thread_id,
                            run_id: &run_id,
                            parent_id: &parent_id,
                            call: &call_owned,
                            risk_tier: risk,
                            intent_state: None,
                            step: ToolStepSettlement::Skip,
                            output_text: "Tool execution aborted: durable intent journal unavailable.",
                            is_error: true,
                            media_attachments: Vec::new(),
                            diff_text: None,
                            checkpoint_id: None,
                            duration_ms: 0,
                        },
                    );
                    let steered =
                        check_steer && crate::turn_context::has_pending_steer_lane(st, &thread_id);
                    Ok(Err((next_id, steered)))
                }
            }
        })
        .await;
        match note_write("tool_pre_dispatch_off_worker", joined) {
            Some(Ok(outcome)) => {
                self.current_pre_dispatch = Some(outcome);
                DispatchPrep::RunLive {
                    assistant_node_id: Some(self.assistant_node_id.to_owned()),
                }
            }
            Some(Err((next_id, steered))) => {
                self.outcome.last_node_id = next_id;
                self.outcome.steered |= steered;
                DispatchPrep::Abort
            }
            None => DispatchPrep::Abort,
        }
    }
}

impl BatchAdapter for ParentBatchAdapter<'_, '_> {
    #[cfg(feature = "desktop-host")]
    fn prepare_segment<'a>(
        &'a mut self,
        call_idx: usize,
        calls: &'a [StoredToolCall],
    ) -> crate::BoxFuture<'a, ()> {
        Box::pin(async move {
            if self.outcome.steered
                || self.outcome.waiting_for_user
                || self.ctx.cancel_flag.is_stopped()
            {
                self.speculative = None;
                return;
            }
            if self.prefetched.contains_key(&call_idx) || call_idx < self.next_segment_scan_idx {
                return;
            }
            let speculative = if call_idx == 0 {
                self.speculative.take()
            } else {
                None
            };
            let hits = prefetch_segment_reads(
                self.ctx.storage,
                self.ctx.services,
                self.ctx.catalog,
                self.ctx.cancel_flag,
                self.ctx.thread_id,
                self.ctx.run_id,
                *self.run_step_seq,
                self.ctx.run_policy,
                calls,
                call_idx,
                speculative,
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
        self.current_pre_dispatch = None;
        self.current_call_id = Some(call.call_id.clone());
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

    fn before_authorize<'a>(
        &'a mut self,
        _call_idx: usize,
        call: &'a StoredToolCall,
        risk: ToolRiskTier,
    ) -> crate::BoxFuture<'a, AuthorizePrep> {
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
            return Box::pin(async move {
                self.settle_prefetched_or_reject(call, risk, "cancelled", msg)
                    .await;
                AuthorizePrep::Skip
            });
        }
        #[cfg(feature = "desktop-host")]
        let skip_approval_for_prefetch = self.current_prefetched.is_some();
        #[cfg(not(feature = "desktop-host"))]
        let skip_approval_for_prefetch = false;
        Box::pin(std::future::ready(AuthorizePrep::Proceed {
            skip_approval_for_prefetch,
        }))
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

    fn prepare_dispatch<'a>(
        &'a mut self,
        call: &'a StoredToolCall,
        risk: ToolRiskTier,
    ) -> crate::BoxFuture<'a, DispatchPrep> {
        #[cfg(feature = "desktop-host")]
        if let Some(hit) = self.current_prefetched.take() {
            self.current_pre_dispatch = Some(hit.pre_dispatch);
            self.current_duration_ms = hit.duration_ms;
            return Box::pin(std::future::ready(DispatchPrep::Prefetched(hit.outcome)));
        }
        Box::pin(self.prepare_live_dispatch(call, risk))
    }

    fn record_outcome<'a>(
        &'a mut self,
        call: &'a StoredToolCall,
        outcome: CallOutcome<'a>,
    ) -> crate::BoxFuture<'a, ()> {
        Box::pin(async move {
            match outcome {
                CallOutcome::InvalidArgs => {
                    self.settle_prefetched_or_reject(
                        call,
                        ToolRiskTier::Tier0ReadOnly,
                        "failed",
                        "Tool arguments are not valid JSON; the call was not run.",
                    )
                    .await;
                }
                CallOutcome::AuthRejected {
                    risk,
                    message,
                    cancelled,
                } => {
                    self.outcome.cancelled |= cancelled;
                    self.settle_prefetched_or_reject(call, risk, "failed", &message)
                        .await;
                }
                #[cfg(feature = "desktop-host")]
                CallOutcome::HookBlocked {
                    risk,
                    message,
                    cancelled,
                } => {
                    self.commit_hook_blocked(call, risk, &message, cancelled)
                        .await;
                }
                CallOutcome::Succeeded {
                    parsed_args,
                    out,
                    spilled,
                    committed_text,
                    cancelled,
                } => {
                    self.finish_dispatch_timing(cancelled);
                    self.commit_success(call, parsed_args, *out, spilled, committed_text)
                        .await;
                }
                CallOutcome::Failed {
                    tool_name,
                    risk,
                    err,
                    approval_feedback,
                    cancelled,
                } => {
                    self.finish_dispatch_timing(cancelled);
                    self.commit_error(call, tool_name, risk, &err, approval_feedback.as_deref())
                        .await;
                }
            }
        })
    }
}

impl Drop for ParentBatchAdapter<'_, '_> {
    fn drop(&mut self) {
        let mut unsettled: Vec<(String, Option<String>, ToolIntentState, i64)> = Vec::new();
        #[cfg(feature = "desktop-host")]
        {
            for (_, hit) in std::mem::take(&mut self.prefetched) {
                unsettled.push((
                    hit.call_id,
                    hit.pre_dispatch.step_id,
                    ToolIntentState::Failed,
                    hit.duration_ms,
                ));
            }
            if let Some(hit) = self.current_prefetched.take() {
                unsettled.push((
                    hit.call_id,
                    hit.pre_dispatch.step_id,
                    ToolIntentState::Failed,
                    hit.duration_ms,
                ));
            }
        }
        if let (Some(pre), Some(call_id)) = (
            self.current_pre_dispatch.take(),
            self.current_call_id.take(),
        ) {
            let state = if pre.replay_safe {
                ToolIntentState::Failed
            } else {
                ToolIntentState::Indeterminate
            };
            unsettled.push((call_id, pre.step_id, state, self.current_duration_ms));
        }
        if unsettled.is_empty() {
            return;
        }
        let storage = Arc::clone(self.ctx.storage);
        let run_id = self.ctx.run_id.to_owned();
        let finish = move || {
            let now_ms = crate::turn_context::utc_now_unix_ms();
            let output_json = r#"{"error":"tool_batch_dropped"}"#.to_owned();
            for (call_id, step_id, intent_state, duration_ms) in unsettled {
                if let Some(step_id) = step_id {
                    let res = storage.complete_run_step(
                        step_id,
                        bistre_protocol::RunStepStatus::Cancelled,
                        output_json.clone(),
                        duration_ms,
                    );
                    note_write("batch_drop_step_settle", res);
                }
                let res = storage.transition_tool_execution_intent(
                    run_id.clone(),
                    call_id,
                    intent_state,
                    now_ms,
                );
                note_write("batch_drop_intent_settle", res);
            }
        };
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            drop(crate::task_spawn::spawn_blocking_on_erased(&handle, finish));
        } else {
            finish();
        }
    }
}
