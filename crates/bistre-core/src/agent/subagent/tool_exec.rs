//! Subagent tool execution: approval broker routing for Tier-1/Tier-2 worker tools,
//! scheduler build-env propagation (`CARGO_BUILD_JOBS`, `CARGO_TARGET_DIR`), and workspace tool dispatch.

use std::ffi::OsStr;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, EngineEvent, RunStatus, ToolApprovalDecision,
    ToolRiskTier, lock_or_recover,
};
use bistre_storage::{AgentRunUpdate, StorageHandle};
use serde_json::Value;
use tokio::sync::{broadcast, oneshot};

use crate::agent::agent_approvals::{PendingApproval, wait_for_decision};
use crate::agent::agent_tools::{ActiveToolCatalog, ApprovalKey, ToolPermission, always_asks};
use crate::agent::shell_prefix_allowlist::{
    record_approval_grants, resolve_shell_approval_context,
};
use crate::agent::subagent::scheduler::BuildCommandEnv;
use crate::engine_runs::StreamServices;
use crate::events::{emit, emit_logged};
use crate::tools::ToolExecutionOutput;

fn set_subagent_status(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    child_run_id: &str,
    status: RunStatus,
) {
    match storage.update_agent_run(
        child_run_id.to_owned(),
        AgentRunUpdate {
            status: Some(status),
            ..AgentRunUpdate::default()
        },
    ) {
        Ok(run) => emit(events_tx, EngineEvent::RunStateChanged { run }),
        Err(err) => tracing::warn!(
            key = err.key.as_key(),
            sub_run_id = child_run_id,
            "failed to update subagent run status"
        ),
    }
}

