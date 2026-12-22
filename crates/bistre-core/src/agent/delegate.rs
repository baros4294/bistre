//! `agent_delegate`: up to [`MAX_HELPERS`] read-only helper agents that look into the workspace
//! in parallel and report back a capped summary (Spec 04).
//!
//! A helper is a short in-memory conversation on the run's own provider and model. It sees only
//! the read tools the run itself may use (`read`, `grep`, `glob`, `fs_list`), never writes,
//! never asks for approval, and never starts another helper. Every request is reserved in the
//! Wallet Shield like the run's own, and the run's Stop ends every helper.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Instant;

use bistre_protocol::{
    BackgroundTaskStatus, BistreError, BistreResult, DiagnosticKey, EngineEvent, GenerationParams,
    MoneyMicros, NodeRecord, NodeRole, ProviderProfile, RunStatus, ThreadMode, ToolRiskTier,
    UnattendedPolicy,
};
use bistre_storage::{AgentRunUpdate, CreateAgentRunParams, StorageHandle};
use serde_json::{Value, json};
use tokio::sync::broadcast;
use uuid::Uuid;

use crate::agent_tools::ActiveToolCatalog;
use crate::bg_tasks::{CompletedWakeup, WakeupKind};
use crate::engine::run_machine::{
    AgentRunMachine, RunEvent, RunKind, RunMachineConfig, RunMachineState, StreamHopResult,
    ToolBatchResult, llm_step_idempotency_key,
    transitions::{apply_run_metadata_update, transition_agent_run},
};
use crate::engine_runs::StreamServices;
use crate::events::{emit, note_write};
use crate::replay_policy::StoredToolResult;
use crate::subagents::{cap_subagent_summary, format_helper_results};
use crate::tools::ToolExecutionOutput;

/// Most helpers one call starts.
pub(crate) const MAX_HELPERS: usize = 3;
/// Most model requests one helper sends.
const MAX_HELPER_STEPS: u32 = 8;
/// The only tools a helper may call.
const HELPER_TOOLS: [&str; 4] = ["fs_list", "glob", "grep", "read"];
const MAX_TASK_CHARS: usize = 4_000;

