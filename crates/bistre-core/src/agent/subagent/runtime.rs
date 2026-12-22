//! Shared subagent runtime helpers: worktree lifecycle, approval broker routing for
//! Tier-1/Tier-2 worker tools, and resumed worker spawning for `ControlCtx::continue_run`.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Instant;

use bistre_protocol::{
    AgentRunRecord, BistreError, BistreResult, DiagnosticKey, EngineEvent, MoneyMicros, NodeRecord,
    ProviderProfile, RunStatus, SubagentControlAction, SubagentControlRequest, ThreadMode,
    ToolRiskTier,
};
use bistre_storage::{AgentRunUpdate, StorageHandle};
use serde_json::Value;
use tokio::sync::broadcast;
use uuid::Uuid;

use crate::agent::agent_tools::ActiveToolCatalog;
use crate::agent::delegate::{
    HelperConfig, HelperContext, build_child_catalog, finish_helper_run_record,
};
use crate::agent::subagent::profiles::{
    ChildCapabilities, SubagentIsolation, SubagentProfile, attenuate_capabilities,
    load_subagent_profile,
};
use crate::agent::subagent::runner::run_helper_with_history;
use crate::agent::subagent::scheduler::{EnvProbeStatus, HostResources};
use crate::agent::subagent::worktree::{
    SubagentWorktreeState, WorktreeApplyOutcome, apply_worktree_diff, cleanup_subagent_worktree,
    prepare_overlay_worktree,
};
use crate::bg_tasks::{CompletedWakeup, WakeupKind};
use crate::engine_runs::StreamServices;
use crate::events::{emit, note_write};
use crate::tools::ToolExecutionOutput;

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
    pub(crate) fn for_helper(
        storage: &Arc<StorageHandle>,
        services: &StreamServices,
        events_tx: &broadcast::Sender<EngineEvent>,
        helper: &HelperContext<'_>,
        catalog: &ActiveToolCatalog,
    ) -> Self {
        Self {
            storage: Arc::clone(storage),
            services: services.clone(),
            events_tx: events_tx.clone(),
            provider: helper.provider.clone(),
            keys: helper.keys.clone(),
            model: helper.model.to_owned(),
            catalog: catalog.clone(),
            parent_cancel_flag: Arc::clone(helper.cancel_flag),
        }
    }
}

/// Probes git availability once per parent run and prepares an isolated overlay worktree,
/// persisting `worktree_path` and `base_commit_sha` onto the child `agent_runs` record.
pub(crate) async fn prepare_child_worktree_session(
    storage: &StorageHandle,
    services: &StreamServices,
    events_tx: &broadcast::Sender<EngineEvent>,
    parent_run_id: &str,
    sub_run_id: Option<&str>,
    child_tools: &mut ActiveToolCatalog,
) -> Option<SubagentWorktreeState> {
    let repo_root = child_tools.workspace_root.clone()?;
    let srid = sub_run_id?;
    if services
        .workspace_env
        .lookup(parent_run_id, "git")
        .is_none()
    {
        let git_path = repo_root.join(".git");
        let has_git = tokio::task::spawn_blocking(move || std::fs::symlink_metadata(git_path))
            .await
            .is_ok_and(|res| res.is_ok());
        let status = if has_git {
            EnvProbeStatus::Available
        } else {
            EnvProbeStatus::Unavailable("not_a_git_repo".into())
        };
        services.workspace_env.record(parent_run_id, "git", status);
    }
    let state = match prepare_overlay_worktree(&repo_root, &services.data_dir, srid).await {
        Ok(state) => state,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                sub_run_id = srid,
                "prepare_overlay_worktree failed"
            );
            return None;
        }
    };
    let wt_pb = PathBuf::from(&state.worktree_path);
    child_tools.workspace_root = Some(wt_pb.clone());
    child_tools.workspace_roots = vec![wt_pb];
    match storage.update_agent_run(
        srid.to_owned(),
        AgentRunUpdate {
            worktree_path: Some(Some(state.worktree_path.clone())),
            base_commit_sha: Some(state.base_commit_sha.clone()),
            worktree_owner: Some(Some("subagent".to_owned())),
            ..AgentRunUpdate::default()
        },
    ) {
        Ok(run) => emit(events_tx, EngineEvent::RunStateChanged { run }),
        Err(err) => tracing::warn!(
            key = err.key.as_key(),
            sub_run_id = srid,
            "persist worktree metadata failed"
        ),
    }
    Some(state)
}

