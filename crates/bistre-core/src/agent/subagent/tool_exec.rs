//! Subagent tool execution: approval broker routing for Tier-1/Tier-2 worker tools,
//! scheduler build-env propagation (`CARGO_BUILD_JOBS`, `CARGO_TARGET_DIR`), and workspace tool dispatch.

use std::ffi::OsStr;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::Duration;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, EngineEvent, GenerationParams, MoneyMicros,
    NodeRecord, RunStatus, ToolApprovalDecision, ToolRiskTier, lock_or_recover,
};
use bistre_storage::AgentRunUpdate;
use serde_json::Value;
use tokio::sync::oneshot;

use crate::agent::agent_approvals::{PendingApproval, wait_for_decision};
use crate::agent::agent_tools::{ApprovalKey, ToolPermission, always_asks};
use crate::agent::shell_prefix_allowlist::{
    record_approval_grants, resolve_shell_approval_context,
};
use crate::agent::subagent::runner::{ChildStopScope, Helper, cancelled};
use crate::agent::subagent::runtime::update_and_emit_run;
use crate::events::emit_logged;
use crate::replay_policy::StoredToolCall;
use crate::tools::ToolExecutionOutput;

fn blocked(detail: &'static str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::ToolTierBlocked, detail)
}

/// Books one helper request's real cost in place of its reservation, including `thinking_text`
/// in fallback output token estimation (`A-038`).
pub(crate) fn settle_helper_reservation(
    helper: &Helper<'_>,
    reservation: crate::wallet::SpendReservation,
    adv: &crate::provider_prefs::ProviderAdvancedPrefs,
    res: &crate::wire_stream::StreamOutcome,
    scope_est_step: (&str, u64, u32),
) -> BistreResult<MoneyMicros> {
    let (helper_scope, estimated_input, step) = scope_est_step;
    let (provider, model) = (helper.ctx.provider, helper.ctx.model);
    let counted = [res.full_text.as_str(), res.thinking_text.as_str()]
        .into_iter()
        .chain(res.tool_calls.iter().map(|c| c.arguments_json.as_str()))
        .map(|t| crate::compaction::estimate_tokens_for_model(t, Some(model)))
        .fold(0_u64, u64::saturating_add);
    let (usage, _) = crate::wallet::billable_usage(&res.usage, estimated_input, counted);
    let catalog_rates = helper
        .services
        .pricing
        .snapshot()
        .lookup(&crate::registry::CatalogScope::of(provider), model);
    let cost = crate::providers::estimate_cost_micros(
        provider,
        adv.resolve_rates(model, catalog_rates),
        &usage,
    )
    .unwrap_or(MoneyMicros::ZERO);
    let status = if res.cancelled {
        "cancelled"
    } else {
        "settled"
    };
    reservation.settle_for_request(
        Some(format!("{helper_scope}:step:{step}")),
        cost,
        usage.input_tokens,
        usage.output_tokens,
        status.to_owned(),
    )?;
    Ok(cost)
}