const HELPER_PROMPT: &str = "You are a read-only helper working for another agent. Investigate \
the task below in the workspace using only the tools you have. You cannot change files. When \
you are done, reply with a short, factual summary of what you found, naming the files and \
lines that matter. Do not ask questions; nobody will answer them.";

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
            "Start up to {MAX_HELPERS} read-only helper agents in parallel. Each looks into the workspace for one task and returns a short summary. Use it to research several places at once."
        ),
        "parameters": {
            "type": "object",
            "properties": {
                "tasks": {
                    "type": "array",
                    "items": { "type": "string" },
                    "description": "One self-contained instruction per helper."
                },
                "background": {
                    "type": "boolean",
                    "description": "When true, launch helpers asynchronously and wake up automatically with their summaries when they finish."
                }
            },
            "required": ["tasks"]
        }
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
    let profile = crate::agent::subagent::profiles::load_subagent_profile(
        profile_slug,
        catalog.workspace_root.as_deref(),
    )?;
    let parent_tool_names: Vec<String> = catalog
        .canonical_schemas
        .iter()
        .filter_map(|s| s.get("name").and_then(Value::as_str).map(str::to_owned))
        .collect();
    let parent_mode = storage
        .get_thread(thread_id)?
        .map_or(ThreadMode::Act, |t| t.mode);
    let parent_depth = storage.get_agent_run(run_id)?.map_or(0, |r| r.spawn_depth);
    let caps = crate::agent::subagent::profiles::attenuate_capabilities(
        catalog.read_only,
        parent_mode,
        catalog.trust_preset,
        &parent_tool_names,
        parent_depth,
        &profile,
    )?;
    let tasks: Vec<String> = if profile.blind_verifier {
        tasks
            .into_iter()
            .map(|t| crate::agent::subagent::profiles::sanitize_blind_verifier_prompt(&t, &[]))
            .collect()
    } else {
        tasks
    };
    let host_resources = crate::agent::subagent::scheduler::HostResources::probe_live();
    let _writer_cap = host_resources.max_concurrent_writer_worktrees(4);
    let _build_env = services.subagent_scheduler.build_env(host_resources);
    let env_note = services.workspace_env.unavailable_summary(run_id);
    if let Some(note) = env_note.as_deref() {
        tracing::debug!(run_id, note, "workspace env negative-cache note");
    }
    let tools = ActiveToolCatalog {
        canonical_schemas: catalog
            .canonical_schemas
            .iter()
            .filter(|s| {
                s.get("name").and_then(Value::as_str).is_some_and(|n| {
                    HELPER_TOOLS.contains(&n) || caps.allowed_tools.iter().any(|a| a == n)
                })
            })
            .cloned()
            .collect(),
        workspace_roots: catalog.workspace_roots.clone(),
        workspace_root: catalog.workspace_root.clone(),
        read_only: caps.read_only,
        ..ActiveToolCatalog::default()
    };

    if background {
        return Ok(launch_background_helpers(
            storage, services, events_tx, &tools, ctx, thread_id, run_id, tasks, started,
        ));
    }

    let sub_run_ids: Vec<Option<String>> = tasks
        .iter()
        .map(|t| start_helper_run_record(storage, events_tx, thread_id, run_id, t))
        .collect();
    let use_worktree = !caps.read_only
        && profile.isolation == crate::agent::subagent::profiles::SubagentIsolation::Worktree;
    if use_worktree
        && let Some(repo_root) = tools.workspace_root.as_deref()
        && services.workspace_env.lookup(run_id, "git").is_none()
    {
        let git_path = repo_root.join(".git");
        let has_git = tokio::task::spawn_blocking(move || std::fs::symlink_metadata(git_path))
            .await
            .is_ok_and(|res| res.is_ok());
        let status = if has_git {
            crate::agent::subagent::scheduler::EnvProbeStatus::Available
        } else {
            crate::agent::subagent::scheduler::EnvProbeStatus::Unavailable("not_a_git_repo".into())
        };
        services.workspace_env.record(run_id, "git", status);
    }
    let runs = tasks
        .iter()
        .zip(sub_run_ids.iter())
        .enumerate()
        .map(|(index, (task, sub_rid))| {
            let tools_base = tools.clone();
            async move {
                let mut child_tools = tools_base;
                let mut wt_state = None;
                if use_worktree
                    && let Some(repo_root) = child_tools.workspace_root.as_deref()
                    && let Some(srid) = sub_rid.as_deref()
                    && let Ok(state) = crate::agent::subagent::worktree::prepare_overlay_worktree(
                        repo_root,
                        &services.data_dir,
                        srid,
                    )
                    .await
                {
                    let wt_pb = std::path::PathBuf::from(&state.worktree_path);
                    child_tools.workspace_root = Some(wt_pb.clone());
                    child_tools.workspace_roots = vec![wt_pb];
                    wt_state = Some(state);
                }
                let helper = Helper {
                    storage,
                    services,
                    events_tx,
                    ctx,
                    tools: &child_tools,
                    thread_id,
                    run_id,
                    sub_run_id: sub_rid.as_deref(),
                    child_run_id: Uuid::now_v7().to_string(),
                    index: index + 1,
                };
                let res = helper.run(task).await;
                let mut conflict_preserved = false;
                if let Some(state) = wt_state {
                    let src_root = std::path::Path::new(&state.source_root);
                    let wt_path = std::path::Path::new(&state.worktree_path);
                    if res.is_ok() {
                        match crate::agent::subagent::worktree::apply_worktree_diff(&state).await {
                            Ok(
                                crate::agent::subagent::worktree::WorktreeApplyOutcome::ConflictPreserved { .. },
                            ) => {
                                conflict_preserved = true;
                                if let Some(srid) = sub_rid.as_deref()
                                    && let Err(err) = transition_agent_run(
                                        storage,
                                        srid,
                                        AgentRunUpdate {
                                            status: Some(RunStatus::ConflictPreserved),
                                            ..AgentRunUpdate::default()
                                        },
                                    )
                                {
                                    tracing::warn!(
                                        key = err.key.as_key(),
                                        sub_run_id = srid,
                                        "failed to mark conflict_preserved"
                                    );
                                }
                            }
                            Ok(_) => {
                                if let Err(err) =
                                    crate::agent::subagent::worktree::cleanup_subagent_worktree(
                                        src_root, wt_path,
                                    )
                                    .await
                                {
                                    tracing::warn!(key = err.key.as_key(), "worktree cleanup failed");
                                }
                            }
                            Err(err) => {
                                tracing::warn!(key = err.key.as_key(), "worktree apply failed");
                            }
                        }
                    } else if let Err(err) =
                        crate::agent::subagent::worktree::cleanup_subagent_worktree(
                            src_root, wt_path,
                        )
                        .await
                    {
                        tracing::warn!(key = err.key.as_key(), "worktree cleanup failed");
                    }
                }
                let final_cost = helper.accumulated_cost();
                finish_helper_run_record(
                    storage,
                    events_tx,
                    sub_rid.as_deref(),
                    &res,
                    HelperFinishMeta {
                        cancelled: ctx.cancel_flag.load(Ordering::SeqCst),
                        conflict_preserved,
                        cost_micros: final_cost,
                    },
                );
                res
            }
        });
    let results = join_in_order(runs).await;
    services.workspace_env.clear_parent(run_id);
    let (any_ok, text) =
        format_helper_results(&tasks, results, ctx.cancel_flag.load(Ordering::SeqCst));
    Ok(ToolExecutionOutput {
        tool_name: "agent_delegate".to_owned(),
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        ok: any_ok,
        summary: format!("{} helpers reported", tasks.len()),
        output_text: text,
        diff_text: None,
        checkpoint_id: None,
        duration_ms: i64::try_from(started.elapsed().as_millis()).unwrap_or(i64::MAX),
        media_attachments: Vec::new(),
    })
}

