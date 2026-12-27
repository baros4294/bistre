//! Async tool dispatch with capability verification, replay recording, and
//! Tokio blocking-pool offload for synchronous SQLite and filesystem handlers.

#[cfg(feature = "desktop-host")]
use std::path::Path;
use std::path::PathBuf;
use std::sync::Arc;

use bistre_protocol::{BistreResult, EngineEvent, ToolRiskTier};
use bistre_storage::StorageHandle;
use serde_json::Value;
use tokio::sync::broadcast;

use super::ActiveToolCatalog;
use crate::agent_context as ac;
use crate::engine_runs::StreamServices;
use crate::mcp::mcp_cancel::CancellationToken;
use crate::replay_policy::StoredToolCall;
use crate::tool_spill::{self, err_invalid, err_not_found};
#[cfg(feature = "desktop-host")]
use crate::tools::ReadLedger;
use crate::tools::{ToolExecutionOutput, tool_web_fetch};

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
    events_tx: &broadcast::Sender<EngineEvent>,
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
    events_tx: &broadcast::Sender<EngineEvent>,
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
            dispatch_goal_complete_with_event(storage, events_tx, thread_id, args).await
        }
        "shell" => {
            crate::agent::shell_launch::dispatch_shell_tool(
                storage, services, catalog, helper, events_tx, thread_id, run_id, node_id, call,
                risk, args, verified,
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

async fn dispatch_goal_complete_with_event(
    storage: &Arc<StorageHandle>,
    events_tx: &broadcast::Sender<EngineEvent>,
    thread_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let (tid, args) = (thread_id.to_owned(), args.clone());
    let (out, goal) = crate::off_worker::off_worker(storage, move |s| {
        let out = crate::goal::dispatch(s, &tid, &args)?;
        let goal = crate::events::ok_or_warn(
            crate::goal::load(s, &tid),
            "goal load failed after goal_complete",
        );
        Ok((out, goal))
    })
    .await?;
    if let Some(goal) = goal {
        crate::goal::emit_goal_updated(events_tx, thread_id, goal.as_ref());
    }
    Ok(out)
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
            let fut = select_async_tool_future(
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

#[expect(
    clippy::too_many_arguments,
    reason = "Forwards verified capability claims and run context to the selected boxed tool future."
)]
#[inline(never)]
fn select_async_tool_future<'a>(
    storage: &'a Arc<StorageHandle>,
    services: &'a StreamServices,
    catalog: &'a ActiveToolCatalog,
    claims: &'a bistre_protocol::CapabilityClaims,
    (thread_id, run_id, node_id): (&'a str, &'a str, Option<&'a str>),
    (tool_name, args): (&'a str, &'a Value),
    progress: Option<tokio::sync::mpsc::Sender<Vec<u8>>>,
    cancel: &'a CancellationToken,
) -> BistreResult<crate::BoxFuture<'a, BistreResult<ToolExecutionOutput>>> {
    let fut: crate::BoxFuture<'a, BistreResult<ToolExecutionOutput>> = match tool_name {
        "mcp_call" => Box::pin(crate::mcp::agent_dispatch::dispatch_mcp_call(
            services, catalog, args, cancel,
        )),
        "web_fetch" | "web_search" => Box::pin(dispatch_web_tool(
            services,
            catalog,
            tool_name,
            args,
            &claims.network_hosts,
        )),
        "blob_grep" => Box::pin(dispatch_blob_grep(services, thread_id, args)),
        #[cfg(feature = "desktop-host")]
        "skill_load" => Box::pin(dispatch_storage_tool(
            storage,
            &claims.workspace_roots,
            thread_id,
            tool_name,
            args,
        )),
        "agent_memory"
        | "history_search"
        | "history_open"
        | crate::context_prune::CONTEXT_PRUNE
        | crate::goal::GOAL_COMPLETE => Box::pin(dispatch_storage_tool(
            storage,
            &claims.workspace_roots,
            thread_id,
            tool_name,
            args,
        )),
        #[cfg(feature = "desktop-host")]
        "task_control" => Box::pin(crate::reactive_wakeup::dispatch_task_control(
            &services.bg_tasks,
            thread_id,
            args,
        )),
        #[cfg(feature = "desktop-host")]
        "speculative_edit" => Box::pin(crate::tools::speculative_edit::run_speculative_edit(
            storage,
            &services.read_ledger,
            &claims.workspace_roots,
            (thread_id, Some(run_id), node_id),
            args,
            cancel,
        )),
        "read" | "edit" | "write" | "grep" | "glob" | "shell" | "fs_list" | "fs_write"
        | "fs_multi_edit" | "fs_move" | "fs_delete" => Box::pin(dispatch_workspace_builtin(
            storage,
            services,
            &claims.workspace_roots,
            (thread_id, Some(run_id), node_id),
            (tool_name, args),
            progress,
        )),
        _ => return Err(err_invalid("unknown_tool")),
    };
    Ok(fut)
}

