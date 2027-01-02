//! Fail-closed tool capability verification, interactive approval wait, monotonic capability
//! reissue, and single-use broker permit claiming.

use crate::providers::AtomicStopSignal;
use std::path::Path;
use std::sync::Arc;

use bistre_protocol::{
    CapabilityToken, DiagnosticKey, EngineEvent, ToolApprovalDecision, ToolRiskTier,
    lock_or_recover,
};
use serde_json::Value;
use tokio::sync::broadcast;

use crate::agent::UnattendedApproval;
use crate::agent::shell_prefix_allowlist::{
    ShellApprovalContext, format_rejection_with_feedback, register_pending_approval,
    res_shell_approval_ctx_off_wrk, save_shell_pfx_allow_off_worker,
};
use crate::agent_approvals::{ApprovalKey, PendingApprovalMap};
use crate::agent_tools::{always_asks, wait_for_decision};
use crate::approval::ToolExecutionPermit;
use crate::engine::run_machine::RunEvent;
use crate::engine::run_machine::interpreter::LiveRunStepper;
use crate::events::{emit, emit_logged};
use crate::replay_policy::StoredToolCall;

use super::BatchContext;

/// Ensures a pending approval map entry is removed and the parent run's approval wait state is
/// resolved through `AgentRunMachine` even if `wait_for_decision` is dropped by cancellation or
/// `SUBAGENT_TIMEOUT`.
struct PendingApprovalGuard<'a, 'b> {
    pending: &'a PendingApprovalMap,
    events_tx: &'a broadcast::Sender<crate::BroadcastEvent>,
    power: &'a bistre_platform::power::PowerCoordinator,
    run_stepper: Option<&'a LiveRunStepper<'b>>,
    approval_stop_flag: &'a Arc<AtomicStopSignal>,
    key: Option<ApprovalKey>,
    entered_waiting: bool,
}

impl PendingApprovalGuard<'_, '_> {
    fn cleanup(&mut self, cancelled: bool) {
        if let Some(key) = self.key.take() {
            lock_or_recover(self.pending, "pending_approvals").remove(&key);
        }
        if self.entered_waiting {
            self.entered_waiting = false;
            if let Some(stepper) = self.run_stepper {
                stepper.step_event(RunEvent::ToolApprovalResolved { cancelled });
            }
            let status = self.power.status();
            emit(self.events_tx, EngineEvent::PowerStatusChanged { status });
        }
    }

    fn resolve(mut self, cancelled: bool) {
        self.cleanup(cancelled);
    }
}

impl Drop for PendingApprovalGuard<'_, '_> {
    fn drop(&mut self) {
        let cancelled = self.approval_stop_flag.is_stopped();
        self.cleanup(cancelled);
    }
}

/// Result of running the fail-closed authorization gate for one tool call.
pub(super) enum ToolAuthOutcome<'a> {
    Authorized {
        tool_name: &'a str,
        approval_feedback: Option<String>,
        refreshed_token: Option<Box<CapabilityToken>>,
        cancelled: bool,
    },
    Rejected {
        message: String,
        cancelled: bool,
    },
}

struct InteractiveApprovalGrant {
    permit: ToolExecutionPermit,
    feedback: Option<String>,
    refreshed_token: Option<Box<CapabilityToken>>,
    cancelled: bool,
}

struct ApprovalTarget<'a> {
    call: &'a StoredToolCall,
    tool_name: &'a str,
    parsed_args: &'a Value,
    risk: ToolRiskTier,
    primary_ws: Option<&'a Path>,
    shell_ctx: &'a ShellApprovalContext,
}

