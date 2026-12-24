//! Shared subagent runtime helpers: worktree lifecycle, profile/config resolution,
//! and resumed worker spawning for `ControlCtx::continue_run`.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Instant;

use bistre_protocol::{
    AgentRunRecord, BistreResult, EngineEvent, MoneyMicros, NodeRecord, ProviderProfile, ThreadMode,
};
use bistre_storage::{AgentRunUpdate, StorageHandle};
use serde_json::Value;
use tokio::sync::broadcast;
use uuid::Uuid;

use crate::agent::agent_tools::ActiveToolCatalog;
use crate::agent::delegate::{HelperConfig, HelperContext, HelperRunOutcome, build_child_catalog};
use crate::agent::subagent::journal::{HelperFinishMeta, finish_helper_run_record};
use crate::agent::subagent::profiles::{
    ChildCapabilities, SubagentIsolation, SubagentProfile, attenuate_capabilities,
    load_subagent_profile,
};
use crate::agent::subagent::runner::Helper;
use crate::agent::subagent::scheduler::{EnvProbeStatus, HostResources};
use crate::agent::subagent::worktree::{SubagentWorktreeState, prepare_overlay_worktree};
use crate::agent::subagent::worktree_ops::{finalize_child_worktree_session, state_for};
use crate::bg_tasks::{CompletedWakeup, WakeupKind};
use crate::engine::run_machine::transitions::{apply_run_metadata_update, transition_agent_run};
use crate::engine_runs::StreamServices;
use crate::events::emit;

/// Persists an `AgentRunUpdate` and emits `RunStateChanged`, logging typed `DiagnosticKey` on error.
pub(crate) fn persist_run_state(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    sub_run_id: &str,
    patch: AgentRunUpdate,
    ctx_label: &'static str,
) {
    let res = if patch.status.is_some() {
        transition_agent_run(storage, sub_run_id, patch)
    } else {
        apply_run_metadata_update(storage, sub_run_id, patch)
    };
    match res {
        Ok(run) => emit(events_tx, EngineEvent::RunStateChanged { run }),
        Err(e) => tracing::warn!(
            key = e.key.as_key(),
            sub_run_id,
            ctx_label,
            "run update failed"
        ),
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

impl SubagentResumeEnv {
    pub(crate) fn helper_ctx<'a>(&'a self, model: &'a str) -> HelperContext<'a> {
        HelperContext {
            provider: &self.provider,
            keys: &self.keys,
            model,
            cancel_flag: &self.parent_cancel_flag,
        }
    }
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
    let (tid, pid, p_model) = scope;
    let (slug, p_depth, min_steps, initial_cost) = profile_and_depth;
    let (args, tasks) = args_and_tasks;
    let profile = load_subagent_profile(slug, catalog.workspace_root.as_deref())?;
    let p_tools: Vec<String> = catalog
        .canonical_schemas
        .iter()
        .filter_map(|s| s.get("name").and_then(Value::as_str).map(str::to_owned))
        .collect();
    let p_mode = storage.get_thread(tid)?.map_or(ThreadMode::Act, |t| t.mode);
    let caps = attenuate_capabilities(
        catalog.read_only,
        p_mode,
        catalog.trust_preset,
        &p_tools,
        p_depth,
        &profile,
    )?;
    let (tasks, handoff_ledgers) = crate::compaction::prepare_subagent_handoff(
        storage,
        tid,
        args,
        profile.blind_verifier,
        tasks,
    );
    let host = HostResources::probe_live();
    let mut system_prompt = profile.system_prompt.clone();
    if let Some(note) = services.workspace_env.unavailable_summary(pid) {
        system_prompt = format!("{system_prompt}\n\n{note}");
    }
    let effective_model = profile.model.clone().unwrap_or_else(|| p_model.to_owned());
    let tools = build_child_catalog(catalog, &caps);
    let use_worktree = !caps.read_only && profile.isolation == SubagentIsolation::Worktree;
    let cfg = HelperConfig {
        system_prompt,
        max_steps: caps.max_steps.max(min_steps.unwrap_or(0)),
        build_env: Some(services.subagent_scheduler.build_env(host)),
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
        writer_cap: host.max_concurrent_writer_worktrees(4),
        tasks,
    })
}

fn bind_worktree_root(tools: &mut ActiveToolCatalog, wt_path: &str) {
    if tools.hook_roots.is_empty() {
        tools.hook_roots = tools.workspace_roots.clone();
    }
    let wt_pb = PathBuf::from(wt_path);
    tools.workspace_root = Some(wt_pb.clone());
    tools.workspace_roots = vec![wt_pb];
}

/// Probes git availability once per parent run and prepares an isolated overlay worktree,
/// persisting `worktree_path` and `base_commit_sha` onto the child `agent_runs` record.
/// Fails closed on missing workspace root, missing `sub_run_id`, or worktree setup error.
pub(crate) async fn prepare_child_worktree_session(
    infra: (
        &StorageHandle,
        &StreamServices,
        &broadcast::Sender<EngineEvent>,
    ),
    parent_run_id: &str,
    sub_run_id: Option<&str>,
    child_tools: &mut ActiveToolCatalog,
) -> BistreResult<Option<SubagentWorktreeState>> {
    let (storage, services, events_tx) = infra;
    let repo_root = child_tools
        .workspace_root
        .clone()
        .ok_or_else(|| crate::tool_spill::err_not_found("workspace_root_missing"))?;
    let srid = sub_run_id.ok_or_else(|| crate::tool_spill::err_invalid("missing_sub_run_id"))?;
    let svc = &services.workspace_env;
    if svc.lookup(parent_run_id, "git").is_none() {
        let st = if tokio::fs::symlink_metadata(repo_root.join(".git"))
            .await
            .is_ok()
        {
            EnvProbeStatus::Available
        } else {
            EnvProbeStatus::Unavailable("not_a_git_repo".into())
        };
        svc.record(parent_run_id, "git", st);
    }
    let state = prepare_overlay_worktree(&repo_root, &services.data_dir, srid)
        .await
        .inspect_err(|e| {
            tracing::warn!(
                key = e.key.as_key(),
                sub_run_id = srid,
                "overlay worktree failed"
            );
        })?;
    bind_worktree_root(child_tools, &state.worktree_path);
    let patch = AgentRunUpdate {
        worktree_path: Some(Some(state.worktree_path.clone())),
        base_commit_sha: Some(Some(state.base_commit_sha.clone())),
        worktree_owner: Some(Some("subagent".to_owned())),
        ..AgentRunUpdate::default()
    };
    persist_run_state(storage, events_tx, srid, patch, "persist_worktree_meta");
    Ok(Some(state))
}

pub(crate) type Infra<'a> = (
    &'a Arc<StorageHandle>,
    &'a StreamServices,
    &'a broadcast::Sender<EngineEvent>,
);

