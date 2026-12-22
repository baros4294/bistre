//! `agent_delegate`: up to [`MAX_HELPERS`] helper agents that look into the workspace
//! in parallel and report back a capped summary (Spec 04).

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use bistre_protocol::{
    BackgroundTaskStatus, BistreError, BistreResult, DiagnosticKey, EngineEvent, MoneyMicros,
    ProviderProfile, RunStatus, ThreadMode, ToolRiskTier, UnattendedPolicy,
};
use bistre_storage::{AgentRunUpdate, CreateAgentRunParams, StorageHandle};
use serde_json::{Value, json};
use tokio::sync::broadcast;

use crate::agent::subagent::profiles::ChildCapabilities;
use crate::agent::subagent::runtime::{
    ResolvedSubagentSpec, resolve_subagent_spec, run_worktree_helper_task, update_and_emit_run,
};
use crate::agent::subagent::scheduler::BuildCommandEnv;
use crate::agent_tools::ActiveToolCatalog;
use crate::attachment_upload::join_all_ordered;
use crate::bg_tasks::{CompletedWakeup, WakeupKind};
use crate::compaction::StageHandoffLedgers;
use crate::engine_runs::StreamServices;
use crate::events::{emit, note_write};
use crate::subagents::{cap_subagent_summary, format_helper_results};
use crate::tools::ToolExecutionOutput;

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

/// Builds an attenuated child `ActiveToolCatalog` preserving parent permissions and trust preset.
pub(crate) fn build_child_catalog(
    parent: &ActiveToolCatalog,
    caps: &ChildCapabilities,
) -> ActiveToolCatalog {
    ActiveToolCatalog {
        canonical_schemas: parent
            .canonical_schemas
            .iter()
            .filter(|s| {
                s.get("name")
                    .and_then(Value::as_str)
                    .is_some_and(|n| caps.allowed_tools.iter().any(|a| a == n))
            })
            .cloned()
            .collect(),
        workspace_roots: parent.workspace_roots.clone(),
        workspace_root: parent.workspace_root.clone(),
        permissions: parent.permissions.clone(),
        trust_preset: parent.trust_preset,
        web_search_endpoint: parent.web_search_endpoint.clone(),
        policy_unreadable: parent.policy_unreadable,
        read_only: caps.read_only,
        ..ActiveToolCatalog::default()
    }
}

/// What a helper borrows from the run that started it.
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
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InvalidInput, "tasks_missing"))?
        .iter()
        .filter_map(Value::as_str)
        .map(str::trim)
        .filter(|t| !t.is_empty())
        .map(|t| t.chars().take(MAX_TASK_CHARS).collect())
        .collect();
    if tasks.is_empty() || tasks.len() > MAX_HELPERS {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "tasks_count",
        ));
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

    if background {
        return Ok(launch_background_helpers(
            storage,
            services,
            events_tx,
            ctx,
            spec,
            (thread_id, run_id, started),
        ));
    }

    let sub_run_ids: Vec<Option<String>> = spec
        .tasks
        .iter()
        .map(|t| {
            start_helper_run_record(
                storage,
                events_tx,
                (thread_id, run_id, t),
                (
                    spec.caps.max_steps,
                    spec.caps.spawn_depth,
                    Some(spec.profile.name.as_str()),
                ),
                None,
            )
        })
        .collect();
    let writer_semaphore = spec
        .use_worktree
        .then(|| Arc::new(tokio::sync::Semaphore::new(spec.writer_cap.max(1))));
    let runs =
        spec.tasks
            .iter()
            .zip(sub_run_ids.iter())
            .enumerate()
            .map(|(index, (task, sub_rid))| {
                let tools_base = spec.tools.clone();
                let cfg = spec.cfg.clone();
                let model_ref = spec.effective_model.as_str();
                let writer_sem = writer_semaphore.clone();
                let use_wt = spec.use_worktree;
                async move {
                    let (outcome, conflict) =
                        match acquire_writer_permit(writer_sem, ctx.cancel_flag).await {
                            Ok(_permit) => {
                                let child_ctx = HelperContext {
                                    provider: ctx.provider,
                                    keys: ctx.keys,
                                    model: model_ref,
                                    cancel_flag: ctx.cancel_flag,
                                };
                                run_worktree_helper_task(
                                    storage,
                                    services,
                                    events_tx,
                                    &child_ctx,
                                    (tools_base, cfg),
                                    (
                                        thread_id,
                                        run_id,
                                        sub_rid.as_deref(),
                                        index + 1,
                                        use_wt,
                                        task,
                                    ),
                                )
                                .await
                            }
                            Err(err) => (
                                HelperRunOutcome {
                                    result: Err(err),
                                    child_stopped: false,
                                    total_cost: MoneyMicros::ZERO,
                                },
                                false,
                            ),
                        };
                    finish_helper_run_record(
                        storage,
                        events_tx,
                        sub_rid.as_deref(),
                        &outcome.result,
                        ctx.cancel_flag.load(Ordering::SeqCst),
                        outcome.child_stopped,
                        conflict,
                        outcome.total_cost,
                    );
                    outcome.result
                }
            });
    let results = join_all_ordered(runs).await;
    services.workspace_env.clear_parent(run_id);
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
    .with_elapsed(started)
}

