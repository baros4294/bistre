//! Shared subagent runtime helpers: worktree lifecycle, profile/config resolution,
//! and resumed worker spawning for `ControlCtx::continue_run`.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Instant;

use bistre_protocol::{
    AgentRunRecord, BistreResult, EngineEvent, MoneyMicros, NodeRecord, ProviderProfile, RunStatus,
    ThreadMode,
};
use bistre_storage::{AgentRunUpdate, StorageHandle};
use serde_json::Value;
use tokio::sync::broadcast;
use uuid::Uuid;

use crate::agent::agent_tools::ActiveToolCatalog;
use crate::agent::delegate::{
    HelperConfig, HelperContext, HelperRunOutcome, build_child_catalog, finish_helper_run_record,
};
use crate::agent::subagent::profiles::{
    ChildCapabilities, SubagentIsolation, SubagentProfile, attenuate_capabilities,
    load_subagent_profile,
};
use crate::agent::subagent::runner::Helper;
use crate::agent::subagent::scheduler::{EnvProbeStatus, HostResources};
use crate::agent::subagent::worktree::{
    SubagentWorktreeState, WorktreeApplyOutcome, check_worktree_diff, cleanup_subagent_worktree,
    prepare_overlay_worktree,
};
use crate::bg_tasks::{CompletedWakeup, WakeupKind};
use crate::engine_runs::StreamServices;
use crate::events::{emit, note_write};

/// Persists an `AgentRunUpdate` and emits `RunStateChanged`, logging typed `DiagnosticKey` on error.
pub(crate) fn persist_run_state(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    sub_run_id: &str,
    patch: AgentRunUpdate,
    ctx_label: &'static str,
) {
    match storage.update_agent_run(sub_run_id.to_owned(), patch) {
        Ok(run) => emit(events_tx, EngineEvent::RunStateChanged { run }),
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                sub_run_id,
                ctx_label,
                "run update failed"
            );
        }
    }
}

/// Execution environment needed to spawn a resumed subagent worker from `ControlCtx::continue_run`.
#[derive(Clone)]
pub(crate) struct SubagentResumeEnv {
    pub(crate) storage: Arc<StorageHandle>,
    pub(crate) services: StreamServices,
    pub(crate) events_tx: broadcast::Sender<EngineEvent>,
    pub(crate) provider: ProviderProfile,
    pub(crate) keys: crate::credentials::KeyRing,
    pub(crate) model: String,
    pub(crate) catalog: ActiveToolCatalog,
    pub(crate) parent_cancel_flag: Arc<AtomicBool>,
}

/// Resolved profile, attenuated capabilities, child catalog, and helper config shared by
/// fresh `agent_delegate` spawns and `continue_run` resumes.
pub(crate) struct ResolvedSubagentSpec {
    pub(crate) profile: SubagentProfile,
    pub(crate) caps: ChildCapabilities,
    pub(crate) tools: ActiveToolCatalog,
    pub(crate) effective_model: String,
    pub(crate) cfg: HelperConfig,
    pub(crate) use_worktree: bool,
    pub(crate) writer_cap: usize,
    pub(crate) tasks: Vec<String>,
}