/// Cancel-aware acquisition of a workspace-scoped writer semaphore permit.
pub(crate) async fn acquire_writer_permit(
    semaphore: Option<Arc<tokio::sync::Semaphore>>,
    cancel_flag: &Arc<AtomicBool>,
) -> BistreResult<Option<tokio::sync::OwnedSemaphorePermit>> {
    let Some(sem) = semaphore else {
        return Ok(None);
    };
    if cancel_flag.load(Ordering::SeqCst) {
        return Err(crate::agent::subagent::runner::cancelled());
    }
    tokio::select! {
        res = sem.acquire_owned() => {
            let permit = res.map_err(|_| crate::tool_spill::err_internal("writer_semaphore_closed"))?;
            if cancel_flag.load(Ordering::SeqCst) {
                return Err(crate::agent::subagent::runner::cancelled());
            }
            Ok(Some(permit))
        }
        () = crate::providers::until_cancelled(cancel_flag) => {
            Err(crate::agent::subagent::runner::cancelled())
        }
    }
}

async fn complete_worktree_helper(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    sub_run_id: Option<&str>,
    cancel_flag: &AtomicBool,
    wt: Option<&SubagentWorktreeState>,
    mut out: HelperRunOutcome,
) -> (
    HelperRunOutcome,
    bistre_protocol::BackgroundTaskStatus,
    String,
) {
    let status_override =
        finalize_child_worktree_session(storage, events_tx, sub_run_id, wt, &mut out).await;
    let meta = HelperFinishMeta {
        cancelled: cancel_flag.load(Ordering::SeqCst),
        child_stopped: out.child_stopped,
        status_override,
        cost_micros: out.total_cost,
    };
    let (bg_st, summary) =
        finish_helper_run_record(storage, events_tx, sub_run_id, &out.result, meta);
    (out, bg_st, summary)
}

/// Runs one fresh helper task inside an optional writer semaphore and isolated worktree,
/// finishing its run record and returning `(outcome, bg_status, summary)`.
pub(crate) async fn run_worktree_helper_task(
    infra: Infra<'_>,
    ctx: &HelperContext<'_>,
    tools_cfg: (
        ActiveToolCatalog,
        HelperConfig,
        Option<Arc<tokio::sync::Semaphore>>,
    ),
    ids: (&str, &str, Option<&str>, usize, bool, &str),
) -> (
    HelperRunOutcome,
    bistre_protocol::BackgroundTaskStatus,
    String,
) {
    let ((st, svc, tx), (mut tools, cfg, sem), (tid, pid, srid, idx, use_wt, task)) =
        (infra, tools_cfg, ids);
    let init_cost = cfg.initial_cost;
    let res: BistreResult<_> = async {
        let _permit = acquire_writer_permit(sem, ctx.cancel_flag).await?;
        let wt = if use_wt {
            prepare_child_worktree_session((st, svc, tx), pid, srid, &mut tools).await?
        } else {
            None
        };
        let out = make_helper(infra, ctx, &tools, cfg, (tid, pid, srid, idx))
            .run_task(task)
            .await;
        Ok((out, wt))
    }
    .await;
    let (out, wt) = res.unwrap_or_else(|err| (HelperRunOutcome::err(err, init_cost), None));
    complete_worktree_helper(st, tx, srid, ctx.cancel_flag, wt.as_ref(), out).await
}