struct BgHelperJob {
    storage: Arc<StorageHandle>,
    services: StreamServices,
    events_tx: broadcast::Sender<EngineEvent>,
    tools: ActiveToolCatalog,
    cfg: HelperConfig,
    provider: ProviderProfile,
    keys: crate::credentials::KeyRing,
    model: String,
    cancel_flag: Arc<AtomicBool>,
    use_worktree: bool,
    thread_id: String,
    parent_run_id: String,
    sub_run_id: Option<String>,
    label: String,
    index: usize,
    task: String,
    subagent_guard: crate::bg_tasks::AsyncSubagentGuard,
}

async fn run_background_helper_task(job: BgHelperJob) {
    let h_started = Instant::now();
    let h_ctx = HelperContext {
        provider: &job.provider,
        keys: &job.keys,
        model: &job.model,
        cancel_flag: &job.cancel_flag,
    };
    let (outcome, conflict) = run_worktree_helper_task(
        &job.storage,
        &job.services,
        &job.events_tx,
        &h_ctx,
        (job.tools, job.cfg),
        (
            &job.thread_id,
            &job.parent_run_id,
            job.sub_run_id.as_deref(),
            job.index + 1,
            job.use_worktree,
            &job.task,
        ),
    )
    .await;
    let (status, summary_text) = finish_helper_run_record(
        &job.storage,
        &job.events_tx,
        job.sub_run_id.as_deref(),
        &outcome.result,
        job.cancel_flag.load(Ordering::SeqCst),
        outcome.child_stopped,
        conflict,
        outcome.total_cost,
    );
    job.subagent_guard.finish_with_wakeup(CompletedWakeup {
        kind: WakeupKind::Subagent,
        id: job
            .sub_run_id
            .unwrap_or_else(|| format!("helper_{}", job.index + 1)),
        label: job.label,
        status,
        exit_code: None,
        duration_ms: i64::try_from(h_started.elapsed().as_millis()).unwrap_or(i64::MAX),
        output_tail: summary_text,
        overflow_path: None,
    });
}