/// Resolves profile, attenuated capabilities, build env, unavailable summary, and handoff ledgers.
pub(crate) fn resolve_subagent_spec(
    storage: &StorageHandle,
    services: &StreamServices,
    catalog: &ActiveToolCatalog,
    scope: (&str, &str, &str),
    profile_and_depth: (&str, u32, Option<u32>, MoneyMicros),
    args_and_tasks: (&Value, Vec<String>),
) -> BistreResult<ResolvedSubagentSpec> {
    let (thread_id, parent_run_id, parent_model) = scope;
    let (profile_slug, parent_depth, min_steps, initial_cost) = profile_and_depth;
    let (args, tasks) = args_and_tasks;
    let profile = load_subagent_profile(profile_slug, catalog.workspace_root.as_deref())?;
    let parent_tools: Vec<String> = catalog
        .canonical_schemas
        .iter()
        .filter_map(|s| s.get("name").and_then(Value::as_str).map(str::to_owned))
        .collect();
    let parent_mode = storage
        .get_thread(thread_id)?
        .map_or(ThreadMode::Act, |t| t.mode);
    let caps = attenuate_capabilities(
        catalog.read_only,
        parent_mode,
        catalog.trust_preset,
        &parent_tools,
        parent_depth,
        &profile,
    )?;
    let (tasks, handoff_ledgers) = crate::compaction::prepare_subagent_handoff(
        storage,
        thread_id,
        args,
        profile.blind_verifier,
        tasks,
    );
    let host = HostResources::probe_live();
    let writer_cap = host.max_concurrent_writer_worktrees(4);
    let build_env = services.subagent_scheduler.build_env(host);
    let mut system_prompt = profile.system_prompt.clone();
    if let Some(note) = services.workspace_env.unavailable_summary(parent_run_id) {
        system_prompt = format!("{system_prompt}\n\n{note}");
    }
    let effective_model = profile
        .model
        .clone()
        .unwrap_or_else(|| parent_model.to_owned());
    let tools = build_child_catalog(catalog, &caps);
    let use_worktree = !caps.read_only && profile.isolation == SubagentIsolation::Worktree;
    let cfg = HelperConfig {
        system_prompt,
        max_steps: caps.max_steps.max(min_steps.unwrap_or(0)),
        build_env: Some(build_env),
        handoff_ledgers,
        initial_cost,
        deadline: None,
    };
    Ok(ResolvedSubagentSpec {
        profile,
        caps,
        tools,
        effective_model,
        cfg,
        use_worktree,
        writer_cap,
        tasks,
    })
}

/// Probes git availability once per parent run and prepares an isolated overlay worktree,
/// persisting `worktree_path` and `base_commit_sha` onto the child `agent_runs` record.
pub(crate) async fn prepare_child_worktree_session(
    infra: (
        &StorageHandle,
        &StreamServices,
        &broadcast::Sender<EngineEvent>,
    ),
    parent_run_id: &str,
    sub_run_id: Option<&str>,
    child_tools: &mut ActiveToolCatalog,
) -> Option<SubagentWorktreeState> {
    let (storage, services, events_tx) = infra;
    let (repo_root, srid) = (child_tools.workspace_root.clone()?, sub_run_id?);
    let svc = &services.workspace_env;
    if svc.lookup(parent_run_id, "git").is_none() {
        let git_path = repo_root.join(".git");
        let ok = tokio::task::spawn_blocking(move || std::fs::symlink_metadata(git_path))
            .await
            .is_ok_and(|res| res.is_ok());
        let st = if ok {
            EnvProbeStatus::Available
        } else {
            EnvProbeStatus::Unavailable("not_a_git_repo".into())
        };
        svc.record(parent_run_id, "git", st);
    }
    let state = match prepare_overlay_worktree(&repo_root, &services.data_dir, srid).await {
        Ok(state) => state,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                sub_run_id = srid,
                "overlay worktree failed"
            );
            return None;
        }
    };
    let wt_pb = PathBuf::from(&state.worktree_path);
    child_tools.workspace_root = Some(wt_pb.clone());
    child_tools.workspace_roots = vec![wt_pb];
    let patch = AgentRunUpdate {
        worktree_path: Some(Some(state.worktree_path.clone())),
        base_commit_sha: Some(state.base_commit_sha.clone()),
        worktree_owner: Some(Some("subagent".to_owned())),
        ..AgentRunUpdate::default()
    };
    persist_run_state(storage, events_tx, srid, patch, "persist_worktree_meta");
    Some(state)
}