pub(crate) fn writer_semaphore_for(
    services: &StreamServices,
    catalog: &ActiveToolCatalog,
    needed: bool,
    cap: usize,
) -> Option<Arc<tokio::sync::Semaphore>> {
    needed.then(|| {
        let ws = catalog
            .workspace_root
            .as_deref()
            .unwrap_or(&services.data_dir);
        services.subagent_scheduler.writer_semaphore(ws, cap)
    })
}

pub(crate) async fn attach_or_prepare_resume_worktree(
    env: &SubagentResumeEnv,
    run: &AgentRunRecord,
    parent_run_id: &str,
    spec: &mut ResolvedSubagentSpec,
) -> BistreResult<Option<SubagentWorktreeState>> {
    if let Some(wt_path) = run
        .worktree_path
        .as_deref()
        .map(str::trim)
        .filter(|p| !p.is_empty())
        && tokio::fs::metadata(wt_path).await.is_ok_and(|m| m.is_dir())
    {
        let repo_root = env
            .catalog
            .workspace_root
            .as_ref()
            .ok_or_else(|| crate::tool_spill::err_not_found("workspace_root_missing"))?;
        let state = state_for(run, repo_root, Path::new(wt_path))?;
        bind_worktree_root(&mut spec.tools, wt_path);
        return Ok(Some(state));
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
    Ok(None)
}

fn load_resume_history(storage: &StorageHandle, sub_run_id: &str) -> Vec<NodeRecord> {
    let Ok(nodes) = storage
        .list_subagent_transcript_nodes(sub_run_id)
        .inspect_err(|e| tracing::warn!(key = e.key.as_key(), "load subagent transcript failed"))
    else {
        return Vec::new();
    };
    nodes
        .into_iter()
        .map(|n| {
            crate::events::make_node(
                (n.id, n.thread_id.as_str(), None),
                n.role,
                n.content,
                n.provider_meta_json,
                n.created_at_ms,
            )
        })
        .collect()
}

async fn run_resumed_subagent_task(
    env: SubagentResumeEnv,
    run: AgentRunRecord,
    subagent_guard: crate::bg_tasks::AsyncSubagentGuard,
) {
    let (started, st, svc, tx) = (Instant::now(), &env.storage, &env.services, &env.events_tx);
    let pid = run.parent_run_id.as_deref().unwrap_or(&run.id);
    let _env_guard = svc.workspace_env.acquire_parent_guard(pid);
    let pd = (
        run.profile_name.as_deref().unwrap_or("explore"),
        run.spawn_depth.saturating_sub(1),
        Some(run.max_steps.max(run.step_index.saturating_add(1))),
        run.cost_micros,
    );
    let spec = resolve_subagent_spec(
        st,
        svc,
        &env.catalog,
        (&run.thread_id, pid, &env.model),
        pd,
        (&Value::Null, Vec::new()),
    );
    let (out, wt) = match spec {
        Ok(mut s) => {
            let sem = writer_semaphore_for(
                svc,
                &env.catalog,
                s.use_worktree || run.worktree_path.is_some(),
                s.writer_cap,
            );
            match acquire_writer_permit(sem, &env.parent_cancel_flag).await {
                Ok(_permit) => {
                    match attach_or_prepare_resume_worktree(&env, &run, pid, &mut s).await {
                        Ok(wt) => {
                            let h_ctx = env.helper_ctx(&s.effective_model);
                            let out = make_helper(
                                (st, svc, tx),
                                &h_ctx,
                                &s.tools,
                                s.cfg,
                                (&run.thread_id, pid, Some(&run.id), 1),
                            )
                            .run_loop(load_resume_history(st, &run.id), run.step_index)
                            .await;
                            (out, wt)
                        }
                        Err(err) => (HelperRunOutcome::err(err, run.cost_micros), None),
                    }
                }
                Err(err) => (HelperRunOutcome::err(err, run.cost_micros), None),
            }
        }
        Err(err) => (HelperRunOutcome::err(err, run.cost_micros), None),
    };
    let (_, bg_st, summary) = complete_worktree_helper(
        st,
        tx,
        Some(&run.id),
        &env.parent_cancel_flag,
        wt.as_ref(),
        out,
    )
    .await;
    subagent_guard.finish_with_wakeup(subagent_wakeup(
        run.id,
        "resumed_subagent".to_owned(),
        bg_st,
        started,
        summary,
    ));
}

fn make_helper<'a>(
    infra: Infra<'a>,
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
    let (thread_id, sub_run_id) = (run.thread_id.clone(), run.id.clone());
    let registry = env.services.subagent_registry.clone();
    registry.spawn_supervised(&thread_id, &sub_run_id, async move {
        run_resumed_subagent_task(env, run, guard).await;
    });
}