/// Streams one helper completion with combined parent cancel, per-child stop notify, and deadline.
pub(crate) async fn stream_with_combined_cancel(
    helper: &Helper<'_>,
    history: &[NodeRecord],
    helper_gen: GenerationParams,
    options: &crate::providers::StreamRequestOptions<'_>,
    stop_scope: &ChildStopScope<'_>,
    remaining: Duration,
) -> BistreResult<crate::wire_stream::StreamOutcome> {
    let (parent_c, child_c, combined_c) = (
        Arc::clone(helper.ctx.cancel_flag),
        Arc::clone(stop_scope.stop),
        Arc::clone(&stop_scope.combined),
    );
    let stop_notified = stop_scope.notify.notified();
    tokio::pin!(stop_notified);
    let stream_fut = crate::providers::stream_completion_with_options(
        &helper.services.http,
        helper.ctx.provider,
        helper.ctx.keys,
        helper.ctx.model,
        &helper.cfg.system_prompt,
        history,
        helper_gen,
        Some(&helper.services.data_dir),
        options,
        &stop_scope.combined,
        |_| {},
        |_| {},
    );
    let poll = async move {
        while !parent_c.load(Ordering::SeqCst) && !child_c.load(Ordering::SeqCst) {
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        combined_c.store(true, Ordering::SeqCst);
    };
    tokio::select! {
        res = stream_fut => res,
        () = &mut stop_notified => { stop_scope.combined.store(true, Ordering::SeqCst); Err(cancelled()) }
        () = poll => Err(cancelled()),
        () = tokio::time::sleep(remaining) => {
            stop_scope.combined.store(true, Ordering::SeqCst);
            Err(BistreError::with_detail(DiagnosticKey::RunStepLimitReached, "helper_deadline"))
        }
    }
}

/// Executes a single attenuated subagent tool call, routing Tier-1/Tier-2 calls through
/// the approval broker and propagating scheduler build env vars into `shell`.
pub(crate) async fn execute_subagent_tool_call(
    helper: &Helper<'_>,
    call: &StoredToolCall,
    stop_scope: &ChildStopScope<'_>,
) -> BistreResult<ToolExecutionOutput> {
    let name = call.name.as_str();
    let allowed = helper
        .tools
        .canonical_schemas
        .iter()
        .any(|s| s.get("name").and_then(Value::as_str) == Some(name));
    let raw = Some(call.arguments_json.trim())
        .filter(|s| !s.is_empty())
        .unwrap_or("{}");
    let args: Value = serde_json::from_str(raw)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "args_json"))?;
    let risk = crate::tools::classify_tool_risk(name, &args);
    if !allowed
        || risk == ToolRiskTier::Tier3Blocked
        || (helper.tools.read_only && risk != ToolRiskTier::Tier0ReadOnly)
    {
        return Err(blocked("helper_tool_not_allowed"));
    }
    if risk != ToolRiskTier::Tier0ReadOnly {
        approve_subagent_tool_call(helper, call, raw, &args, risk, stop_scope).await?;
    }
    if name == "shell" {
        return execute_subagent_shell(helper, &args).await;
    }
    let (storage, ledger, roots, data_dir) = (
        Arc::clone(helper.storage),
        Arc::clone(&helper.services.read_ledger),
        helper.tools.workspace_roots.clone(),
        helper.services.data_dir.clone(),
    );
    let (scope, sub_rid, owned_name) = (
        format!("{}:helper{}", helper.thread_id, helper.index),
        helper.sub_run_id.map(str::to_owned),
        name.to_owned(),
    );
    crate::off_worker::blocking(move || {
        let run = crate::agent_context::WorkspaceToolRun {
            storage: &storage,
            read_ledger: &ledger,
            roots: &roots,
            thread_id: &scope,
            run_id: sub_rid.as_deref(),
            node_id: None,
            data_dir: Some(&data_dir),
        };
        crate::agent_context::run_workspace_file_tool(&run, &owned_name, &args)
    })
    .await
}

async fn execute_subagent_shell(
    helper: &Helper<'_>,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let ws =
        helper.tools.workspace_root.as_deref().ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::StorageNotFound, "no_workspace")
        })?;
    let cmd = args
        .get("command")
        .and_then(Value::as_str)
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InvalidInput, "missing_command"))?;
    let timeout = args
        .get("timeout_secs")
        .and_then(Value::as_u64)
        .unwrap_or(60);
    let _permit = if crate::agent::subagent::AdaptiveScheduler::is_heavy_build_command(cmd) {
        Some(
            helper
                .services
                .subagent_scheduler
                .acquire_build_permit()
                .await,
        )
    } else {
        None
    };
    let jobs_str = helper
        .cfg
        .build_env
        .as_ref()
        .map(|b| b.cargo_build_jobs.to_string());
    let mut env_pairs: Vec<(&str, &OsStr)> = Vec::new();
    if let (Some(env), Some(jobs)) = (helper.cfg.build_env.as_ref(), jobs_str.as_deref()) {
        env_pairs.push(("CARGO_BUILD_JOBS", OsStr::new(jobs)));
        env_pairs.push(("CARGO_TARGET_DIR", env.cargo_target_dir.as_os_str()));
    }
    crate::tools::shell_progress::tool_shell_with_progress_and_env(
        ws, cmd, timeout, None, &env_pairs,
    )
    .await
}

fn set_subagent_status(helper: &Helper<'_>, child_id: &str, status: RunStatus) {
    let patch = AgentRunUpdate {
        status: Some(status),
        ..AgentRunUpdate::default()
    };
    update_and_emit_run(
        helper.storage,
        helper.events_tx,
        child_id,
        patch,
        "subagent_status",
    );
}