/// Evaluates a finished child worktree: retains it as `ReviewPending` or `ConflictPreserved`
/// when changes exist, or cleans it up automatically on failure or empty diff.
pub(crate) async fn finalize_child_worktree_session(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    sub_run_id: Option<&str>,
    state: Option<&SubagentWorktreeState>,
    run_ok: bool,
    child_stopped: bool,
) -> Option<RunStatus> {
    let state = state.filter(|_| !child_stopped)?;
    let (src, wt) = (
        Path::new(&state.source_root),
        Path::new(&state.worktree_path),
    );
    if !run_ok {
        note_write("worktree_cleanup", cleanup_subagent_worktree(src, wt).await);
        return None;
    }
    match check_worktree_diff(state).await {
        Ok(WorktreeApplyOutcome::ConflictPreserved { unified_diff, .. }) => {
            if let Some(srid) = sub_run_id {
                let p = AgentRunUpdate {
                    status: Some(RunStatus::ConflictPreserved),
                    conflict_diff: Some(Some(unified_diff)),
                    ..AgentRunUpdate::default()
                };
                persist_run_state(storage, events_tx, srid, p, "mark_conflict_preserved");
            }
            Some(RunStatus::ConflictPreserved)
        }
        Ok(WorktreeApplyOutcome::Clean { .. }) => {
            if let Some(srid) = sub_run_id {
                let p = AgentRunUpdate {
                    conflict_diff: Some(None),
                    ..AgentRunUpdate::default()
                };
                note_write(
                    "clear_conflict_diff",
                    storage.update_agent_run(srid.to_owned(), p),
                );
            }
            Some(RunStatus::ReviewPending)
        }
        Ok(WorktreeApplyOutcome::NoChanges) => {
            note_write("worktree_cleanup", cleanup_subagent_worktree(src, wt).await);
            if let Some(srid) = sub_run_id {
                let p = AgentRunUpdate {
                    conflict_diff: Some(None),
                    ..AgentRunUpdate::default()
                };
                note_write(
                    "clear_conflict_diff",
                    storage.update_agent_run(srid.to_owned(), p),
                );
            }
            None
        }
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), "worktree diff check failed");
            None
        }
    }
}

/// Runs one fresh helper task inside an optional isolated worktree and returns `(outcome, status_override)`.
pub(crate) async fn run_worktree_helper_task(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    events_tx: &broadcast::Sender<EngineEvent>,
    ctx: &HelperContext<'_>,
    tools_cfg: (ActiveToolCatalog, HelperConfig),
    ids: (&str, &str, Option<&str>, usize, bool, &str),
) -> (HelperRunOutcome, Option<RunStatus>) {
    let (mut tools, cfg) = tools_cfg;
    let (thread_id, parent_run_id, sub_run_id, index, use_worktree, task) = ids;
    let wt_state = if use_worktree {
        prepare_child_worktree_session(
            (storage, services, events_tx),
            parent_run_id,
            sub_run_id,
            &mut tools,
        )
        .await
    } else {
        None
    };
    let ids_h = (thread_id, parent_run_id, sub_run_id, index);
    let outcome = make_helper((storage, services, events_tx), ctx, &tools, cfg, ids_h)
        .run_task(task)
        .await;
    let status_override = finalize_child_worktree_session(
        storage,
        events_tx,
        sub_run_id,
        wt_state.as_ref(),
        outcome.result.is_ok(),
        outcome.child_stopped,
    )
    .await;
    (outcome, status_override)
}

async fn attach_or_prepare_resume_worktree(
    env: &SubagentResumeEnv,
    run: &AgentRunRecord,
    parent_run_id: &str,
    spec: &mut ResolvedSubagentSpec,
) -> Option<SubagentWorktreeState> {
    if let Some(ref wt_path) = run.worktree_path
        && tokio::fs::metadata(wt_path).await.is_ok_and(|m| m.is_dir())
        && let Some(repo_root) = env.catalog.workspace_root.as_ref()
    {
        let wt_pb = PathBuf::from(wt_path);
        spec.tools.workspace_root = Some(wt_pb.clone());
        spec.tools.workspace_roots = vec![wt_pb];
        return Some(SubagentWorktreeState::new(
            &run.id,
            repo_root,
            Path::new(wt_path),
            run.base_commit_sha.clone(),
            true,
        ));
    }
    if spec.use_worktree {
        let infra = (env.storage.as_ref(), &env.services, &env.events_tx);
        return prepare_child_worktree_session(
            infra,
            parent_run_id,
            Some(&run.id),
            &mut spec.tools,
        )
        .await;
    }
    None
}