/// Applies or cleans up a child's isolated worktree after execution.
/// Returns `true` when a merge conflict was preserved (`RunStatus::ConflictPreserved`).
pub(crate) async fn finalize_child_worktree_session(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    sub_run_id: Option<&str>,
    state: &SubagentWorktreeState,
    run_ok: bool,
    child_stopped: bool,
) -> bool {
    let src_root = Path::new(&state.source_root);
    let wt_path = Path::new(&state.worktree_path);
    if child_stopped {
        // Preserve stopped worktrees so `continue_run` can resume edits cleanly.
        return false;
    }
    if !run_ok {
        if let Err(err) = cleanup_subagent_worktree(src_root, wt_path).await {
            tracing::warn!(key = err.key.as_key(), "worktree cleanup failed");
        }
        return false;
    }
    match apply_worktree_diff(state).await {
        Ok(WorktreeApplyOutcome::ConflictPreserved { unified_diff, .. }) => {
            if let Some(srid) = sub_run_id {
                match storage.update_agent_run(
                    srid.to_owned(),
                    AgentRunUpdate {
                        status: Some(RunStatus::ConflictPreserved),
                        conflict_diff: Some(Some(unified_diff)),
                        ..AgentRunUpdate::default()
                    },
                ) {
                    Ok(run) => emit(events_tx, EngineEvent::RunStateChanged { run }),
                    Err(err) => tracing::warn!(
                        key = err.key.as_key(),
                        sub_run_id = srid,
                        "mark conflict_preserved failed"
                    ),
                }
            }
            true
        }
        Ok(WorktreeApplyOutcome::Clean { .. } | WorktreeApplyOutcome::NoChanges) => {
            if let Err(err) = cleanup_subagent_worktree(src_root, wt_path).await {
                tracing::warn!(key = err.key.as_key(), "worktree cleanup failed");
            }
            if let Some(srid) = sub_run_id {
                note_write(
                    "clear_conflict_diff",
                    storage.update_agent_run(
                        srid.to_owned(),
                        AgentRunUpdate {
                            conflict_diff: Some(None),
                            ..AgentRunUpdate::default()
                        },
                    ),
                );
            }
            false
        }
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), "worktree apply failed");
            false
        }
    }
}

/// Dispatches the parent-agent `subagent_control` tool call, attaching `SubagentResumeEnv` on Continue.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit storage, services, events, helper context, catalog, caller identity, and args."
)]
pub(crate) fn dispatch_subagent_control_tool(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    events_tx: &broadcast::Sender<EngineEvent>,
    helper: &HelperContext<'_>,
    catalog: &ActiveToolCatalog,
    thread_id: &str,
    run_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let req: SubagentControlRequest = serde_json::from_value(args.clone()).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_subagent_control")
    })?;
    let resume_env = (req.action == SubagentControlAction::Continue)
        .then(|| SubagentResumeEnv::for_helper(storage, services, events_tx, helper, catalog));
    let res = crate::agent::subagent::control::control_subagent(
        storage,
        events_tx,
        &services.subagent_registry,
        &services.bg_tasks,
        resume_env,
        crate::agent::subagent::control::ControlActor::Parent { thread_id, run_id },
        &req,
    )?;
    let out_text = serde_json::to_string_pretty(&res).unwrap_or_else(|_| res.message.clone());
    Ok(ToolExecutionOutput {
        tool_name: "subagent_control".to_owned(),
        risk_tier: ToolRiskTier::Tier1ReversibleEdit,
        ok: res.ok,
        summary: res.message,
        output_text: out_text,
        diff_text: None,
        checkpoint_id: None,
        duration_ms: 0,
        media_attachments: Vec::new(),
    })
}