async fn dispatch_web_tool(
    services: &StreamServices,
    catalog: &ActiveToolCatalog,
    tool_name: &str,
    args: &Value,
    network_hosts: &bistre_protocol::NetworkHostScope,
) -> BistreResult<ToolExecutionOutput> {
    if tool_name == "web_fetch" {
        return tool_web_fetch(
            &services.web,
            req_str_arg(args, "url", "missing_url")?,
            network_hosts,
        )
        .await;
    }
    let q = req_str_arg(args, "query", "missing_query")?;
    let max = ac::opt_usize(args, "max_results").unwrap_or(5);
    let ep = catalog
        .web_search_endpoint
        .as_deref()
        .ok_or_else(|| err_invalid("web_search_off"))?;
    crate::web_tools::tool_web_search_with_endpoint(&services.web, q, max, ep, network_hosts).await
}

async fn dispatch_blob_grep(
    services: &StreamServices,
    thread_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let (blob, pat) = (
        ac::req_str(args, "blob_id")?.to_owned(),
        ac::req_str(args, "pattern")?.to_owned(),
    );
    let (max, dir, tid) = (
        ac::opt_usize(args, "max_matches"),
        services.data_dir.clone(),
        thread_id.to_owned(),
    );
    crate::off_worker::blocking(move || tool_spill::grep_thread_blob(&dir, &tid, &blob, &pat, max))
        .await
}

async fn dispatch_storage_tool(
    storage: &Arc<StorageHandle>,
    #[cfg(feature = "desktop-host")] verified_roots: &[PathBuf],
    #[cfg(not(feature = "desktop-host"))] _verified_roots: &[PathBuf],
    thread_id: &str,
    tool_name: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let tid = thread_id.to_owned();
    let name = tool_name.to_owned();
    let args = args.clone();
    #[cfg(feature = "desktop-host")]
    let roots = if tool_name == "skill_load" {
        verified_roots.to_vec()
    } else {
        Vec::new()
    };
    crate::off_worker::off_worker(storage, move |s| match name.as_str() {
        #[cfg(feature = "desktop-host")]
        "skill_load" => crate::tools::skills::dispatch_skill_load(s, &roots, Some(&tid), &args),
        "agent_memory" => ac::run_agent_memory(s, &tid, &args),
        "history_search" | "history_open" => crate::history_recall::dispatch(s, &tid, &name, &args),
        crate::context_prune::CONTEXT_PRUNE => crate::context_prune::dispatch(s, &tid, &args),
        crate::goal::GOAL_COMPLETE => crate::goal::dispatch(s, &tid, &args),
        _ => Err(err_invalid("unknown_tool")),
    })
    .await
}

fn req_str_arg<'a>(args: &'a Value, key: &str, code: &'static str) -> BistreResult<&'a str> {
    args.get(key)
        .and_then(Value::as_str)
        .ok_or_else(|| err_invalid(code))
}