async fn request_interactive_subagent_permit(
    helper: &Helper<'_>,
    call: &StoredToolCall,
    raw_args: &str,
    parsed_args: &Value,
    risk_and_prefix: (ToolRiskTier, Option<&str>),
    stop_scope: &ChildStopScope<'_>,
) -> BistreResult<crate::agent::approval::ToolExecutionPermit> {
    let (risk, allowlist_prefix) = risk_and_prefix;
    let child_id = helper.sub_run_id.unwrap_or(&helper.child_run_id);
    let key = ApprovalKey {
        thread_id: helper.thread_id.to_owned(),
        run_id: child_id.to_owned(),
        call_id: call.call_id.clone(),
    };
    let (tx, rx) = oneshot::channel();
    let request = EngineEvent::ToolApprovalRequested {
        thread_id: helper.thread_id.to_owned(),
        run_id: child_id.to_owned(),
        call_id: call.call_id.clone(),
        tool_name: call.name.clone(),
        arguments_json: raw_args.to_owned(),
        risk_tier: risk,
        allowlist_prefix: allowlist_prefix.map(str::to_owned),
    };
    lock_or_recover(&helper.services.pending_approvals, "pending_approvals").insert(
        key.clone(),
        PendingApproval {
            reply: tx,
            request: request.clone(),
        },
    );
    set_subagent_status(helper, child_id, RunStatus::WaitingApproval);
    emit_logged(
        helper.storage,
        helper.events_tx,
        Some(helper.thread_id.to_owned()),
        request,
    );
    let (response, cancelled_waiting) =
        wait_for_decision(rx, &stop_scope.combined, &helper.services.wake).await;
    lock_or_recover(&helper.services.pending_approvals, "pending_approvals").remove(&key);
    if !cancelled_waiting && !stop_scope.stop.load(Ordering::SeqCst) {
        set_subagent_status(helper, child_id, RunStatus::Running);
    }
    match response.decision {
        ToolApprovalDecision::ApproveOnce | ToolApprovalDecision::ApproveForThread => {
            record_approval_grants(
                helper.storage,
                &helper.services.thread_auto_approvals,
                helper.thread_id,
                &call.name,
                parsed_args,
                risk,
                helper.tools.workspace_root.as_deref(),
                allowlist_prefix,
                &response,
            );
            Ok(helper
                .services
                .broker
                .issue(helper.thread_id, &call.name, parsed_args))
        }
        ToolApprovalDecision::Deny | ToolApprovalDecision::Stop => {
            if response.decision == ToolApprovalDecision::Stop {
                stop_scope.stop.store(true, Ordering::SeqCst);
            } else if !cancelled_waiting {
                lock_or_recover(&helper.services.thread_auto_approvals, "approval_memory").deny(
                    child_id,
                    &call.name,
                    parsed_args,
                );
            }
            Err(blocked("helper_tool_denied"))
        }
    }
}

async fn approve_subagent_tool_call(
    helper: &Helper<'_>,
    call: &StoredToolCall,
    raw_args: &str,
    parsed_args: &Value,
    risk: ToolRiskTier,
    stop_scope: &ChildStopScope<'_>,
) -> BistreResult<()> {
    let (tool_name, child_id) = (
        call.name.as_str(),
        helper.sub_run_id.unwrap_or(&helper.child_run_id),
    );
    let explicit_perm = helper.tools.permissions.get(tool_name).copied();
    if explicit_perm == Some(ToolPermission::Off)
        || (helper.tools.policy_unreadable && risk != ToolRiskTier::Tier0ReadOnly)
    {
        return Err(blocked("helper_tool_policy_blocked"));
    }
    let primary_ws = helper.tools.workspace_root.as_deref();
    let (chat_granted, denied_earlier) = {
        let mem = lock_or_recover(&helper.services.thread_auto_approvals, "approval_memory");
        (
            mem.is_granted(helper.thread_id, tool_name, parsed_args, primary_ws),
            mem.was_denied(child_id, tool_name, parsed_args),
        )
    };
    if denied_earlier {
        return Err(blocked("helper_tool_denied_earlier"));
    }
    let shell_ctx = resolve_shell_approval_context(
        helper.storage,
        tool_name,
        risk,
        parsed_args,
        primary_ws,
        helper.tools.trust_preset,
        explicit_perm,
        always_asks(tool_name),
        chat_granted,
    );
    let permit = if shell_ctx.auto_approve {
        helper
            .services
            .broker
            .issue(helper.thread_id, tool_name, parsed_args)
    } else {
        request_interactive_subagent_permit(
            helper,
            call,
            raw_args,
            parsed_args,
            (risk, shell_ctx.eligible_allowlist_prefix.as_deref()),
            stop_scope,
        )
        .await?
    };
    helper
        .services
        .broker
        .claim(&permit, helper.thread_id, tool_name, parsed_args)
}