struct ResumedRunFinish {
    sub_run_id: String,
    started: Instant,
    subagent_guard: crate::bg_tasks::AsyncSubagentGuard,
}

async fn finish_resumed_run(
    env: &SubagentResumeEnv,
    wt_state: Option<&SubagentWorktreeState>,
    res: &BistreResult<String>,
    child_stopped: bool,
    cost_micros: MoneyMicros,
    finish: ResumedRunFinish,
) {
    let conflict_preserved = if let Some(state) = wt_state {
        finalize_child_worktree_session(
            &env.storage,
            &env.events_tx,
            Some(&finish.sub_run_id),
            state,
            res.is_ok(),
            child_stopped,
        )
        .await
    } else {
        false
    };
    let parent_cancelled = env.parent_cancel_flag.load(Ordering::SeqCst);
    let (bg_status, summary_text) = finish_helper_run_record(
        &env.storage,
        &env.events_tx,
        Some(&finish.sub_run_id),
        res,
        parent_cancelled,
        child_stopped,
        conflict_preserved,
        cost_micros,
    );
    finish.subagent_guard.finish_with_wakeup(CompletedWakeup {
        kind: WakeupKind::Subagent,
        id: finish.sub_run_id,
        label: "resumed_subagent".to_owned(),
        status: bg_status,
        exit_code: None,
        duration_ms: i64::try_from(finish.started.elapsed().as_millis()).unwrap_or(i64::MAX),
        output_tail: summary_text,
        overflow_path: None,
    });
}

fn resolve_resume_profile_and_caps(
    env: &SubagentResumeEnv,
    run: &AgentRunRecord,
) -> BistreResult<(SubagentProfile, ChildCapabilities)> {
    let profile_slug = run.profile_name.as_deref().unwrap_or("explore");
    let profile = load_subagent_profile(profile_slug, env.catalog.workspace_root.as_deref())?;
    let parent_tool_names: Vec<String> = env
        .catalog
        .canonical_schemas
        .iter()
        .filter_map(|s| s.get("name").and_then(Value::as_str).map(str::to_owned))
        .collect();
    let parent_mode = match env.storage.get_thread(&run.thread_id) {
        Ok(t) => t.map_or(ThreadMode::Act, |t| t.mode),
        Err(e) => {
            tracing::warn!(key = e.key.as_key(), "read thread mode failed");
            ThreadMode::Act
        }
    };
    let caps = attenuate_capabilities(
        env.catalog.read_only,
        parent_mode,
        env.catalog.trust_preset,
        &parent_tool_names,
        run.spawn_depth.saturating_sub(1),
        &profile,
    )?;
    Ok((profile, caps))
}

async fn attach_or_prepare_resume_worktree(
    env: &SubagentResumeEnv,
    run: &AgentRunRecord,
    parent_run_id: &str,
    use_worktree: bool,
    child_tools: &mut ActiveToolCatalog,
) -> Option<SubagentWorktreeState> {
    if let Some(ref wt_path) = run.worktree_path
        && tokio::fs::metadata(wt_path).await.is_ok_and(|m| m.is_dir())
        && let Some(repo_root) = env.catalog.workspace_root.as_ref()
    {
        let wt_pb = PathBuf::from(wt_path);
        child_tools.workspace_root = Some(wt_pb.clone());
        child_tools.workspace_roots = vec![wt_pb];
        return Some(SubagentWorktreeState {
            sub_run_id: run.id.clone(),
            source_root: repo_root.display().to_string(),
            worktree_path: wt_path.clone(),
            base_commit_sha: run.base_commit_sha.clone(),
            used_git_worktree: true,
        });
    }
    if use_worktree {
        return prepare_child_worktree_session(
            &env.storage,
            &env.services,
            &env.events_tx,
            parent_run_id,
            Some(&run.id),
            child_tools,
        )
        .await;
    }
    None
}

