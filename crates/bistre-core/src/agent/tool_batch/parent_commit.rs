//! Durable SQLite/DAG commit, step settlement, and event emission helpers for
//! `ParentBatchAdapter`.

use std::time::Instant;

use bistre_protocol::{BistreError, DiagnosticKey, EngineEvent, ToolRiskTier};
use bistre_storage::{ToolIntentState, ToolStepSettlement};
use serde::Serialize;
use serde_json::Value;

use crate::agent::shell_prefix_allowlist::append_approval_feedback;
use crate::durability::{PostDispatchCommit, finish_tool_post_dispatch};
use crate::events::{emit, note_write};
use crate::replay_policy::StoredToolCall;
use crate::tools::ToolExecutionOutput;

use super::parent::ParentBatchAdapter;

impl ParentBatchAdapter<'_, '_> {
    pub(super) const fn should_check_steer(&self) -> bool {
        !self.outcome.steered && !self.outcome.cancelled && !self.outcome.waiting_for_user
    }

    pub(super) async fn commit_failed(
        &mut self,
        call: &StoredToolCall,
        risk_tier: ToolRiskTier,
        intent_state: Option<ToolIntentState>,
        step: ToolStepSettlement,
        output_text: &str,
        duration_ms: i64,
    ) {
        let events_tx = self.ctx.events_tx.clone();
        let thread_id = self.ctx.thread_id.to_owned();
        let run_id = self.ctx.run_id.to_owned();
        let parent_id = self.outcome.last_node_id.clone();
        let call_owned = call.clone();
        let output_owned = output_text.to_owned();
        let check_steer = self.should_check_steer();
        let res = crate::off_worker::off_worker(self.ctx.storage, move |st| {
            let next_id = finish_tool_post_dispatch(
                st,
                &events_tx,
                PostDispatchCommit {
                    thread_id: &thread_id,
                    run_id: &run_id,
                    parent_id: &parent_id,
                    call: &call_owned,
                    risk_tier,
                    intent_state,
                    step,
                    output_text: &output_owned,
                    is_error: true,
                    media_attachments: Vec::new(),
                    diff_text: None,
                    checkpoint_id: None,
                    duration_ms,
                },
            );
            let steered =
                check_steer && crate::turn_context::has_pending_steer_lane(st, &thread_id);
            Ok((next_id, steered))
        })
        .await;
        if let Some((next_id, steered)) = note_write("tool_post_dispatch_failed", res) {
            self.outcome.last_node_id = next_id;
            self.outcome.steered |= steered;
        }
    }

    pub(super) async fn settle_prefetched_or_reject(
        &mut self,
        call: &StoredToolCall,
        risk: ToolRiskTier,
        #[cfg(feature = "desktop-host")] status: &str,
        #[cfg(not(feature = "desktop-host"))] _status: &str,
        message: &str,
    ) {
        #[cfg(feature = "desktop-host")]
        if let Some(hit) = self.current_prefetched.take() {
            let step_status = bistre_protocol::RunStepStatus::try_parse(status)
                .unwrap_or(bistre_protocol::RunStepStatus::Failed);
            let step = settle_step_id(
                hit.pre_dispatch.step_id,
                step_status,
                &SimpleErrorStepOutput { error: message },
                hit.duration_ms,
            );
            self.commit_failed(
                call,
                risk,
                Some(ToolIntentState::Failed),
                step,
                message,
                hit.duration_ms,
            )
            .await;
            return;
        }
        self.commit_failed(call, risk, None, ToolStepSettlement::Skip, message, 0)
            .await;
    }

    pub(super) fn emit_update(
        &self,
        call: &StoredToolCall,
        risk: ToolRiskTier,
        status: &str,
        summary_and_output: (String, String),
        duration_ms: i64,
    ) {
        emit(
            self.ctx.events_tx,
            EngineEvent::ToolExecutionUpdated {
                thread_id: self.ctx.thread_id.to_owned(),
                run_id: self.ctx.run_id.to_owned(),
                call_id: call.call_id.clone(),
                tool_name: call.name.clone(),
                arguments_json: call.arguments_json.clone(),
                risk_tier: risk,
                status: status.to_owned(),
                summary: summary_and_output.0,
                output_text: summary_and_output.1,
                diff_text: None,
                checkpoint_id: None,
                duration_ms,
            },
        );
    }

