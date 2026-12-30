//! Async tool dispatch with capability verification, replay recording, and
//! Tokio blocking-pool offload for synchronous SQLite and filesystem handlers.

mod handlers;
#[cfg(all(test, feature = "desktop-host"))]
mod tests;

use std::sync::Arc;

use bistre_protocol::{BistreResult, ToolRiskTier};
use bistre_storage::StorageHandle;
use serde_json::Value;
use tokio::sync::broadcast;

use super::ActiveToolCatalog;
use crate::engine_runs::StreamServices;
use crate::mcp::mcp_cancel::CancellationToken;
use crate::replay_policy::StoredToolCall;
use crate::tools::ToolExecutionOutput;

/// [`dispatch_single_tool`]; a `shell` call also streams its output to the timeline while it
/// runs, through a bounded channel the forwarder drains until the command ends. On Android,
/// `shell` routes through the opt-in Termux bridge (`HostActionBroker::execute_termux_shell`)
/// when `settings.termux_bridge_enabled` is true, failing closed otherwise.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit run context for the one tool-dispatch entry point."
)]
pub(crate) async fn dispatch_with_progress(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    catalog: &ActiveToolCatalog,
    helper: &crate::agent::spawn_subagent::HelperContext<'_, '_>,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    thread_id: &str,
    run_id: &str,
    node_id: Option<&str>,
    call: &StoredToolCall,
    risk: ToolRiskTier,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let (policy_tool, _) =
        crate::mcp::agent_dispatch::effective_policy_tool(catalog, &call.name, args);
    let verified = services.broker.verify_tool_capability(
        catalog,
        thread_id,
        run_id,
        policy_tool,
        risk,
        args,
        services.now_unix_ms(),
    )?;
    #[cfg(any(test, feature = "replay-harness"))]
    let result = if let Some(transport) = &services.tool_transport {
        transport
            .execute_tool(call, args, risk, helper.cancel_flag)
            .await
    } else {
        dispatch_progress_local(
            storage, services, catalog, helper, events_tx, thread_id, run_id, node_id, call, risk,
            args, verified,
        )
        .await
    };
    #[cfg(not(any(test, feature = "replay-harness")))]
    let result = dispatch_progress_local(
        storage, services, catalog, helper, events_tx, thread_id, run_id, node_id, call, risk,
        args, verified,
    )
    .await;
    #[cfg(any(test, feature = "replay-harness"))]
    record_tool_replay_if_enabled(
        storage,
        services,
        helper.cancel_flag,
        call,
        args,
        risk,
        &result,
    )
    .await;
    result
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit run context forwarded from dispatch_with_progress."
)]
async fn dispatch_progress_local(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    catalog: &ActiveToolCatalog,
    helper: &crate::agent::spawn_subagent::HelperContext<'_, '_>,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    thread_id: &str,
    run_id: &str,
    node_id: Option<&str>,
    call: &StoredToolCall,
    risk: ToolRiskTier,
    args: &Value,
    verified: bistre_protocol::VerifiedCapability<'_>,
) -> BistreResult<ToolExecutionOutput> {
    match call.name.as_str() {
        "computer_use" => {
            services
                .host_actions
                .execute(events_tx, helper.cancel_flag, thread_id, run_id, args)
                .await
        }
        "spawn_subagent" => {
            Box::pin(crate::agent::spawn_subagent::dispatch_spawn_subagent(
                storage, services, catalog, helper, events_tx, thread_id, run_id, args,
            ))
            .await
        }
        "todo" => {
            let (tid, nid, args) = (
                thread_id.to_owned(),
                node_id.map(str::to_owned),
                args.clone(),
            );
            crate::off_worker::off_worker(storage, move |s| {
                crate::tools::todo_tools::execute_todo_tool(s, &tid, nid.as_deref(), &args)
            })
            .await
        }
        #[cfg(feature = "desktop-host")]
        "task_control" => {
            crate::reactive_wakeup::dispatch_task_control(&services.bg_tasks, thread_id, args).await
        }
        crate::goal::GOAL_COMPLETE => {
            handlers::dispatch_goal_complete_with_event(storage, events_tx, thread_id, args).await
        }
        "shell" => {
            crate::agent::shell_launch::dispatch_shell_tool(
                storage, services, helper, events_tx, thread_id, run_id, call, risk, verified,
            )
            .await
        }
        _ => {
            let (cancel, _guard) = CancellationToken::from_cancel_flag(helper.cancel_flag);
            dispatch_verified_single_tool(
                storage, services, catalog, verified, thread_id, run_id, node_id, &call.name, args,
                None, &cancel,
            )
            .await
        }
    }
}