/// Books one helper request's real cost in place of its reservation, including `thinking_text`
/// in fallback output token estimation (`A-038`).
pub(crate) fn settle_helper_reservation(
    services: &StreamServices,
    provider: &bistre_protocol::ProviderProfile,
    model: &str,
    helper_scope: &str,
    reservation: crate::wallet::SpendReservation,
    adv: &crate::provider_prefs::ProviderAdvancedPrefs,
    res: &crate::wire_stream::StreamOutcome,
    estimated_input: u64,
    step: u32,
) -> BistreResult<bistre_protocol::MoneyMicros> {
    let counted = [res.full_text.as_str(), res.thinking_text.as_str()]
        .into_iter()
        .chain(res.tool_calls.iter().map(|c| c.arguments_json.as_str()))
        .map(|t| crate::compaction::estimate_tokens_for_model(t, Some(model)))
        .fold(0_u64, u64::saturating_add);
    let (usage, _) = crate::wallet::billable_usage(&res.usage, estimated_input, counted);
    let rates = adv.resolve_rates(
        model,
        services
            .pricing
            .snapshot()
            .lookup(&crate::registry::CatalogScope::of(provider), model),
    );
    let cost = crate::providers::estimate_cost_micros(provider, rates, &usage)
        .unwrap_or(bistre_protocol::MoneyMicros::ZERO);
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
#[expect(
    clippy::too_many_arguments,
    reason = "Forwards stream parameters alongside combined parent/child cancel tokens and wall-clock budget."
)]
pub(crate) async fn stream_with_combined_cancel(
    services: &StreamServices,
    provider: &bistre_protocol::ProviderProfile,
    keys: &crate::credentials::KeyRing,
    model: &str,
    system_prompt: &str,
    history: &[bistre_protocol::NodeRecord],
    helper_gen: bistre_protocol::GenerationParams,
    options: &crate::providers::StreamRequestOptions<'_>,
    parent_cancel_flag: &Arc<AtomicBool>,
    combined_cancel: &Arc<AtomicBool>,
    child_stop: &Arc<AtomicBool>,
    child_stop_notify: &Arc<tokio::sync::Notify>,
    remaining: std::time::Duration,
) -> BistreResult<crate::wire_stream::StreamOutcome> {
    let parent_cancel = Arc::clone(parent_cancel_flag);
    let child_stop_c = Arc::clone(child_stop);
    let combined_c = Arc::clone(combined_cancel);
    let stop_notified = child_stop_notify.notified();
    tokio::pin!(stop_notified);

    let stream_fut = crate::providers::stream_completion_with_options(
        &services.http,
        provider,
        keys,
        model,
        system_prompt,
        history,
        helper_gen,
        Some(&services.data_dir),
        options,
        combined_cancel,
        |_| {},
        |_| {},
    );
    let parent_poll = async move {
        loop {
            if parent_cancel.load(Ordering::SeqCst) || child_stop_c.load(Ordering::SeqCst) {
                combined_c.store(true, Ordering::SeqCst);
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
    };
    tokio::select! {
        res = stream_fut => res,
        () = &mut stop_notified => {
            combined_cancel.store(true, Ordering::SeqCst);
            Err(BistreError::with_detail(DiagnosticKey::ProviderStreamInterrupted, "cancelled"))
        }
        () = parent_poll => Err(BistreError::with_detail(DiagnosticKey::ProviderStreamInterrupted, "cancelled")),
        () = tokio::time::sleep(remaining) => {
            combined_cancel.store(true, Ordering::SeqCst);
            Err(BistreError::with_detail(DiagnosticKey::RunStepLimitReached, "helper_deadline"))
        }
    }
}

/// Executes a single attenuated subagent tool call, routing Tier-1/Tier-2 calls through
/// the approval broker and propagating scheduler build env vars into `shell`.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable storage, services, catalog, run scope, tool call, build env, and cancel signals."
)]
pub(crate) async fn execute_subagent_tool_call(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    events_tx: &broadcast::Sender<EngineEvent>,
    tools: &ActiveToolCatalog,
    thread_id: &str,
    sub_run_id: Option<&str>,
    child_run_id: &str,
    index: usize,
    build_env: Option<&BuildCommandEnv>,
    call_id: &str,
    name: &str,
    raw_args: &str,
    combined_cancel: &Arc<AtomicBool>,
    child_stop: &Arc<AtomicBool>,
) -> BistreResult<ToolExecutionOutput> {
    if !tools
        .canonical_schemas
        .iter()
        .any(|s| s.get("name").and_then(Value::as_str) == Some(name))
    {
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolTierBlocked,
            "helper_tool_not_allowed",
        ));
    }
    let raw = Some(raw_args.trim())
        .filter(|s| !s.is_empty())
        .unwrap_or("{}");
    let args: Value = serde_json::from_str(raw)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "args_json"))?;
    let risk = crate::tools::classify_tool_risk(name, &args);
    if risk == ToolRiskTier::Tier3Blocked
        || (tools.read_only && risk != ToolRiskTier::Tier0ReadOnly)
    {
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolTierBlocked,
            "helper_tool_not_allowed",
        ));
    }
    let child_scope = sub_run_id.unwrap_or(child_run_id);
    if risk != ToolRiskTier::Tier0ReadOnly {
        approve_subagent_tool_call(
            storage,
            services,
            events_tx,
            tools,
            thread_id,
            child_scope,
            call_id,
            name,
            raw,
            &args,
            risk,
            combined_cancel,
            child_stop,
        )
        .await?;
    }
    if name == "shell" {
        return execute_subagent_shell(services, tools, build_env, &args).await;
    }
    let storage = Arc::clone(storage);
    let ledger = Arc::clone(&services.read_ledger);
    let roots = tools.workspace_roots.clone();
    let scope = format!("{thread_id}:helper{index}");
    let sub_rid = sub_run_id.map(str::to_owned);
    let data_dir = services.data_dir.clone();
    let name = name.to_owned();
    crate::off_worker::blocking(move || {
        crate::agent_context::run_workspace_file_tool(
            &crate::agent_context::WorkspaceToolRun {
                storage: &storage,
                read_ledger: &ledger,
                roots: &roots,
                thread_id: &scope,
                run_id: sub_rid.as_deref(),
                node_id: None,
                data_dir: Some(&data_dir),
            },
            &name,
            &args,
        )
    })
    .await
}

async fn execute_subagent_shell(
    services: &StreamServices,
    tools: &ActiveToolCatalog,
    build_env: Option<&BuildCommandEnv>,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let ws = tools
        .workspace_root
        .as_deref()
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::StorageNotFound, "no_workspace"))?;
    let cmd = args
        .get("command")
        .and_then(Value::as_str)
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InvalidInput, "missing_command"))?;
    let timeout_secs = args
        .get("timeout_secs")
        .and_then(Value::as_u64)
        .unwrap_or(60);
    let _build_permit = if crate::agent::subagent::AdaptiveScheduler::is_heavy_build_command(cmd) {
        Some(services.subagent_scheduler.acquire_build_permit().await)
    } else {
        None
    };
    let jobs_str = build_env.map(|b| b.cargo_build_jobs.to_string());
    let mut extra_env: Vec<(&str, &OsStr)> = Vec::new();
    if let (Some(env), Some(jobs)) = (build_env, jobs_str.as_deref()) {
        extra_env.push(("CARGO_BUILD_JOBS", OsStr::new(jobs)));
        extra_env.push(("CARGO_TARGET_DIR", env.cargo_target_dir.as_os_str()));
    }
    crate::tools::shell_progress::tool_shell_with_progress_and_env(
        ws,
        cmd,
        timeout_secs,
        None,
        &extra_env,
    )
    .await
}

