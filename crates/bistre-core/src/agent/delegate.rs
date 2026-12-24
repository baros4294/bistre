//! `agent_delegate`: up to [`MAX_HELPERS`] helper agents that look into the workspace
//! in parallel and report back a capped summary (Spec 04).

use std::{
    sync::Arc,
    sync::atomic::{AtomicBool, Ordering},
    time::{Duration, Instant},
};

use bistre_protocol::{
    BistreResult, EngineEvent, MoneyMicros, ProviderProfile, ThreadMode, ToolRiskTier,
    UnattendedPolicy, stage_handoff::format_helper_results,
};
use bistre_storage::{AgentRunUpdate, CreateAgentRunParams, StorageHandle};
use serde_json::{Value, json};
use tokio::sync::broadcast;

use crate::agent::subagent::profiles::ChildCapabilities;
use crate::agent::subagent::runtime::{
    Infra, ResolvedSubagentSpec, SubagentResumeEnv, resolve_subagent_spec,
    run_worktree_helper_task, subagent_wakeup, writer_semaphore_for,
};
use crate::engine::run_machine::transitions::apply_run_metadata_update;
use crate::{
    agent::subagent::scheduler::BuildCommandEnv,
    agent_tools::ActiveToolCatalog,
    attachment_upload::join_all_ordered,
    compaction::StageHandoffLedgers,
    engine_runs::StreamServices,
    events::{emit, note_write},
    tools::ToolExecutionOutput,
};

/// Most helpers one call starts.
pub(crate) const MAX_HELPERS: usize = 3;
const MAX_TASK_CHARS: usize = 4_000;

/// Per-run configuration for a `Helper` execution (profile prompt, step budget, build env, deadline).
#[derive(Clone)]
pub(crate) struct HelperConfig {
    pub(crate) system_prompt: String,
    pub(crate) max_steps: u32,
    pub(crate) build_env: Option<BuildCommandEnv>,
    pub(crate) handoff_ledgers: StageHandoffLedgers,
    pub(crate) initial_cost: MoneyMicros,
    pub(crate) deadline: Option<Duration>,
}

/// Result returned by `Helper::run_loop` including stop attribution and accumulated spend.
pub(crate) struct HelperRunOutcome {
    pub(crate) result: BistreResult<String>,
    pub(crate) child_stopped: bool,
    pub(crate) total_cost: MoneyMicros,
}

impl HelperRunOutcome {
    pub(crate) const fn err(err: bistre_protocol::BistreError, total_cost: MoneyMicros) -> Self {
        Self {
            result: Err(err),
            child_stopped: false,
            total_cost,
        }
    }
}

/// Builds an attenuated child `ActiveToolCatalog` preserving parent permissions, trust preset,
/// and attenuated MCP dispatch tables.
pub(crate) fn build_child_catalog(
    parent: &ActiveToolCatalog,
    caps: &ChildCapabilities,
) -> ActiveToolCatalog {
    let allow_mcp_call = caps.allowed_tools.iter().any(|a| a == "mcp_call");
    let allow_mcp_schema = allow_mcp_call
        || caps
            .allowed_tools
            .iter()
            .any(|a| a == "mcp_schema" || a == "mcp_search");
    let mcp_dispatch = if allow_mcp_call {
        parent.mcp_dispatch.clone()
    } else {
        parent
            .mcp_dispatch
            .iter()
            .filter(|(k, _)| caps.allowed_tools.iter().any(|a| a == *k))
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect()
    };
    let deferred_mcp_schemas = if allow_mcp_schema {
        parent.deferred_mcp_schemas.clone()
    } else {
        std::collections::HashMap::new()
    };
    ActiveToolCatalog {
        canonical_schemas: parent
            .canonical_schemas
            .iter()
            .filter(|s| {
                let name = crate::context_breakdown::schema_name(s);
                !name.is_empty() && caps.allowed_tools.iter().any(|a| a == name)
            })
            .cloned()
            .collect(),
        mcp_dispatch,
        deferred_mcp_schemas,
        disabled_mcp_tools: parent.disabled_mcp_tools.clone(),
        workspace_roots: parent.workspace_roots.clone(),
        workspace_root: parent.workspace_root.clone(),
        hook_roots: parent.effective_hook_roots().to_vec(),
        permissions: parent.permissions.clone(),
        trust_preset: parent.trust_preset,
        web_search_endpoint: parent.web_search_endpoint.clone(),
        policy_unreadable: parent.policy_unreadable,
        read_only: caps.read_only,
        ..ActiveToolCatalog::default()
    }
}

/// What a helper borrows from the run that started it.
#[derive(Clone, Copy)]
pub(crate) struct HelperContext<'a> {
    pub(crate) provider: &'a ProviderProfile,
    pub(crate) keys: &'a crate::credentials::KeyRing,
    pub(crate) model: &'a str,
    pub(crate) cancel_flag: &'a Arc<AtomicBool>,
}