fn load_resume_history(storage: &StorageHandle, sub_run_id: &str) -> Vec<NodeRecord> {
    match storage.list_subagent_transcript_nodes(sub_run_id) {
        Ok(nodes) => nodes
            .into_iter()
            .map(|n| {
                crate::events::make_node(
                    (n.id, &n.thread_id, None),
                    n.role,
                    n.content,
                    n.provider_meta_json,
                    n.created_at_ms,
                )
            })
            .collect(),
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), "load subagent transcript failed");
            Vec::new()
        }
    }
}

async fn run_resumed_subagent_task(
    env: SubagentResumeEnv,
    run: AgentRunRecord,
    subagent_guard: crate::bg_tasks::AsyncSubagentGuard,
) {
    let started = Instant::now();
    let (st, svc, tx) = (&env.storage, &env.services, &env.events_tx);
    let parent_run_id = run.parent_run_id.as_deref().unwrap_or(&run.id);
    let profile_depth = (
        run.profile_name.as_deref().unwrap_or("explore"),
        run.spawn_depth.saturating_sub(1),
        Some(run.max_steps.max(run.step_index.saturating_add(1))),
        run.cost_micros,
    );
    let spec = resolve_subagent_spec(
        st,
        svc,
        &env.catalog,
        (&run.thread_id, parent_run_id, &env.model),
        profile_depth,
        (&Value::Null, Vec::new()),
    );
    let (res, child_stopped, total_cost, wt_state) = match spec {
        Ok(mut s) => {
            let wt = attach_or_prepare_resume_worktree(&env, &run, parent_run_id, &mut s).await;
            let history = load_resume_history(st, &run.id);
            let h_ctx = HelperContext {
                provider: &env.provider,
                keys: &env.keys,
                model: &s.effective_model,
                cancel_flag: &env.parent_cancel_flag,
            };
            let out = make_helper(
                (st, svc, tx),
                &h_ctx,
                &s.tools,
                s.cfg,
                (&run.thread_id, parent_run_id, Some(&run.id), 1),
            )
            .run_loop(history, run.step_index)
            .await;
            (out.result, out.child_stopped, out.total_cost, wt)
        }
        Err(err) => (Err(err), false, run.cost_micros, None),
    };
    let status_override = finalize_child_worktree_session(
        st,
        tx,
        Some(&run.id),
        wt_state.as_ref(),
        res.is_ok(),
        child_stopped,
    )
    .await;
    let p_cancel = env.parent_cancel_flag.load(Ordering::SeqCst);
    let (bg_status, summary) = finish_helper_run_record(
        st,
        tx,
        Some(&run.id),
        &res,
        p_cancel,
        child_stopped,
        status_override,
        total_cost,
    );
    subagent_guard.finish_with_wakeup(subagent_wakeup(
        run.id,
        "resumed_subagent".to_owned(),
        bg_status,
        started,
        summary,
    ));
}

fn make_helper<'a>(
    infra: (
        &'a Arc<StorageHandle>,
        &'a StreamServices,
        &'a broadcast::Sender<EngineEvent>,
    ),
    ctx: &'a HelperContext<'a>,
    tools: &'a ActiveToolCatalog,
    cfg: HelperConfig,
    ids: (&'a str, &'a str, Option<&'a str>, usize),
) -> Helper<'a> {
    Helper {
        storage: infra.0,
        services: infra.1,
        events_tx: infra.2,
        ctx,
        tools,
        cfg,
        thread_id: ids.0,
        run_id: ids.1,
        sub_run_id: ids.2,
        child_run_id: Uuid::now_v7().to_string(),
        index: ids.3,
    }
}

pub(crate) fn subagent_wakeup(
    id: String,
    label: String,
    status: bistre_protocol::BackgroundTaskStatus,
    started: Instant,
    output_tail: String,
) -> CompletedWakeup {
    CompletedWakeup {
        kind: WakeupKind::Subagent,
        id,
        label,
        status,
        exit_code: None,
        duration_ms: i64::try_from(started.elapsed().as_millis()).unwrap_or(i64::MAX),
        output_tail,
        overflow_path: None,
    }
}

pub(crate) fn spawn_resumed_subagent(env: SubagentResumeEnv, run: AgentRunRecord) {
    let guard = env
        .services
        .bg_tasks
        .track_async_subagent_start(&run.thread_id);
    tokio::spawn(run_resumed_subagent_task(env, run, guard));
}