fn launch_background_helpers(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    events_tx: &broadcast::Sender<EngineEvent>,
    ctx: &HelperContext<'_>,
    spec: ResolvedSubagentSpec,
    scope: (&str, &str, Instant),
) -> ToolExecutionOutput {
    let (thread_id, run_id, started) = scope;
    let mut lines = Vec::with_capacity(spec.tasks.len());
    for (index, task) in spec.tasks.into_iter().enumerate() {
        let subagent_guard = services.bg_tasks.track_async_subagent_start(thread_id);
        let sub_run_id = start_helper_run_record(
            storage,
            events_tx,
            (thread_id, run_id, &task),
            (
                spec.caps.max_steps,
                spec.caps.spawn_depth,
                Some(spec.profile.name.as_str()),
            ),
            None,
        );
        let title: String = task.chars().take(72).collect();
        let display_id = sub_run_id
            .clone()
            .unwrap_or_else(|| format!("helper_{}", index + 1));
        tokio::spawn(run_background_helper_task(BgHelperJob {
            storage: Arc::clone(storage),
            services: services.clone(),
            events_tx: events_tx.clone(),
            tools: spec.tools.clone(),
            cfg: spec.cfg.clone(),
            provider: ctx.provider.clone(),
            keys: ctx.keys.clone(),
            model: spec.effective_model.clone(),
            cancel_flag: Arc::clone(ctx.cancel_flag),
            use_worktree: spec.use_worktree,
            thread_id: thread_id.to_owned(),
            parent_run_id: run_id.to_owned(),
            sub_run_id,
            label: title.clone(),
            index,
            task,
            subagent_guard,
        }));
        lines.push(format!("- {display_id} ({title})"));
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
    let (thread_id, parent_run_id, task) = ids_and_task;
    let (max_steps, spawn_depth, profile_name) = limits_and_profile;
    let (worktree_path, base_commit_sha) =
        worktree.map_or((None, None), |(wt, sha)| (Some(wt), sha));
    let created = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread_id.to_owned(),
        parent_run_id: Some(parent_run_id.to_owned()),
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps,
        unattended_policy: UnattendedPolicy::DenyTier2AndContinue,
        worktree_path: worktree_path.clone(),
    });
    let mut run = match created {
        Ok(run) => run,
        Err(err) => {
            tracing::debug!(key = err.key.as_key(), "helper run record skipped");
            return None;
        }
    };
    let id = run.id.clone();
    let patch = AgentRunUpdate {
        partial_thinking_buffer: Some(task.trim().chars().take(160).collect()),
        spawn_depth: Some(spawn_depth),
        sub_run_id: Some(Some(id.clone())),
        profile_name: Some(profile_name.map(str::to_owned)),
        worktree_owner: worktree_path.as_ref().map(|_| Some("subagent".to_owned())),
        worktree_path: worktree_path.map(Some),
        base_commit_sha: base_commit_sha.map(Some),
        ..AgentRunUpdate::default()
    };
    if let Some(updated) = note_write(
        "helper_run_meta",
        storage.update_agent_run(id.clone(), patch),
    ) {
        run = updated;
    }
    emit(events_tx, EngineEvent::RunStateChanged { run });
    Some(id)
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit terminal status attribution preserving Stopped and ConflictPreserved states."
)]
pub(crate) fn finish_helper_run_record(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    sub_run_id: Option<&str>,
    res: &BistreResult<String>,
    parent_cancelled: bool,
    child_stopped: bool,
    conflict_preserved: bool,
    cost_micros: MoneyMicros,
) -> (BackgroundTaskStatus, String) {
    let existing = sub_run_id.and_then(|id| match storage.get_agent_run(id) {
        Ok(run) => run.map(|r| r.status),
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                sub_run_id = id,
                "failed reading helper run status"
            );
            None
        }
    });
    let (bg_status, run_status, summary_text, err_key) =
        if conflict_preserved || existing == Some(RunStatus::ConflictPreserved) {
            let summary = match res {
                Ok(s) => cap_subagent_summary(s),
                Err(err) => format!("Conflict preserved: {err}"),
            };
            (
                BackgroundTaskStatus::Completed,
                RunStatus::ConflictPreserved,
                summary,
                None,
            )
        } else if child_stopped || existing == Some(RunStatus::Stopped) {
            (
                BackgroundTaskStatus::Killed,
                RunStatus::Stopped,
                "Stopped".to_owned(),
                None,
            )
        } else {
            match res {
                Ok(s) => (
                    BackgroundTaskStatus::Completed,
                    RunStatus::Completed,
                    cap_subagent_summary(s),
                    None,
                ),
                Err(err) if parent_cancelled => (
                    BackgroundTaskStatus::Killed,
                    RunStatus::Cancelled,
                    format!("Cancelled: {err}"),
                    Some(err.key.as_key().to_owned()),
                ),
                Err(err) => (
                    BackgroundTaskStatus::Failed,
                    RunStatus::Failed,
                    format!("Helper failed: {err}"),
                    Some(err.key.as_key().to_owned()),
                ),
            }
        };
    if let Some(id) = sub_run_id {
        update_and_emit_run(
            storage,
            events_tx,
            id,
            AgentRunUpdate {
                status: Some(run_status),
                partial_text_buffer: Some(summary_text.clone()),
                cost_micros: Some(cost_micros),
                error_key: Some(err_key),
                ..AgentRunUpdate::default()
            },
            "finalize_helper_run",
        );
    }
    (bg_status, summary_text)
}

fn cancelled() -> BistreError {
    BistreError::with_detail(DiagnosticKey::ProviderStreamInterrupted, "cancelled")
}

async fn acquire_writer_permit(
    semaphore: Option<Arc<tokio::sync::Semaphore>>,
    cancel_flag: &AtomicBool,
) -> BistreResult<Option<tokio::sync::OwnedSemaphorePermit>> {
    let Some(sem) = semaphore else {
        return Ok(None);
    };
    let permit = sem.acquire_owned().await.map_err(|_| {
        BistreError::with_detail(DiagnosticKey::InternalError, "writer_semaphore_closed")
    })?;
    if cancel_flag.load(Ordering::SeqCst) {
        return Err(cancelled());
    }
    Ok(Some(permit))
}

#[cfg(test)]
#[path = "delegate_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "subagent/handoff_delegate_tests.rs"]
mod handoff_tests;