/// The `agent_delegate` schema, offered only when the user turned the tool on.
pub(crate) fn schema() -> Value {
    json!({
        "name": "agent_delegate",
        "description": format!(
            "Start up to {MAX_HELPERS} subagent helpers in parallel. Defaults to the read-only 'explore' profile; select 'worker' for isolated git worktree edits, 'verifier' for blind read-only verification, or a custom .agents/agents/<name>.md profile."
        ),
        "parameters": serde_json::from_str::<Value>(r#"{"type":"object","properties":{"tasks":{"type":"array","items":{"type":"string"},"description":"One self-contained instruction per helper."},"profile":{"type":"string","description":"Subagent profile slug: 'explore' (default, read-only), 'verifier' (blind read-only), 'worker' (read-write in isolated git worktree), or a custom .agents/agents/<name>.md slug."},"background":{"type":"boolean","description":"When true, launch helpers asynchronously and wake up automatically with their summaries when they finish."},"solved_locked":{"type":"array","items":{"type":"string"},"description":"Optional verified facts, locked decisions, or constraints for helpers to preserve."},"dismissed":{"type":"array","items":{"type":"string"},"description":"Optional ruled-out approaches or working-as-intended items helpers should not repeat."}},"required":["tasks"]}"#).unwrap_or(Value::Null)
    })
}

/// Parses `tasks`: one to [`MAX_HELPERS`] non-empty strings.
pub(crate) fn parse_tasks(args: &Value) -> BistreResult<Vec<String>> {
    let tasks: Vec<String> = args
        .get("tasks")
        .and_then(Value::as_array)
        .ok_or_else(|| crate::tool_spill::err_invalid("tasks_missing"))?
        .iter()
        .filter_map(Value::as_str)
        .map(str::trim)
        .filter(|t| !t.is_empty())
        .map(|t| t.chars().take(MAX_TASK_CHARS).collect())
        .collect();
    if tasks.is_empty() || tasks.len() > MAX_HELPERS {
        return Err(crate::tool_spill::err_invalid("tasks_count"));
    }
    Ok(tasks)
}

/// Runs every helper at once (synchronously or as reactive background subagents) and persists
/// each helper as a child `agent_runs` row linked via `parent_run_id`.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable run context, services, event bus, and helper arguments."
)]
pub(crate) async fn run_helpers(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    events_tx: &broadcast::Sender<EngineEvent>,
    catalog: &ActiveToolCatalog,
    ctx: &HelperContext<'_>,
    thread_id: &str,
    run_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let started = Instant::now();
    let tasks = parse_tasks(args)?;
    let background = args
        .get("background")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let profile_slug = args
        .get("profile")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("explore");
    let parent_depth = storage.get_agent_run(run_id)?.map_or(0, |r| r.spawn_depth);
    let spec = resolve_subagent_spec(
        storage,
        services,
        catalog,
        (thread_id, run_id, ctx.model),
        (profile_slug, parent_depth, None, MoneyMicros::ZERO),
        (args, tasks),
    )?;

    let infra = (storage, services, events_tx);
    if background {
        return Ok(launch_background_helpers(
            infra,
            ctx,
            spec,
            (thread_id, run_id, started),
        ));
    }

    let lim = (
        spec.caps.max_steps,
        spec.caps.spawn_depth,
        Some(spec.profile.name.as_str()),
    );
    let sub_run_ids: Vec<Option<String>> = spec
        .tasks
        .iter()
        .map(|t| start_helper_run_record(storage, events_tx, (thread_id, run_id, t), lim, None))
        .collect();
    let writer_sem =
        writer_semaphore_for(services, &spec.tools, spec.use_worktree, spec.writer_cap);
    let child_ctx = HelperContext {
        model: &spec.effective_model,
        ..*ctx
    };
    let runs = spec
        .tasks
        .iter()
        .zip(sub_run_ids.iter())
        .enumerate()
        .map(|(i, (task, sub_rid))| {
            let (tools_base, cfg, sem, use_wt) = (
                spec.tools.clone(),
                spec.cfg.clone(),
                writer_sem.clone(),
                spec.use_worktree,
            );
            let env_guard = services.workspace_env.acquire_parent_guard(run_id);
            async move {
                let _keep_env = env_guard;
                let ids = (
                    thread_id,
                    run_id,
                    sub_rid.as_deref(),
                    i + 1,
                    use_wt,
                    task.as_str(),
                );
                let (out, _, _) =
                    run_worktree_helper_task(infra, &child_ctx, (tools_base, cfg, sem), ids).await;
                out.result
            }
        });
    let results = join_all_ordered(runs).await;
    let (any_ok, text) =
        format_helper_results(&spec.tasks, results, ctx.cancel_flag.load(Ordering::SeqCst));
    Ok(delegate_tool_output(
        any_ok,
        format!("{} helpers reported", spec.tasks.len()),
        text,
        started,
    ))
}

fn delegate_tool_output(
    ok: bool,
    summary: String,
    output_text: String,
    started: Instant,
) -> ToolExecutionOutput {
    ToolExecutionOutput::simple(
        "agent_delegate",
        ToolRiskTier::Tier0ReadOnly,
        ok,
        summary,
        output_text,
    )
    .with_duration(started)
}