/// Extracts `command` and `timeout_secs` (default `60`) for shell execution.
#[cfg(feature = "desktop-host")]
fn parse_shell_args(args: &Value) -> BistreResult<(&str, u64)> {
    let cmd = req_str_arg(args, "command", "missing_command")?;
    let timeout = args
        .get("timeout_secs")
        .and_then(Value::as_u64)
        .unwrap_or(60);
    Ok((cmd, timeout))
}

/// Runs a workspace file tool on the blocking pool with owned handles.
#[cfg(feature = "desktop-host")]
async fn run_workspace_file_tool_blocking(
    storage: &Arc<StorageHandle>,
    read_ledger: &Arc<ReadLedger>,
    roots: Vec<PathBuf>,
    (thread_id, run_id, node_id): (&str, Option<&str>, Option<&str>),
    (tool_name, args, data_dir): (&str, &Value, Option<&Path>),
) -> BistreResult<ToolExecutionOutput> {
    let (storage, read_ledger) = (Arc::clone(storage), Arc::clone(read_ledger));
    let thread = thread_id.to_owned();
    let run = run_id.map(str::to_owned);
    let node = node_id.map(str::to_owned);
    let name = tool_name.to_owned();
    let args = args.clone();
    let data_dir = data_dir.map(Path::to_path_buf);
    crate::off_worker::blocking(move || {
        let ctx = ac::WorkspaceToolRun {
            storage: &storage,
            read_ledger: &read_ledger,
            roots: &roots,
            thread_id: &thread,
            run_id: run.as_deref(),
            node_id: node.as_deref(),
            data_dir: data_dir.as_deref(),
        };
        ac::run_workspace_file_tool(&ctx, &name, &args)
    })
    .await
}

/// Workspace tools. `shell` is async already; the file tools (`read`, `edit`, `grep`, `glob`)
/// walk and read the disk synchronously, so they run on the blocking pool and a large
/// repository never stalls the async workers.
async fn dispatch_workspace_builtin(
    #[cfg(feature = "desktop-host")] storage: &Arc<StorageHandle>,
    #[cfg(not(feature = "desktop-host"))] _storage: &Arc<StorageHandle>,
    services: &StreamServices,
    verified_roots: &[PathBuf],
    ids: (&str, Option<&str>, Option<&str>),
    (tool_name, args): (&str, &Value),
    #[cfg(feature = "desktop-host")] progress: Option<tokio::sync::mpsc::Sender<Vec<u8>>>,
    #[cfg(not(feature = "desktop-host"))] _progress: Option<tokio::sync::mpsc::Sender<Vec<u8>>>,
) -> BistreResult<ToolExecutionOutput> {
    if tool_name == "read"
        && let Some(blob) = args
            .get("path")
            .and_then(Value::as_str)
            .and_then(|p| p.trim().strip_prefix("blob:"))
            .map(str::to_owned)
    {
        let (s, e) = (
            ac::opt_usize(args, "start_line"),
            ac::opt_usize(args, "end_line"),
        );
        let (dir, tid) = (services.data_dir.clone(), ids.0.to_owned());
        return crate::off_worker::blocking(move || {
            tool_spill::read_thread_blob(&dir, &tid, &blob, s, e)
        })
        .await;
    }
    #[cfg(feature = "desktop-host")]
    let root_path = verified_roots
        .first()
        .map(PathBuf::as_path)
        .ok_or_else(|| err_not_found("no_workspace"))?;
    #[cfg(not(feature = "desktop-host"))]
    if verified_roots.is_empty() {
        return Err(err_not_found("no_workspace"));
    }
    #[cfg(feature = "desktop-host")]
    if tool_name == "shell" {
        let (cmd, timeout) = parse_shell_args(args)?;
        return crate::tools::tool_shell_with_progress(root_path, cmd, timeout, progress).await;
    }
    #[cfg(feature = "desktop-host")]
    {
        let roots = verified_roots.to_vec();
        run_workspace_file_tool_blocking(
            storage,
            &services.read_ledger,
            roots,
            ids,
            (tool_name, args, Some(&services.data_dir)),
        )
        .await
    }
    #[cfg(not(feature = "desktop-host"))]
    {
        ac::run_workspace_file_tool_unsupported()
    }
}
