//! `agent_delegate`: up to [`MAX_HELPERS`] read-only helper agents that look into the workspace
//! in parallel and report back a capped summary (Spec 04).
//!
//! A helper is a short in-memory conversation on the run's own provider and model. It sees only
//! the read tools the run itself may use (`read`, `grep`, `glob`, `fs_list`), never writes,
//! never asks for approval, and never starts another helper. Every request is reserved in the
//! Wallet Shield like the run's own, and the run's Stop ends every helper.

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
use uuid::Uuid;

use crate::agent::subagent::profiles::{
    ChildCapabilities, SubagentIsolation, SubagentProfile, attenuate_capabilities,
    load_subagent_profile,
};
use crate::agent::subagent::runner::run_helper_task;
use crate::agent::subagent::runtime::{
    finalize_child_worktree_session, prepare_child_worktree_session,
};
use crate::agent::subagent::scheduler::{BuildCommandEnv, HostResources};
use crate::agent_tools::ActiveToolCatalog;
use crate::attachment_upload::join_all_ordered;
use crate::bg_tasks::{CompletedWakeup, WakeupKind};
use crate::compaction::{StageHandoffLedgers, prepare_subagent_handoff};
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

/// Result returned by `Helper::run` including stop attribution and accumulated spend.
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
    let profile = load_subagent_profile(profile_slug, catalog.workspace_root.as_deref())?;
    let parent_tool_names: Vec<String> = catalog
        .canonical_schemas
        .iter()
        .filter_map(|s| s.get("name").and_then(Value::as_str).map(str::to_owned))
        .collect();
    let parent_mode = storage
        .get_thread(thread_id)?
        .map_or(ThreadMode::Act, |t| t.mode);
    let parent_depth = storage.get_agent_run(run_id)?.map_or(0, |r| r.spawn_depth);
    let caps = attenuate_capabilities(
        catalog.read_only,
        parent_mode,
        catalog.trust_preset,
        &parent_tool_names,
        parent_depth,
        &profile,
    )?;
    let (tasks, handoff_ledgers) =
        prepare_subagent_handoff(storage, thread_id, args, profile.blind_verifier, tasks);
    let host_resources = HostResources::probe_live();
    let writer_cap = host_resources.max_concurrent_writer_worktrees(4);
    let build_env = services.subagent_scheduler.build_env(host_resources);
    let mut system_prompt = profile.system_prompt.clone();
    if let Some(note) = services.workspace_env.unavailable_summary(run_id) {
        system_prompt.push_str("\n\n");
        system_prompt.push_str(&note);
    }
    let effective_model = profile
        .model
        .clone()
        .unwrap_or_else(|| ctx.model.to_owned());
    let tools = build_child_catalog(catalog, &caps);
    let use_worktree = !caps.read_only && profile.isolation == SubagentIsolation::Worktree;
    let helper_cfg = HelperConfig {
        system_prompt,
        max_steps: caps.max_steps,
        build_env: Some(build_env),
        handoff_ledgers,
        initial_cost: MoneyMicros::ZERO,
        deadline: None,
    };

    if background {
        return Ok(launch_background_helpers(
            storage,
            services,
            events_tx,
            &tools,
            ctx,
            &effective_model,
            &profile,
            &caps,
            &helper_cfg,
            use_worktree,
            thread_id,
            run_id,
            tasks,
            started,
        ));
    }

    let sub_run_ids: Vec<Option<String>> = tasks
        .iter()
        .map(|t| {
            start_helper_run_record(
                storage,
                events_tx,
                thread_id,
                run_id,
                t,
                caps.max_steps,
                caps.spawn_depth,
                Some(profile.name.as_str()),
                None,
                None,
            )
        })
        .collect();
    let writer_semaphore =
        use_worktree.then(|| Arc::new(tokio::sync::Semaphore::new(writer_cap.max(1))));
    let runs = tasks
        .iter()
        .zip(sub_run_ids.iter())
        .enumerate()
        .map(|(index, (task, sub_rid))| {
            let tools_base = tools.clone();
            let cfg = helper_cfg.clone();
            let model_ref = effective_model.as_str();
            let writer_sem = writer_semaphore.clone();
            async move {
                let (outcome, conflict_preserved) =
                    match acquire_writer_permit(writer_sem, ctx.cancel_flag).await {
                        Ok(_writer_permit) => {
                            let mut child_tools = tools_base;
                            let wt_state = if use_worktree {
                                prepare_child_worktree_session(
                                    storage,
                                    services,
                                    events_tx,
                                    run_id,
                                    sub_rid.as_deref(),
                                    &mut child_tools,
                                )
                                .await
                            } else {
                                None
                            };
                            let child_ctx = HelperContext {
                                provider: ctx.provider,
                                keys: ctx.keys,
                                model: model_ref,
                                cancel_flag: ctx.cancel_flag,
                            };
                            let outcome = run_helper_task(
                                storage,
                                services,
                                events_tx,
                                &child_ctx,
                                &child_tools,
                                thread_id,
                                run_id,
                                sub_rid.as_deref(),
                                Uuid::now_v7().to_string(),
                                index + 1,
                                cfg,
                                task,
                            )
                            .await;
                            let conflict_preserved = if let Some(ref state) = wt_state {
                                finalize_child_worktree_session(
                                    storage,
                                    events_tx,
                                    sub_rid.as_deref(),
                                    state,
                                    outcome.result.is_ok(),
                                    outcome.child_stopped,
                                )
                                .await
                            } else {
                                false
                            };
                            (outcome, conflict_preserved)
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
                    conflict_preserved,
                    outcome.total_cost,
                );
                outcome.result
            }
        });
    let results = join_all_ordered(runs).await;
    services.workspace_env.clear_parent(run_id);
    let (any_ok, text) =
        format_helper_results(&tasks, results, ctx.cancel_flag.load(Ordering::SeqCst));
    Ok(delegate_tool_output(
        any_ok,
        format!("{} helpers reported", tasks.len()),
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
    ToolExecutionOutput {
        tool_name: "agent_delegate".to_owned(),
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        ok,
        summary,
        output_text,
        diff_text: None,
        checkpoint_id: None,
        duration_ms: i64::try_from(started.elapsed().as_millis()).unwrap_or(i64::MAX),
        media_attachments: Vec::new(),
    }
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

async fn run_background_helper_task(mut job: BgHelperJob) {
    let h_started = Instant::now();
    let wt_state = if job.use_worktree {
        prepare_child_worktree_session(
            &job.storage,
            &job.services,
            &job.events_tx,
            &job.parent_run_id,
            job.sub_run_id.as_deref(),
            &mut job.tools,
        )
        .await
    } else {
        None
    };
    let h_ctx = HelperContext {
        provider: &job.provider,
        keys: &job.keys,
        model: &job.model,
        cancel_flag: &job.cancel_flag,
    };
    let outcome = run_helper_task(
        &job.storage,
        &job.services,
        &job.events_tx,
        &h_ctx,
        &job.tools,
        &job.thread_id,
        &job.parent_run_id,
        job.sub_run_id.as_deref(),
        Uuid::now_v7().to_string(),
        job.index + 1,
        job.cfg,
        &job.task,
    )
    .await;
    let conflict_preserved = if let Some(ref state) = wt_state {
        finalize_child_worktree_session(
            &job.storage,
            &job.events_tx,
            job.sub_run_id.as_deref(),
            state,
            outcome.result.is_ok(),
            outcome.child_stopped,
        )
        .await
    } else {
        false
    };
    let (status, summary_text) = finish_helper_run_record(
        &job.storage,
        &job.events_tx,
        job.sub_run_id.as_deref(),
        &outcome.result,
        job.cancel_flag.load(Ordering::SeqCst),
        outcome.child_stopped,
        conflict_preserved,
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
#[expect(
    clippy::too_many_arguments,
    reason = "Clones immutable run context and profile settings into detached background helper tasks."
)]
fn launch_background_helpers(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    events_tx: &broadcast::Sender<EngineEvent>,
    tools: &ActiveToolCatalog,
    ctx: &HelperContext<'_>,
    effective_model: &str,
    profile: &SubagentProfile,
    caps: &ChildCapabilities,
    helper_cfg: &HelperConfig,
    use_worktree: bool,
    thread_id: &str,
    run_id: &str,
    tasks: Vec<String>,
    started: Instant,
) -> ToolExecutionOutput {
    let mut lines = Vec::with_capacity(tasks.len());
    for (index, task) in tasks.into_iter().enumerate() {
        // R2-S3 + A-037: register notifier & RAII active_subagents guard BEFORE persisting or spawning.
        let subagent_guard = services.bg_tasks.track_async_subagent_start(thread_id);
        let sub_run_id = start_helper_run_record(
            storage,
            events_tx,
            thread_id,
            run_id,
            &task,
            caps.max_steps,
            caps.spawn_depth,
            Some(profile.name.as_str()),
            None,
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
            tools: tools.clone(),
            cfg: helper_cfg.clone(),
            provider: ctx.provider.clone(),
            keys: ctx.keys.clone(),
            model: effective_model.to_owned(),
            cancel_flag: Arc::clone(ctx.cancel_flag),
            use_worktree,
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

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit durable child agent_runs fields persisted at spawn time."
)]
pub(crate) fn start_helper_run_record(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    thread_id: &str,
    parent_run_id: &str,
    task: &str,
    max_steps: u32,
    spawn_depth: u32,
    profile_name: Option<&str>,
    worktree_path: Option<String>,
    base_commit_sha: Option<String>,
) -> Option<String> {
    let created = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread_id.to_owned(),
        parent_run_id: Some(parent_run_id.to_owned()),
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps,
        unattended_policy: UnattendedPolicy::DenyTier2AndContinue,
        worktree_path: worktree_path.clone(),
    });
    match created {
        Ok(mut run) => {
            let label: String = task.trim().chars().take(160).collect();
            let id = run.id.clone();
            let patch = AgentRunUpdate {
                partial_thinking_buffer: Some(label.clone()),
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
        Err(err) => {
            tracing::debug!(key = err.key.as_key(), "helper run record skipped");
            None
        }
    }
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
    let existing_status = sub_run_id.and_then(|id| match storage.get_agent_run(id) {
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
    let preserve_conflict =
        conflict_preserved || existing_status == Some(RunStatus::ConflictPreserved);
    let preserve_stopped = child_stopped || existing_status == Some(RunStatus::Stopped);

    let (bg_status, run_status, summary_text, err_key) = if preserve_conflict {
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
    } else if preserve_stopped {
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
        match storage.update_agent_run(
            id.to_owned(),
            AgentRunUpdate {
                status: Some(run_status),
                partial_text_buffer: Some(summary_text.clone()),
                cost_micros: Some(cost_micros),
                error_key: Some(err_key),
                ..AgentRunUpdate::default()
            },
        ) {
            Ok(run) => emit(events_tx, EngineEvent::RunStateChanged { run }),
            Err(err) => tracing::warn!(
                key = err.key.as_key(),
                run_id = id,
                "failed to finalize child subagent run record"
            ),
        }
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