#[expect(
    clippy::too_many_arguments,
    reason = "Clones immutable run context into detached background helper tasks."
)]
fn launch_background_helpers(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    events_tx: &broadcast::Sender<EngineEvent>,
    tools: &ActiveToolCatalog,
    ctx: &HelperContext<'_>,
    thread_id: &str,
    run_id: &str,
    tasks: Vec<String>,
    started: Instant,
) -> ToolExecutionOutput {
    let mut lines = Vec::with_capacity(tasks.len());
    for (index, task) in tasks.into_iter().enumerate() {
        // R2-S3 + A-037: register notifier & RAII active_subagents guard BEFORE persisting or spawning.
        let subagent_guard = services.bg_tasks.track_async_subagent_start(thread_id);
        let sub_run_id = start_helper_run_record(storage, events_tx, thread_id, run_id, &task);
        let title: String = task.chars().take(72).collect();
        let storage_c = Arc::clone(storage);
        let services_c = services.clone();
        let events_c = events_tx.clone();
        let tools_c = tools.clone();
        let provider_c = ctx.provider.clone();
        let keys_c = ctx.keys.clone();
        let model_c = ctx.model.to_owned();
        let cancel_c = Arc::clone(ctx.cancel_flag);
        let tid_c = thread_id.to_owned();
        let parent_rid = run_id.to_owned();
        let sub_rid = sub_run_id.clone();
        let label_c = title.clone();
        tokio::spawn(async move {
            let h_started = Instant::now();
            let h_ctx = HelperContext {
                provider: &provider_c,
                keys: &keys_c,
                model: &model_c,
                cancel_flag: &cancel_c,
            };
            let helper = Helper {
                storage: &storage_c,
                services: &services_c,
                events_tx: &events_c,
                ctx: &h_ctx,
                tools: &tools_c,
                thread_id: &tid_c,
                run_id: &parent_rid,
                sub_run_id: sub_rid.as_deref(),
                child_run_id: Uuid::now_v7().to_string(),
                index: index + 1,
            };
            let res = helper.run(&task).await;
            let final_cost = helper.accumulated_cost();
            let (status, summary_text) = finish_helper_run_record(
                &storage_c,
                &events_c,
                sub_rid.as_deref(),
                &res,
                HelperFinishMeta {
                    cancelled: cancel_c.load(Ordering::SeqCst),
                    conflict_preserved: false,
                    cost_micros: final_cost,
                },
            );
            subagent_guard.finish_with_wakeup(CompletedWakeup {
                kind: WakeupKind::Subagent,
                id: sub_rid.unwrap_or_else(|| format!("helper_{}", index + 1)),
                label: label_c,
                status,
                exit_code: None,
                duration_ms: i64::try_from(h_started.elapsed().as_millis()).unwrap_or(i64::MAX),
                output_tail: summary_text,
                overflow_path: None,
            });
        });
        lines.push(format!(
            "- {} ({title})",
            sub_run_id.unwrap_or_else(|| format!("helper_{}", index + 1))
        ));
    }
    ToolExecutionOutput {
        tool_name: "agent_delegate".to_owned(),
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        ok: true,
        summary: format!("{} background helpers started", lines.len()),
        output_text: format!(
            "Background subagents launched:\n{}\n\nEnd your turn now without polling; Bistre will wake you automatically with their summaries when they finish.",
            lines.join("\n")
        ),
        diff_text: None,
        checkpoint_id: None,
        duration_ms: i64::try_from(started.elapsed().as_millis()).unwrap_or(i64::MAX),
        media_attachments: Vec::new(),
    }
}