/// Routes a non-Tier-0 subagent tool call through the approval broker, emitting
/// `ToolApprovalRequested` scoped to `child_run_id` when interactive approval is required.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable storage, services, catalog, run scope, tool call, and cancel signals."
)]
pub(crate) async fn approve_subagent_tool_call(
    storage: &StorageHandle,
    services: &StreamServices,
    events_tx: &broadcast::Sender<EngineEvent>,
    catalog: &ActiveToolCatalog,
    thread_id: &str,
    child_run_id: &str,
    call_id: &str,
    tool_name: &str,
    raw_args: &str,
    parsed_args: &Value,
    risk: ToolRiskTier,
    combined_cancel: &Arc<AtomicBool>,
    child_stop: &Arc<AtomicBool>,
) -> BistreResult<()> {
    let explicit_perm = catalog.permissions.get(tool_name).copied();
    if explicit_perm == Some(ToolPermission::Off)
        || (catalog.policy_unreadable && risk != ToolRiskTier::Tier0ReadOnly)
    {
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolTierBlocked,
            "helper_tool_policy_blocked",
        ));
    }
    let primary_ws = catalog.workspace_root.as_deref();
    let (chat_granted, denied_earlier) = {
        let memory = lock_or_recover(&services.thread_auto_approvals, "approval_memory");
        (
            memory.is_granted(thread_id, tool_name, parsed_args, primary_ws),
            memory.was_denied(child_run_id, tool_name, parsed_args),
        )
    };
    if denied_earlier {
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolTierBlocked,
            "helper_tool_denied_earlier",
        ));
    }
    let shell_ctx = resolve_shell_approval_context(
        storage,
        tool_name,
        risk,
        parsed_args,
        primary_ws,
        catalog.trust_preset,
        explicit_perm,
        always_asks(tool_name),
        chat_granted,
    );
    let permit = if shell_ctx.auto_approve {
        services.broker.issue(thread_id, tool_name, parsed_args)
    } else {
        let key = ApprovalKey {
            thread_id: thread_id.to_owned(),
            run_id: child_run_id.to_owned(),
            call_id: call_id.to_owned(),
        };
        let (tx, rx) = oneshot::channel();
        let request = EngineEvent::ToolApprovalRequested {
            thread_id: thread_id.to_owned(),
            run_id: child_run_id.to_owned(),
            call_id: call_id.to_owned(),
            tool_name: tool_name.to_owned(),
            arguments_json: raw_args.to_owned(),
            risk_tier: risk,
            allowlist_prefix: shell_ctx.eligible_allowlist_prefix.clone(),
        };
        lock_or_recover(&services.pending_approvals, "pending_approvals").insert(
            key.clone(),
            PendingApproval {
                reply: tx,
                request: request.clone(),
            },
        );
        set_subagent_status(storage, events_tx, child_run_id, RunStatus::WaitingApproval);
        emit_logged(storage, events_tx, Some(thread_id.to_owned()), request);
        let (response, cancelled_while_waiting) =
            wait_for_decision(rx, combined_cancel, &services.wake).await;
        lock_or_recover(&services.pending_approvals, "pending_approvals").remove(&key);
        if !cancelled_while_waiting && !child_stop.load(Ordering::SeqCst) {
            set_subagent_status(storage, events_tx, child_run_id, RunStatus::Running);
        }
        match response.decision {
            ToolApprovalDecision::ApproveOnce | ToolApprovalDecision::ApproveForThread => {
                record_approval_grants(
                    storage,
                    &services.thread_auto_approvals,
                    thread_id,
                    tool_name,
                    parsed_args,
                    risk,
                    primary_ws,
                    shell_ctx.eligible_allowlist_prefix.as_deref(),
                    &response,
                );
                services.broker.issue(thread_id, tool_name, parsed_args)
            }
            ToolApprovalDecision::Deny | ToolApprovalDecision::Stop => {
                if response.decision == ToolApprovalDecision::Stop {
                    child_stop.store(true, Ordering::SeqCst);
                } else if !cancelled_while_waiting {
                    lock_or_recover(&services.thread_auto_approvals, "approval_memory").deny(
                        child_run_id,
                        tool_name,
                        parsed_args,
                    );
                }
                return Err(BistreError::with_detail(
                    DiagnosticKey::ToolTierBlocked,
                    "helper_tool_denied",
                ));
            }
        }
    };
    services
        .broker
        .claim(&permit, thread_id, tool_name, parsed_args)
}