    pub(super) fn finish_dispatch_timing(&mut self, call_cancelled: bool) {
        if self.current_duration_ms == 0 {
            self.current_duration_ms = elapsed_ms(self.current_started);
        }
        self.outcome.cancelled |= call_cancelled || self.ctx.cancel_flag.is_stopped();
    }

    #[cfg(feature = "desktop-host")]
    pub(super) async fn commit_hook_blocked(
        &mut self,
        call: &StoredToolCall,
        risk: ToolRiskTier,
        message: &str,
        cancelled: bool,
    ) {
        self.outcome.cancelled |= cancelled;
        let hook_duration_ms = elapsed_ms(self.current_started);
        self.emit_update(
            call,
            risk,
            "failed",
            (message.to_owned(), message.to_owned()),
            hook_duration_ms,
        );
        let (intent_state, step, duration_ms) = if let Some(hit) = self.current_prefetched.take() {
            let status = if cancelled {
                bistre_protocol::RunStepStatus::Cancelled
            } else {
                bistre_protocol::RunStepStatus::Failed
            };
            let step = settle_step_id(
                hit.pre_dispatch.step_id,
                status,
                &BlockedStepOutput { blocked: message },
                hit.duration_ms,
            );
            (Some(ToolIntentState::Failed), step, hit.duration_ms)
        } else {
            (
                None,
                ToolStepSettlement::InsertFailed {
                    step_index: *self.run_step_seq,
                    tool_name: call.name.clone(),
                    risk_tier: risk,
                    idempotency_key: format!("{}:tool:{}", self.ctx.run_id, call.call_id),
                    input_json: call.arguments_json.clone(),
                    output_json: serialize_step_output(&BlockedStepOutput { blocked: message }),
                    duration_ms: hook_duration_ms,
                },
                hook_duration_ms,
            )
        };
        self.commit_failed(call, risk, intent_state, step, message, duration_ms)
            .await;
    }

    pub(super) async fn commit_success(
        &mut self,
        call: &StoredToolCall,
        parsed_args: Value,
        out: ToolExecutionOutput,
        spilled: String,
        committed_text: String,
    ) {
        let duration_ms = self.current_duration_ms;
        bistre_platform::diag_log::record(
            if out.ok { "info" } else { "warn" },
            "tool",
            &format!("name={} ok={} duration_ms={duration_ms}", call.name, out.ok),
        );
        if out.ok {
            self.outcome.any_succeeded = true;
            self.outcome.all_failed = false;
            self.outcome.waiting_for_user |=
                matches!(call.name.as_str(), "ask_user" | "exit_plan_mode");
        }
        let (step_status, intent_state) = if out.ok {
            (
                bistre_protocol::RunStepStatus::Completed,
                ToolIntentState::Completed,
            )
        } else {
            (
                bistre_protocol::RunStepStatus::Failed,
                ToolIntentState::Failed,
            )
        };
        let step = settle_step_id(
            self.current_pre_dispatch.take().and_then(|p| p.step_id),
            step_status,
            &SummaryStepOutput {
                summary: &out.summary,
                ok: out.ok,
            },
            duration_ms,
        );
        let events_tx = self.ctx.events_tx.clone();
        let thread_id = self.ctx.thread_id.to_owned();
        let run_id = self.ctx.run_id.to_owned();
        let call_owned = call.clone();
        let mut parent_id = self.outcome.last_node_id.clone();
        let check_steer = self.should_check_steer();
        let res = crate::off_worker::off_worker(self.ctx.storage, move |st| {
            crate::agent::prefix::emit_tool_done_sync_fold(
                st,
                &events_tx,
                &thread_id,
                &run_id,
                &call_owned,
                &parsed_args,
                &out,
                step_status.as_str(),
                spilled,
                duration_ms,
                &mut parent_id,
            );
            let next_id = finish_tool_post_dispatch(
                st,
                &events_tx,
                PostDispatchCommit {
                    thread_id: &thread_id,
                    run_id: &run_id,
                    parent_id: &parent_id,
                    call: &call_owned,
                    risk_tier: out.risk_tier,
                    intent_state: Some(intent_state),
                    step,
                    output_text: &committed_text,
                    is_error: !out.ok,
                    media_attachments: out.media_attachments,
                    diff_text: out.diff_text,
                    checkpoint_id: out.checkpoint_id,
                    duration_ms,
                },
            );
            let steered =
                check_steer && crate::turn_context::has_pending_steer_lane(st, &thread_id);
            Ok((next_id, steered))
        })
        .await;
        if let Some((next_id, steered)) = note_write("tool_post_dispatch_success", res) {
            self.outcome.last_node_id = next_id;
            self.outcome.steered |= steered;
        }
    }