fn load_resume_history(storage: &StorageHandle, sub_run_id: &str) -> Vec<NodeRecord> {
    storage
        .list_subagent_transcript_nodes(sub_run_id)
        .unwrap_or_else(|err| {
            tracing::warn!(key = err.key.as_key(), "load subagent transcript failed");
            Vec::new()
        })
        .into_iter()
        .map(|n| NodeRecord {
            id: n.id,
            thread_id: n.thread_id,
            parent_id: None,
            role: n.role,
            content: n.content,
            provider_meta_json: n.provider_meta_json,
            created_at_ms: n.created_at_ms,
        })
        .collect()
}

fn build_resume_helper_config(
    env: &SubagentResumeEnv,
    run: &AgentRunRecord,
    parent_run_id: &str,
    profile: SubagentProfile,
    caps: &ChildCapabilities,
) -> (String, HelperConfig) {
    let build_env = env
        .services
        .subagent_scheduler
        .build_env(HostResources::probe_live());
    let mut system_prompt = profile.system_prompt;
    if let Some(note) = env
        .services
        .workspace_env
        .unavailable_summary(parent_run_id)
    {
        system_prompt.push_str("\n\n");
        system_prompt.push_str(&note);
    }
    let effective_model = profile.model.unwrap_or_else(|| env.model.clone());
    let max_steps = run
        .max_steps
        .max(caps.max_steps)
        .max(run.step_index.saturating_add(1));
    let (_, handoff_ledgers) = crate::compaction::prepare_subagent_handoff(
        &env.storage,
        &run.thread_id,
        &Value::Null,
        profile.blind_verifier,
        Vec::new(),
    );
    let cfg = HelperConfig {
        system_prompt,
        max_steps,
        build_env: Some(build_env),
        handoff_ledgers,
        initial_cost: run.cost_micros,
        deadline: None,
    };
    (effective_model, cfg)
}

async fn run_resumed_subagent_task(
    env: SubagentResumeEnv,
    run: AgentRunRecord,
    subagent_guard: crate::bg_tasks::AsyncSubagentGuard,
) {
    let started = Instant::now();
    let sub_run_id = run.id.clone();
    let parent_run_id = run.parent_run_id.clone().unwrap_or_else(|| run.id.clone());
    let (profile, caps) = match resolve_resume_profile_and_caps(&env, &run) {
        Ok(pair) => pair,
        Err(err) => {
            finish_resumed_run(
                &env,
                None,
                &Err(err),
                false,
                run.cost_micros,
                ResumedRunFinish {
                    sub_run_id,
                    started,
                    subagent_guard,
                },
            )
            .await;
            return;
        }
    };

    let mut child_tools = build_child_catalog(&env.catalog, &caps);
    let use_worktree = !caps.read_only && profile.isolation == SubagentIsolation::Worktree;
    let wt_state = attach_or_prepare_resume_worktree(
        &env,
        &run,
        &parent_run_id,
        use_worktree,
        &mut child_tools,
    )
    .await;
    let history = load_resume_history(&env.storage, &sub_run_id);
    let (effective_model, cfg) =
        build_resume_helper_config(&env, &run, &parent_run_id, profile, &caps);
    let h_ctx = HelperContext {
        provider: &env.provider,
        keys: &env.keys,
        model: &effective_model,
        cancel_flag: &env.parent_cancel_flag,
    };
    let outcome = run_helper_with_history(
        &env.storage,
        &env.services,
        &env.events_tx,
        &h_ctx,
        &child_tools,
        &run.thread_id,
        &parent_run_id,
        Some(&sub_run_id),
        Uuid::now_v7().to_string(),
        1,
        cfg,
        history,
        run.step_index,
    )
    .await;
    finish_resumed_run(
        &env,
        wt_state.as_ref(),
        &outcome.result,
        outcome.child_stopped,
        outcome.total_cost,
        ResumedRunFinish {
            sub_run_id,
            started,
            subagent_guard,
        },
    )
    .await;
}

pub(crate) fn spawn_resumed_subagent(env: SubagentResumeEnv, run: AgentRunRecord) {
    let subagent_guard = env
        .services
        .bg_tasks
        .track_async_subagent_start(&run.thread_id);
    tokio::spawn(run_resumed_subagent_task(env, run, subagent_guard));
}
