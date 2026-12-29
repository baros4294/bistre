//! Concrete async tool handler routing and blocking-pool workspace tool offloads.

#[cfg(feature = "desktop-host")]
use std::path::Path;
use std::path::PathBuf;
use std::sync::Arc;

use bistre_protocol::{BistreResult, EngineEvent};
use bistre_storage::StorageHandle;
use serde_json::Value;
use tokio::sync::broadcast;

use super::super::ActiveToolCatalog;
use crate::agent_context as ac;
use crate::engine_runs::StreamServices;
use crate::mcp::mcp_cancel::CancellationToken;
use crate::tool_spill::{self, err_invalid, err_not_found};
#[cfg(feature = "desktop-host")]
use crate::tools::ReadLedger;
use crate::tools::{ToolExecutionOutput, tool_web_fetch};

pub(super) async fn dispatch_goal_complete_with_event(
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

#[expect(
    clippy::too_many_arguments,
    reason = "Forwards verified capability claims and run context to the selected boxed tool future."
)]
#[inline(never)]
pub(super) fn select_async_tool_future<'a>(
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
        "read" | "edit" | "write" | "grep" | "glob" | "shell" | "fs_move" | "fs_delete" => {
            Box::pin(dispatch_workspace_builtin(
                storage,
                services,
                &claims.workspace_roots,
                (thread_id, Some(run_id), node_id),
                (tool_name, args),
                progress,
                cancel,
            ))
        }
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

#[cfg(feature = "desktop-host")]
async fn run_shell_with_optional_cancel(
    root_path: &Path,
    cmd: &str,
    timeout: u64,
    progress: Option<tokio::sync::mpsc::Sender<Vec<u8>>>,
    cancel: Option<&CancellationToken>,
) -> BistreResult<ToolExecutionOutput> {
    if let Some(token) = cancel {
        return crate::shell_progress::tool_shell_with_progress_and_env(
            root_path,
            cmd,
            timeout,
            progress,
            &[],
            Some(token),
        )
        .await;
    }
    crate::tools::tool_shell_with_progress(root_path, cmd, timeout, progress).await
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

/// Workspace tools. `shell` is async already and honors cooperative cancellation; the file tools
/// (`read`, `edit`, `grep`, `glob`) walk and read disk synchronously on the blocking pool.
async fn dispatch_workspace_builtin(
    #[cfg(feature = "desktop-host")] storage: &Arc<StorageHandle>,
    #[cfg(not(feature = "desktop-host"))] _storage: &Arc<StorageHandle>,
    services: &StreamServices,
    verified_roots: &[PathBuf],
    ids: (&str, Option<&str>, Option<&str>),
    (tool_name, args): (&str, &Value),
    #[cfg(feature = "desktop-host")] progress: Option<tokio::sync::mpsc::Sender<Vec<u8>>>,
    #[cfg(not(feature = "desktop-host"))] _progress: Option<tokio::sync::mpsc::Sender<Vec<u8>>>,
    #[cfg(feature = "desktop-host")] cancel: &CancellationToken,
    #[cfg(not(feature = "desktop-host"))] _cancel: &CancellationToken,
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
        return run_shell_with_optional_cancel(root_path, cmd, timeout, progress, Some(cancel))
            .await;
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