/// Runs the shared policy, trust-preset, `ToolApprovalBroker`, and interactive approval gate for
/// a single tool call.
pub(super) async fn authorize_tool_call<'a>(
    ctx: &BatchContext<'a, '_>,
    call: &'a StoredToolCall,
    parsed_args: &Value,
    risk: ToolRiskTier,
    skip_approval_for_prefetch: bool,
) -> ToolAuthOutcome<'a> {
    let (tool_name, explicit_perm) =
        crate::mcp::agent_dispatch::effective_policy_tool(ctx.catalog, &call.name, parsed_args);
    let verified = match ctx.services.broker.verify_tool_capability(
        ctx.catalog,
        ctx.thread_id,
        ctx.run_id,
        tool_name,
        risk,
        parsed_args,
        ctx.services.now_unix_ms(),
    ) {
        Ok(v) => v,
        Err(err) => return reject_capability_error(ctx.catalog.read_only, risk, &err.to_string()),
    };

    let primary_ws = verified
        .claims()
        .workspace_roots
        .first()
        .map(std::path::PathBuf::as_path);
    let trust_preset = verified.claims().trust_preset;
    let (chat_granted, denied_earlier) = {
        let memory = lock_or_recover(&ctx.services.thread_auto_approvals, "approval_memory");
        (
            memory.is_granted(ctx.thread_id, tool_name, parsed_args, primary_ws),
            memory.was_denied(ctx.run_id, tool_name, parsed_args),
        )
    };
    if denied_earlier {
        return ToolAuthOutcome::Rejected {
            message: "Tool call already denied by user earlier in this run.".to_owned(),
            cancelled: false,
        };
    }

    let shell_ctx = res_shell_approval_ctx_off_wrk(
        ctx.storage,
        tool_name,
        risk,
        &call.arguments_json,
        primary_ws,
        trust_preset,
        explicit_perm,
        always_asks(tool_name, parsed_args),
        chat_granted,
    )
    .await;
    let unattended = (!shell_ctx.auto_approve).then(|| ctx.run_policy.decide(tool_name));
    if unattended == Some(UnattendedApproval::Skip) {
        return ToolAuthOutcome::Rejected {
            message: "Not run: this scheduled run skips actions that need approval.".to_owned(),
            cancelled: false,
        };
    }
    if skip_approval_for_prefetch {
        return ToolAuthOutcome::Authorized {
            tool_name,
            approval_feedback: None,
            refreshed_token: None,
            cancelled: false,
        };
    }

    let grant = if shell_ctx.auto_approve || unattended == Some(UnattendedApproval::RunInSandbox) {
        InteractiveApprovalGrant {
            permit: ctx
                .services
                .broker
                .issue(ctx.thread_id, tool_name, parsed_args),
            feedback: None,
            refreshed_token: None,
            cancelled: false,
        }
    } else {
        let target = ApprovalTarget {
            call,
            tool_name,
            parsed_args,
            risk,
            primary_ws,
            shell_ctx: &shell_ctx,
        };
        match request_interactive_approval(ctx, &target).await {
            Ok(g) => g,
            Err(rejected) => return rejected,
        }
    };

    if let Err(err) =
        ctx.services
            .broker
            .claim(&grant.permit, ctx.thread_id, tool_name, parsed_args)
    {
        return ToolAuthOutcome::Rejected {
            message: format!("Approval permit rejected: {err}"),
            cancelled: grant.cancelled,
        };
    }

    ToolAuthOutcome::Authorized {
        tool_name,
        approval_feedback: grant.feedback,
        refreshed_token: grant.refreshed_token,
        cancelled: grant.cancelled,
    }
}

fn reject_capability_error(
    read_only: bool,
    risk: ToolRiskTier,
    err: &str,
) -> ToolAuthOutcome<'static> {
    let message = if read_only && risk != ToolRiskTier::Tier0ReadOnly {
        "Refused: this chat is in read-only Plan mode, so only tools that read may run.".to_owned()
    } else {
        format!("Tool execution blocked by security policy (capability sandbox): {err}")
    };
    ToolAuthOutcome::Rejected {
        message,
        cancelled: false,
    }
}