    pub(super) async fn commit_error(
        &mut self,
        call: &StoredToolCall,
        tool_name: &str,
        risk: ToolRiskTier,
        err: &BistreError,
        approval_feedback: Option<&str>,
    ) {
        let duration_ms = self.current_duration_ms;
        let pre = self.current_pre_dispatch.take();
        let replay_safe = pre.as_ref().is_some_and(|p| p.replay_safe);
        let end_state = if self.outcome.cancelled && !replay_safe {
            ToolIntentState::Indeterminate
        } else {
            ToolIntentState::Failed
        };
        let err_detail = err.detail_code.as_deref().unwrap_or("");
        bistre_platform::diag_log::record(
            "warn",
            "tool",
            &format!(
                "name={} err={} detail={err_detail} duration_ms={duration_ms}",
                call.name,
                err.key.as_key()
            ),
        );
        let raw_err = if err.key == DiagnosticKey::McpRequestFailed {
            let server_name = self
                .ctx
                .catalog
                .mcp_dispatch
                .get(tool_name)
                .map_or("mcp", |(srv, _)| srv.name.as_str());
            format!(
                "Tool `{}` failed:\n{}",
                call.name,
                crate::mcp_era::wrap_mcp_result(server_name, tool_name, &err.to_string())
            )
        } else {
            format!("Tool `{}` failed: {err}", call.name)
        };
        let err_text = append_approval_feedback(raw_err, approval_feedback);
        let step = settle_step_id(
            pre.and_then(|p| p.step_id),
            bistre_protocol::RunStepStatus::Failed,
            &ErrorStepOutput {
                error: err.key.as_key(),
                detail: err.detail_code.as_deref(),
            },
            duration_ms,
        );
        self.emit_update(
            call,
            risk,
            "failed",
            (err_text.clone(), err_text.clone()),
            duration_ms,
        );
        self.commit_failed(call, risk, Some(end_state), step, &err_text, duration_ms)
            .await;
    }
}

#[cfg(feature = "desktop-host")]
#[derive(Serialize)]
struct BlockedStepOutput<'a> {
    blocked: &'a str,
}

#[cfg(feature = "desktop-host")]
#[derive(Serialize)]
struct SimpleErrorStepOutput<'a> {
    error: &'a str,
}

#[derive(Serialize)]
struct SummaryStepOutput<'a> {
    summary: &'a str,
    ok: bool,
}

#[derive(Serialize)]
struct ErrorStepOutput<'a> {
    error: &'a str,
    detail: Option<&'a str>,
}

fn serialize_step_output<T: Serialize>(payload: &T) -> String {
    match serde_json::to_string(payload) {
        Ok(encoded) => encoded,
        Err(err) => {
            tracing::warn!(%err, "failed to serialize tool step settlement payload");
            "{}".to_owned()
        }
    }
}

fn settle_step_id<T: Serialize>(
    step_id: Option<String>,
    status: bistre_protocol::RunStepStatus,
    output: &T,
    duration_ms: i64,
) -> ToolStepSettlement {
    step_id.map_or(ToolStepSettlement::Skip, |id| {
        ToolStepSettlement::UpdateExisting {
            step_id: id,
            status,
            output_json: serialize_step_output(output),
            duration_ms,
        }
    })
}

fn elapsed_ms(started: Option<Instant>) -> i64 {
    started.map_or(0, |s| i64::try_from(s.elapsed().as_millis()).unwrap_or(0))
}