fn start_helper_run_record(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    thread_id: &str,
    parent_run_id: &str,
    task: &str,
) -> Option<String> {
    let created = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread_id.to_owned(),
        parent_run_id: Some(parent_run_id.to_owned()),
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: MAX_HELPER_STEPS,
        unattended_policy: UnattendedPolicy::DenyTier2AndContinue,
        worktree_path: None,
    });
    match created {
        Ok(mut run) => {
            let label: String = task.trim().chars().take(160).collect();
            note_write(
                "helper_run_label",
                apply_run_metadata_update(
                    storage,
                    &run.id,
                    AgentRunUpdate {
                        partial_thinking_buffer: Some(label.clone()),
                        ..AgentRunUpdate::default()
                    },
                ),
            );
            run.partial_thinking_buffer = label;
            let id = run.id.clone();
            emit(events_tx, EngineEvent::RunStateChanged { run });
            Some(id)
        }
        Err(err) => {
            tracing::debug!(key = err.key.as_key(), "helper run record skipped");
            None
        }
    }
}

#[derive(Clone, Copy)]
struct HelperFinishMeta {
    cancelled: bool,
    conflict_preserved: bool,
    cost_micros: MoneyMicros,
}

fn finish_helper_run_record(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    sub_run_id: Option<&str>,
    res: &BistreResult<String>,
    meta: HelperFinishMeta,
) -> (BackgroundTaskStatus, String) {
    let (bg_status, run_status, summary_text, err_key) = match res {
        Ok(s) => (
            BackgroundTaskStatus::Completed,
            RunStatus::Completed,
            cap_subagent_summary(s),
            None,
        ),
        Err(err) if meta.cancelled => (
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
    };
    if let Some(id) = sub_run_id {
        let patch = AgentRunUpdate {
            status: (!meta.conflict_preserved).then_some(run_status),
            partial_text_buffer: Some(summary_text.clone()),
            cost_micros: Some(meta.cost_micros),
            error_key: Some(err_key),
            ..AgentRunUpdate::default()
        };
        let update_res = if meta.conflict_preserved {
            apply_run_metadata_update(storage, id, patch)
        } else {
            transition_agent_run(storage, id, patch)
        };
        match update_res {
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

/// Runs every future concurrently and returns their outputs in input order.
async fn join_in_order<F: Future>(futures: impl Iterator<Item = F>) -> Vec<F::Output> {
    let mut set: Vec<std::pin::Pin<Box<F>>> = futures.map(Box::pin).collect();
    let mut done: Vec<Option<F::Output>> = (0..set.len()).map(|_| None).collect();
    std::future::poll_fn(|cx| {
        let mut pending = false;
        for (slot, fut) in done.iter_mut().zip(set.iter_mut()) {
            if slot.is_none() {
                match fut.as_mut().poll(cx) {
                    std::task::Poll::Ready(out) => *slot = Some(out),
                    std::task::Poll::Pending => pending = true,
                }
            }
        }
        if pending {
            std::task::Poll::Pending
        } else {
            std::task::Poll::Ready(())
        }
    })
    .await;
    done.into_iter().flatten().collect()
}

fn cancelled() -> BistreError {
    BistreError::with_detail(DiagnosticKey::ProviderStreamInterrupted, "cancelled")
}

struct Helper<'a> {
    storage: &'a Arc<StorageHandle>,
    services: &'a StreamServices,
    events_tx: &'a broadcast::Sender<EngineEvent>,
    ctx: &'a HelperContext<'a>,
    tools: &'a ActiveToolCatalog,
    thread_id: &'a str,
    run_id: &'a str,
    sub_run_id: Option<&'a str>,
    child_run_id: String,
    index: usize,
}

impl Helper<'_> {
    fn node(&self, role: NodeRole, content: String, meta: Option<Value>) -> NodeRecord {
        NodeRecord {
            id: Uuid::now_v7().to_string(),
            thread_id: self.thread_id.to_owned(),
            parent_id: None,
            role,
            content,
            provider_meta_json: meta.map(|m| m.to_string()),
            created_at_ms: crate::engine_runs::utc_now_unix_ms(),
        }
    }

    fn accumulated_cost(&self) -> MoneyMicros {
        let Some(id) = self.sub_run_id else {
            return MoneyMicros::ZERO;
        };
        match self.storage.get_agent_run(id) {
            Ok(Some(r)) => r.cost_micros,
            Ok(None) => MoneyMicros::ZERO,
            Err(err) => {
                tracing::warn!(
                    key = err.key.as_key(),
                    sub_run_id = id,
                    "read subagent cost failed"
                );
                MoneyMicros::ZERO
            }
        }
    }

    fn persist_transcript_node(&self, node: &NodeRecord, step_index: u32) {
        let Some(sub_id) = self.sub_run_id else {
            return;
        };
        note_write(
            "subagent_transcript_node",
            self.storage.append_subagent_transcript_node(
                sub_id.to_owned(),
                self.thread_id.to_owned(),
                node.role,
                node.content.clone(),
                node.provider_meta_json.clone(),
            ),
        );
        emit(
            self.events_tx,
            EngineEvent::SubagentTranscriptUpdated {
                thread_id: self.thread_id.to_owned(),
                parent_run_id: self.run_id.to_owned(),
                sub_run_id: sub_id.to_owned(),
                role: node.role,
                content: node.content.clone(),
                step_index,
            },
        );
    }

    /// Books one helper request's real cost in place of its reservation, including `thinking_text`
    /// in fallback output token estimation (`A-038`).
    fn settle(
        &self,
        reservation: crate::wallet::SpendReservation,
        adv: &crate::provider_prefs::ProviderAdvancedPrefs,
        res: &crate::wire_stream::StreamOutcome,
        estimated_input: u64,
        step: u32,
    ) -> BistreResult<MoneyMicros> {
        let (provider, model) = (self.ctx.provider, self.ctx.model);
        let counted = [res.full_text.as_str(), res.thinking_text.as_str()]
            .into_iter()
            .chain(res.tool_calls.iter().map(|c| c.arguments_json.as_str()))
            .map(|t| crate::compaction::estimate_tokens_for_model(t, Some(model)))
            .fold(0_u64, u64::saturating_add);
        let (usage, _) = crate::wallet::billable_usage(&res.usage, estimated_input, counted);
        let rates = adv.resolve_rates(
            model,
            self.services
                .pricing
                .snapshot()
                .lookup(&crate::registry::CatalogScope::of(provider), model),
        );
        // An unpriced model books as zero; reservation already blocked it while a cap is set.
        let cost = crate::providers::estimate_cost_micros(provider, rates, &usage)
            .unwrap_or(MoneyMicros::ZERO);
        let status = if res.cancelled {
            "cancelled"
        } else {
            "settled"
        };
        let helper_scope = self.sub_run_id.unwrap_or(&self.child_run_id);
        let request_key = llm_step_idempotency_key(helper_scope, step, 0, 0);
        reservation.settle_for_request(
            Some(request_key),
            cost,
            usage.input_tokens,
            usage.output_tokens,
            status.to_owned(),
        )?;
        Ok(cost)
    }

    #[expect(
        clippy::too_many_lines,
        reason = "Linear helper step loop with explicit Wallet Shield, cache-isolated replay, and tool execution."
    )]
    async fn run(&self, task: &str) -> BistreResult<String> {
        let (provider, model) = (self.ctx.provider, self.ctx.model);
        let adv = crate::provider_prefs::load_provider_advanced(self.storage, &provider.id);
        let overrides = crate::provider_prefs::load_provider_overrides(self.storage, &provider.id)?;
        let is_local = crate::net::is_loopback_url(&provider.base_url);
        let tools_wire = self.tools.wire_tools_for_dialect(provider.dialect);
        let tools_canonical = self.tools.canonical_json();
        let mut history = vec![self.node(NodeRole::User, task.to_owned(), None)];
        if let Some(first) = history.first() {
            self.persist_transcript_node(first, 0);
        }
        let child_scope = self.sub_run_id.unwrap_or(&self.child_run_id).to_owned();
        let child_stop = self.services.subagent_registry.register(&child_scope);
        let mut machine = RunMachineState::new(RunMachineConfig {
            run_id: child_scope.clone(),
            thread_id: self.thread_id.to_owned(),
            kind: RunKind::Subagent,
            max_steps: MAX_HELPER_STEPS,
            max_transport_retries: 0,
            max_consecutive_tool_failures: 3,
        });
        let mut total_cost = MoneyMicros::ZERO;
        for step in 0..MAX_HELPER_STEPS {
            if self.ctx.cancel_flag.load(Ordering::SeqCst) || child_stop.load(Ordering::SeqCst) {
                let (next_state, _) = AgentRunMachine::step(machine, RunEvent::CancelRequested);
                drop(next_state);
                crate::agent::subagent::reconcile_stopped_transcript(&mut history, None);
                self.services.subagent_registry.unregister(&child_scope);
                return Err(cancelled());
            }
            let (next_state, _) = AgentRunMachine::step(machine, RunEvent::StartStep);
            machine = next_state;
            if machine.phase.is_terminal() {
                break;
            }
            if let Some(sub_id) = self.sub_run_id
                && let Ok(Some(msg)) = self
                    .storage
                    .consume_next_subagent_mailbox(sub_id.to_owned(), i64::from(step))
            {
                let steer_node = self.node(NodeRole::User, msg.content, None);
                self.persist_transcript_node(&steer_node, step);
                history.push(steer_node);
                emit(
                    self.events_tx,
                    EngineEvent::SubagentMailboxUpdated {
                        thread_id: self.thread_id.to_owned(),
                        sub_run_id: sub_id.to_owned(),
                        seq: msg.seq,
                        sender: msg.sender,
                        delivery_mode: msg.delivery_mode,
                        consumed: true,
                    },
                );
            }
            // Bounded in-worker compaction (`A-072`): condense oldest middle turns if history grows large.
            if history.len() > 24 {
                let keep_tail = history.split_off(history.len().saturating_sub(10));
                let refs: Vec<&NodeRecord> = history.iter().collect();
                let summary = crate::compaction::synthesize_local_summary(&refs);
                history = vec![self.node(NodeRole::User, summary, None)];
                history.extend(keep_tail);
            }
            if let Some(sub_id) = self.sub_run_id
                && let Ok(run) = apply_run_metadata_update(
                    self.storage,
                    sub_id,
                    AgentRunUpdate {
                        step_index: Some(step.saturating_add(1)),
                        cost_micros: Some(total_cost),
                        ..AgentRunUpdate::default()
                    },
                )
            {
                emit(self.events_tx, EngineEvent::RunStateChanged { run });
            }
            let last = step + 1 == MAX_HELPER_STEPS;
            let (reservation, estimated_input) = if is_local {
                (None, 0)
            } else {
                let (r, est) = crate::engine_runs::reserve_paid_request(
                    self.storage,
                    self.services,
                    self.thread_id,
                    provider,
                    &adv,
                    model,
                    crate::turn_context::PromptBudget::Prompt(HELPER_PROMPT),
                    &history,
                    bistre_protocol::SpendPurpose::Helper,
                )
                .await?;
                (Some(r), est)
            };
            // Key KV-cache seed on stable `sub_run_id` rather than `step` so multi-step workers hit cache.
            let cache_seed = format!("{}:subagent:{}", self.thread_id, child_scope);
            let replay_ctx = crate::replay_policy::ReplayContext::new(
                provider.dialect,
                &provider.id,
                model,
                HELPER_PROMPT,
                &tools_canonical,
                Some(&cache_seed),
            );
            if last {
                history.push(self.node(
                    NodeRole::User,
                    "Final step: do not call any more tools. Reply now with your concise factual summary naming exact file paths and line numbers.".to_owned(),
                    None,
                ));
            }
            let options = crate::providers::StreamRequestOptions {
                replay_ctx: Some(&replay_ctx),
                // Keep tools_wire intact on the final step so KV-cache prefix & ReplayContext stay stable.
                tools_wire: (!tools_wire.is_empty()).then_some(tools_wire.as_slice()),
                allow_insecure_http: adv.allow_insecure_http,
                endpoint_path: adv.endpoint_path.as_deref(),
                auth_mode: adv.auth_mode,
                disable_legacy_fallback: !adv.use_legacy_fallback,
                extra_headers: overrides.headers.clone(),
                extra_body_fields: overrides.body_fields.clone(),
                ..crate::providers::StreamRequestOptions::default()
            };
            let helper_gen = GenerationParams {
                reasoning_effort: bistre_protocol::ReasoningEffort::Low,
                ..GenerationParams::default()
            };
            let res = crate::providers::stream_completion_with_options(
                &self.services.http,
                provider,
                self.ctx.keys,
                model,
                HELPER_PROMPT,
                &history,
                helper_gen,
                Some(&self.services.data_dir),
                &options,
                self.ctx.cancel_flag,
                |_| {},
                |_| {},
            )
            .await?;
            let step_cost = if let Some(r) = reservation {
                let c = self.settle(r, &adv, &res, estimated_input, step)?;
                total_cost = total_cost.saturating_add(c);
                c
            } else {
                MoneyMicros::ZERO
            };
            let (next_state, _) = AgentRunMachine::step(
                machine,
                RunEvent::StreamCompleted(StreamHopResult {
                    assistant_node_id: Some(format!("{child_scope}:asst:{step}")),
                    pending_tool_calls: res.tool_calls.clone(),
                    paused_turn: false,
                    cancelled: res.cancelled || child_stop.load(Ordering::SeqCst),
                    cost_delta: step_cost,
                    incomplete_reason: None,
                    continuation_plan: None,
                }),
            );
            machine = next_state;
            if res.cancelled || child_stop.load(Ordering::SeqCst) {
                self.services.subagent_registry.unregister(&child_scope);
                return Err(cancelled());
            }
            if machine.phase.is_terminal() || res.tool_calls.is_empty() {
                let final_node = self.node(NodeRole::Assistant, res.full_text.clone(), None);
                self.persist_transcript_node(&final_node, step.saturating_add(1));
                self.services.subagent_registry.unregister(&child_scope);
                return Ok(res.full_text);
            }
            let calls = res.tool_calls.clone();
            let mut meta = json!({ "tool_calls": calls });
            if !res.reasoning_blocks.is_empty()
                && let Some(obj) = meta.as_object_mut()
                && let Ok(blocks) = serde_json::to_value(&res.reasoning_blocks)
            {
                obj.insert("reasoning_blocks".to_owned(), blocks);
            }
            let asst_node = self.node(NodeRole::Assistant, res.full_text, Some(meta));
            self.persist_transcript_node(&asst_node, step.saturating_add(1));
            history.push(asst_node);
            let (any_ok, all_failed) = self
                .append_tool_results(&mut history, calls, step.saturating_add(1))
                .await;
            let (after_tools, _) = AgentRunMachine::step(
                machine,
                RunEvent::ToolBatchCompleted(ToolBatchResult {
                    any_succeeded: any_ok,
                    all_failed,
                    cancelled: self.ctx.cancel_flag.load(Ordering::SeqCst)
                        || child_stop.load(Ordering::SeqCst),
                    waiting_for_user: false,
                }),
            );
            machine = after_tools;
        }
        self.services.subagent_registry.unregister(&child_scope);
        Err(BistreError::with_detail(
            DiagnosticKey::RunStepLimitReached,
            "helper",
        ))
    }

    async fn append_tool_results(
        &self,
        history: &mut Vec<NodeRecord>,
        calls: Vec<crate::replay_policy::StoredToolCall>,
        step_index: u32,
    ) -> (bool, bool) {
        let mut any_ok = false;
        let mut any_failed = false;
        for call in calls {
            let now_ms = crate::engine_runs::utc_now_unix_ms();
            if let Some(sub_id) = self.sub_run_id
                && let Err(err) = crate::durability::begin_tool_pre_dispatch(
                    self.storage,
                    &crate::durability::ToolPreDispatchInput {
                        run_id: sub_id,
                        step_index,
                        call_id: &call.call_id,
                        tool_name: &call.name,
                        risk_tier: ToolRiskTier::Tier0ReadOnly,
                        arguments_json: &call.arguments_json,
                        now_ms,
                    },
                )
            {
                tracing::warn!(
                    key = err.key.as_key(),
                    sub_run_id = sub_id,
                    call_id = %call.call_id,
                    "subagent tool pre-dispatch journaling failed"
                );
            }
            let output = self.call_tool(&call.name, &call.arguments_json).await;
            let (raw_text, is_error) = match output {
                Ok(out) => (out.output_text, !out.ok),
                Err(err) => (format!("Error: {}", err.key.as_key()), true),
            };
            if is_error {
                any_failed = true;
            } else {
                any_ok = true;
            }
            if let Some(sub_id) = self.sub_run_id {
                let final_state = if is_error {
                    bistre_storage::ToolIntentState::Failed
                } else {
                    bistre_storage::ToolIntentState::Completed
                };
                if let Err(err) = self.storage.transition_tool_execution_intent(
                    sub_id.to_owned(),
                    call.call_id.clone(),
                    final_state,
                    crate::engine_runs::utc_now_unix_ms(),
                ) {
                    tracing::warn!(
                        key = err.key.as_key(),
                        sub_run_id = sub_id,
                        call_id = %call.call_id,
                        "subagent tool intent completion update failed"
                    );
                }
            }
            // Spill oversized tool outputs inside subagents (`A-072`).
            let text = crate::tools::tool_spill::spill_off_worker(
                &self.services.data_dir,
                self.thread_id,
                &call.call_id,
                &raw_text,
            )
            .await;
            let result = StoredToolResult {
                call_id: call.call_id.clone(),
                name: call.name.clone(),
                is_error,
                media_attachments: Vec::new(),
            };
            let tool_node = self.node(NodeRole::Tool, text, Some(json!({ "tool_result": result })));
            self.persist_transcript_node(&tool_node, step_index);
            history.push(tool_node);
        }
        (any_ok, any_failed && !any_ok)
    }

    async fn call_tool(&self, name: &str, raw_args: &str) -> BistreResult<ToolExecutionOutput> {
        if !self
            .tools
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
        if crate::tools::classify_tool_risk(name, &args) != ToolRiskTier::Tier0ReadOnly {
            return Err(BistreError::with_detail(
                DiagnosticKey::ToolTierBlocked,
                "helper_tool_not_allowed",
            ));
        }
        let storage = Arc::clone(self.storage);
        let ledger = Arc::clone(&self.services.read_ledger);
        let roots = self.tools.workspace_roots.clone();
        // Helpers keep their own read record, so they never vouch for the run's writes.
        let scope = format!("{}:helper{}", self.thread_id, self.index);
        let name = name.to_owned();
        crate::off_worker::blocking(move || {
            crate::agent_context::run_workspace_file_tool(
                &crate::agent_context::WorkspaceToolRun {
                    storage: &storage,
                    read_ledger: &ledger,
                    roots: &roots,
                    thread_id: &scope,
                    run_id: None,
                    node_id: None,
                    data_dir: None,
                },
                &name,
                &args,
            )
        })
        .await
    }
}

#[cfg(test)]
#[path = "delegate_tests.rs"]
mod tests;