fn launch_background_helpers(
    (storage, services, events_tx): Infra<'_>,
    ctx: &HelperContext<'_>,
    spec: ResolvedSubagentSpec,
    (thread_id, run_id, started): (&str, &str, Instant),
) -> ToolExecutionOutput {
    let lim = (
        spec.caps.max_steps,
        spec.caps.spawn_depth,
        Some(spec.profile.name.as_str()),
    );
    let base_env = SubagentResumeEnv {
        storage: Arc::clone(storage),
        services: services.clone(),
        events_tx: events_tx.clone(),
        provider: ctx.provider.clone(),
        keys: ctx.keys.clone(),
        model: spec.effective_model,
        catalog: spec.tools,
        parent_cancel_flag: Arc::clone(ctx.cancel_flag),
    };
    let writer_sem = writer_semaphore_for(
        services,
        &base_env.catalog,
        spec.use_worktree,
        spec.writer_cap,
    );
    let mut lines = Vec::with_capacity(spec.tasks.len());
    for (index, task) in spec.tasks.into_iter().enumerate() {
        // register notifier & RAII guards BEFORE persisting or spawning.
        let guard = services.bg_tasks.track_async_subagent_start(thread_id);
        let env_guard = services.workspace_env.acquire_parent_guard(run_id);
        let sub_id =
            start_helper_run_record(storage, events_tx, (thread_id, run_id, &task), lim, None);
        let label: String = task.chars().take(72).collect();
        let display_id = sub_id
            .clone()
            .unwrap_or_else(|| format!("helper_{}", index + 1));
        lines.push(format!("- {display_id} ({label})"));
        let (env, cfg, use_wt, sem) = (
            base_env.clone(),
            spec.cfg.clone(),
            spec.use_worktree,
            writer_sem.clone(),
        );
        let (thread_key, parent_key, sub_key) =
            (thread_id.to_owned(), run_id.to_owned(), display_id.clone());
        services
            .subagent_registry
            .spawn_supervised(thread_id, &sub_key, async move {
                let _env_guard = env_guard;
                let h_started = Instant::now();
                let ids = (
                    thread_key.as_str(),
                    parent_key.as_str(),
                    sub_id.as_deref(),
                    index + 1,
                    use_wt,
                    task.as_str(),
                );
                let h_ctx = env.helper_ctx(&env.model);
                let env_infra = (&env.storage, &env.services, &env.events_tx);
                let (_, st, summary) = run_worktree_helper_task(
                    env_infra,
                    &h_ctx,
                    (env.catalog.clone(), cfg, sem),
                    ids,
                )
                .await;
                guard
                    .finish_with_wakeup(subagent_wakeup(display_id, label, st, h_started, summary));
            });
    }
    delegate_tool_output(
        true,
        format!("{} background helpers started", lines.len()),
        format!(
            "Background subagents launched:\n{}\n\nEnd your turn now without polling; Bistre will wake you automatically with their summaries when they finish.",
            lines.join("\n")
        ),
        started,
    )
}

pub(crate) fn start_helper_run_record(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    ids_and_task: (&str, &str, &str),
    limits_and_profile: (u32, u32, Option<&str>),
    worktree: Option<(String, Option<String>)>,
) -> Option<String> {
    let ((tid, pid, task), (max_steps, spawn_depth, profile_name)) =
        (ids_and_task, limits_and_profile);
    let (wt_path, base_sha) = worktree.map_or((None, None), |(wt, sha)| (Some(wt), sha));
    let Ok(mut run) = storage
        .create_agent_run(CreateAgentRunParams {
            thread_id: tid.to_owned(),
            parent_run_id: Some(pid.to_owned()),
            root_node_id: None,
            mode: ThreadMode::Act,
            max_steps,
            unattended_policy: UnattendedPolicy::DenyTier2AndContinue,
            worktree_path: wt_path.clone(),
        })
        .inspect_err(|err| tracing::debug!(key = err.key.as_key(), "helper run record skipped"))
    else {
        return None;
    };
    let id = run.id.clone();
    let patch = AgentRunUpdate {
        partial_thinking_buffer: Some(task.trim().chars().take(160).collect()),
        spawn_depth: Some(spawn_depth),
        sub_run_id: Some(Some(id.clone())),
        profile_name: Some(profile_name.map(str::to_owned)),
        worktree_owner: wt_path.as_ref().map(|_| Some("subagent".to_owned())),
        worktree_path: wt_path.map(Some),
        base_commit_sha: base_sha.map(Some),
        ..AgentRunUpdate::default()
    };
    if let Some(updated) = note_write(
        "helper_run_meta",
        apply_run_metadata_update(storage, &id, patch),
    ) {
        run = updated;
    }
    emit(events_tx, EngineEvent::RunStateChanged { run });
    Some(id)
}

#[cfg(test)]
#[path = "delegate_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "subagent/handoff_delegate_tests.rs"]
mod handoff_tests;