#[cfg(any(test, feature = "replay-harness"))]
async fn record_tool_replay_if_enabled(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    cancel_flag: &crate::AtomicStopSignal,
    call: &StoredToolCall,
    args: &Value,
    risk: ToolRiskTier,
    result: &BistreResult<ToolExecutionOutput>,
) {
    let Some(rec) = &services.replay_recorder else {
        return;
    };
    let private_requests = crate::off_worker::off_worker(storage, |s| {
        Ok(crate::privacy_policy::load_private_requests_fail_closed(s))
    })
    .await
    .unwrap_or_else(|err| {
        crate::events::warn_err(
            &err,
            "privacy policy worker join failed; enforcing private_requests fail-closed",
        );
        true
    });
    let cancelled = cancel_flag.is_stopped();
    crate::run_machine::wire_replay::record_tool_outcome(
        rec,
        call,
        args,
        risk,
        result,
        cancelled,
        private_requests,
    );
}

#[cfg(any(test, feature = "desktop-host"))]
fn verify_single_tool_capability<'a>(
    services: &StreamServices,
    catalog: &'a ActiveToolCatalog,
    thread_id: &str,
    run_id: &str,
    tool_name: &str,
    args: &Value,
) -> BistreResult<bistre_protocol::VerifiedCapability<'a>> {
    let (policy_tool, _) =
        crate::mcp::agent_dispatch::effective_policy_tool(catalog, tool_name, args);
    let risk = if tool_name == "mcp_schema" {
        ToolRiskTier::Tier0ReadOnly
    } else {
        crate::tools::classify_tool_risk(tool_name, args)
    };
    services.broker.verify_tool_capability(
        catalog,
        thread_id,
        run_id,
        policy_tool,
        risk,
        args,
        services.now_unix_ms(),
    )
}

#[cfg(any(test, feature = "desktop-host"))]
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit run context plus the optional shell progress channel (P21)."
)]
#[inline(never)]
pub(crate) async fn dispatch_single_tool(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    catalog: &ActiveToolCatalog,
    thread_id: &str,
    run_id: &str,
    node_id: Option<&str>,
    tool_name: &str,
    args: &Value,
    progress: Option<tokio::sync::mpsc::Sender<Vec<u8>>>,
    cancel: &CancellationToken,
) -> BistreResult<ToolExecutionOutput> {
    let verified =
        verify_single_tool_capability(services, catalog, thread_id, run_id, tool_name, args)?;
    dispatch_verified_single_tool(
        storage, services, catalog, verified, thread_id, run_id, node_id, tool_name, args,
        progress, cancel,
    )
    .await
}

#[expect(
    clippy::too_many_arguments,
    reason = "Verified inner dispatch entry point shared by dispatch_with_progress and dispatch_single_tool."
)]
#[inline(never)]
pub(crate) async fn dispatch_verified_single_tool(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    catalog: &ActiveToolCatalog,
    verified: bistre_protocol::VerifiedCapability<'_>,
    thread_id: &str,
    run_id: &str,
    node_id: Option<&str>,
    tool_name: &str,
    args: &Value,
    progress: Option<tokio::sync::mpsc::Sender<Vec<u8>>>,
    cancel: &CancellationToken,
) -> BistreResult<ToolExecutionOutput> {
    if let Some((srv, remote)) = catalog.mcp_dispatch.get(tool_name) {
        return Box::pin(crate::mcp::agent_dispatch::invoke_mcp_tool(
            services, tool_name, srv, remote, args, cancel,
        ))
        .await;
    }

    let claims = verified.claims();
    match tool_name {
        "mcp_search" => crate::context::mcp_defer::dispatch_mcp_search(catalog, args),
        "mcp_schema" => crate::mcp::agent_dispatch::dispatch_mcp_schema(catalog, args),
        "diff" | "ask_user" | "exit_plan_mode" => {
            crate::utility_tools::dispatch(tool_name, args, catalog.read_only)
        }
        _ => {
            let fut = handlers::select_async_tool_future(
                storage,
                services,
                catalog,
                claims,
                (thread_id, run_id, node_id),
                (tool_name, args),
                progress,
                cancel,
            )?;
            fut.await
        }
    }
}