async fn request_interactive_approval(
    ctx: &BatchContext<'_, '_>,
    target: &ApprovalTarget<'_>,
) -> Result<InteractiveApprovalGrant, ToolAuthOutcome<'static>> {
    let (key, rx, request) = register_pending_approval(
        &ctx.services.pending_approvals,
        (ctx.thread_id, ctx.run_id, &target.call.call_id),
        (
            target.tool_name,
            &target.call.arguments_json,
            target.risk,
            target.shell_ctx.eligible_allowlist_prefix.clone(),
        ),
    );
    let mut pending_guard = PendingApprovalGuard {
        pending: &ctx.services.pending_approvals,
        events_tx: ctx.events_tx,
        power: &ctx.services.power,
        run_stepper: ctx.helper.run_stepper,
        approval_stop_flag: ctx.helper.approval_stop_flag,
        key: Some(key),
        entered_waiting: false,
    };
    if let Some(stepper) = ctx.helper.run_stepper {
        stepper.step_event(RunEvent::ToolApprovalRequested);
    }
    pending_guard.entered_waiting = true;
    emit_logged(
        ctx.storage,
        ctx.events_tx,
        Some(ctx.thread_id.to_owned()),
        request,
    );

    let (response, cancelled_while_waiting) = {
        let _paused = ctx.services.power.pause_for_user();
        let status = ctx.services.power.status();
        emit(ctx.events_tx, EngineEvent::PowerStatusChanged { status });
        wait_for_decision(rx, ctx.cancel_flag, &ctx.services.wake).await
    };
    let resolved_cancelled = response.decision == ToolApprovalDecision::Stop
        || ctx.helper.approval_stop_flag.is_stopped();
    pending_guard.resolve(resolved_cancelled);

    match response.decision {
        ToolApprovalDecision::ApproveOnce | ToolApprovalDecision::ApproveForThread => {
            if response.save_allowlist {
                save_shell_pfx_allow_off_worker(
                    ctx.storage,
                    target.primary_ws,
                    target.shell_ctx.eligible_allowlist_prefix.as_deref(),
                )
                .await;
            }
            if response.decision == ToolApprovalDecision::ApproveForThread
                && target.tool_name != "computer_use"
                && !lock_or_recover(&ctx.services.thread_auto_approvals, "approval_memory").grant(
                    ctx.thread_id,
                    target.tool_name,
                    target.parsed_args,
                    target.risk,
                    target.primary_ws,
                )
            {
                tracing::warn!(
                    key = ?DiagnosticKey::ToolApprovalRequired,
                    detail = "approval_memory_full",
                    "chat grant not remembered; the next identical call asks again"
                );
            }
            let refreshed =
                reissue_approved_token(ctx, target.call, cancelled_while_waiting).await?;
            Ok(InteractiveApprovalGrant {
                permit: ctx.services.broker.issue(
                    ctx.thread_id,
                    target.tool_name,
                    target.parsed_args,
                ),
                feedback: response.feedback,
                refreshed_token: Some(refreshed),
                cancelled: cancelled_while_waiting,
            })
        }
        ToolApprovalDecision::Deny | ToolApprovalDecision::Stop => Err(handle_approval_rejection(
            ctx,
            target,
            response.decision,
            response.feedback.as_deref(),
            cancelled_while_waiting,
        )),
    }
}

/// Monotonically reissues the turn capability token after an interactive approval so fresh
/// grants take effect without widening child claims or calling turn minting directly.
async fn reissue_approved_token(
    ctx: &BatchContext<'_, '_>,
    call: &StoredToolCall,
    cancelled: bool,
) -> Result<Box<CapabilityToken>, ToolAuthOutcome<'static>> {
    let fail = |detail: String| ToolAuthOutcome::Rejected {
        message: format!("Approved capability reissue failed: {detail}"),
        cancelled,
    };
    let Some(existing_token) = ctx.catalog.capability_token.clone() else {
        return Err(fail("missing token.".to_owned()));
    };
    let thread_id = ctx.thread_id.to_owned();
    let run_id = ctx.run_id.to_owned();
    let call_id = call.call_id.clone();
    let sandbox = ctx.run_policy.sandbox.clone();
    let broker = ctx.services.broker.clone();
    let now_ms = ctx.services.now_unix_ms();
    let refreshed = crate::off_worker::off_worker(ctx.storage, move |st| {
        let mode = crate::turn_context::load_thread_mode(st, &thread_id)?;
        let mut fresh_catalog =
            crate::turn_context::resolve_turn_tool_catalog_strict(st, &thread_id, mode)?;
        if let Some(root) = sandbox {
            fresh_catalog.workspace_root = Some(root.clone());
            fresh_catalog.workspace_roots = vec![root];
        }
        broker.reissue_approved_capability(
            st,
            &fresh_catalog,
            &existing_token,
            &thread_id,
            &run_id,
            format!("{run_id}:approved:{call_id}"),
            now_ms,
        )
    })
    .await
    .map_err(|err| fail(err.to_string()))?;
    Ok(Box::new(refreshed))
}

fn handle_approval_rejection(
    ctx: &BatchContext<'_, '_>,
    target: &ApprovalTarget<'_>,
    decision: ToolApprovalDecision,
    feedback: Option<&str>,
    mut cancelled: bool,
) -> ToolAuthOutcome<'static> {
    let is_stop = decision == ToolApprovalDecision::Stop;
    let base = if is_stop {
        crate::providers::trigger_cancel(ctx.cancel_flag);
        crate::providers::trigger_cancel(ctx.helper.approval_stop_flag);
        cancelled = true;
        "Run stopped by user at this tool call."
    } else if cancelled {
        "Cancelled by user while awaiting approval."
    } else {
        lock_or_recover(&ctx.services.thread_auto_approvals, "approval_memory").deny(
            ctx.run_id,
            target.tool_name,
            target.parsed_args,
        );
        "Tool execution denied by user."
    };
    let message = format_rejection_with_feedback(base, feedback, !cancelled || is_stop);
    ToolAuthOutcome::Rejected { message, cancelled }
}
