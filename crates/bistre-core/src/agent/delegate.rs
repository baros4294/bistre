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

use crate::agent::subagent::{profiles, scheduler, worktree};
use crate::agent_tools::ActiveToolCatalog;
use crate::attachment_upload::join_all_ordered;
use crate::bg_tasks::{CompletedWakeup, WakeupKind};
use crate::compaction::{
    StageHandoffLedgers, compact_subagent_history_summary, estimate_tokens_for_model,
    format_subagent_task_prompt, prepare_subagent_handoff,
};
use crate::engine_runs::{StreamServices, reserve_paid_request};
use crate::events::{emit, note_write};
use crate::provider_prefs::{
    ProviderAdvancedPrefs, load_provider_advanced, load_provider_overrides,
};
use crate::providers::{StreamRequestOptions, stream_completion_with_options};
use crate::replay_policy::{ReplayContext, StoredToolCall, StoredToolResult};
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
the task below in the workspace using only the tools you have. You cannot change files. Respect \
any `[Active Stage Handoff]` block: preserve Solved & Locked items and do not repeat Dismissed / \
Working-as-Intended dead ends. When you are done, reply with a short, factual summary naming the \
files and lines that matter (and optional concise `## Solved & Locked` / `## Dismissed / \
Working-as-Intended` bullets for new verified constraints or ruled-out paths). Do not ask \
questions; nobody will answer them.";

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
        "description": format!("Start up to {MAX_HELPERS} read-only helper agents in parallel. Each looks into the workspace for one task and returns a short summary. Use it to research several places at once."),
        "parameters": serde_json::from_str::<Value>(r#"{"type":"object","properties":{"tasks":{"type":"array","items":{"type":"string"},"description":"One self-contained instruction per helper."},"background":{"type":"boolean","description":"When true, launch helpers asynchronously and wake up automatically with their summaries when they finish."},"solved_locked":{"type":"array","items":{"type":"string"},"description":"Optional verified facts, locked decisions, or constraints for helpers to preserve."},"dismissed":{"type":"array","items":{"type":"string"},"description":"Optional ruled-out approaches or working-as-intended items helpers should not repeat."}},"required":["tasks"]}"#).unwrap_or(Value::Null)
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
    let profile = profiles::load_subagent_profile(profile_slug, catalog.workspace_root.as_deref())?;
    let parent_tool_names: Vec<String> = catalog
        .canonical_schemas
        .iter()
        .filter_map(|s| s.get("name").and_then(Value::as_str).map(str::to_owned))
        .collect();
    let parent_mode = storage
        .get_thread(thread_id)?
        .map_or(ThreadMode::Act, |t| t.mode);
    let parent_depth = storage.get_agent_run(run_id)?.map_or(0, |r| r.spawn_depth);
    let caps = profiles::attenuate_capabilities(
        catalog.read_only,
        parent_mode,
        catalog.trust_preset,
        &parent_tool_names,
        parent_depth,
        &profile,
    )?;
    let (tasks, handoff_ledgers) =
        prepare_subagent_handoff(storage, thread_id, args, profile.blind_verifier, tasks);
    let host_resources = scheduler::HostResources::probe_live();
    let writer_cap = host_resources.max_concurrent_writer_worktrees(4);
    let _build_env = services.subagent_scheduler.build_env(host_resources);
    if let Some(note) = services.workspace_env.unavailable_summary(run_id) {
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
            storage,
            services,
            events_tx,
            &tools,
            ctx,
            thread_id,
            run_id,
            tasks,
            &handoff_ledgers,
            started,
        ));
    }

    let sub_run_ids: Vec<Option<String>> = tasks
        .iter()
        .map(|t| start_helper_run_record(storage, events_tx, thread_id, run_id, t))
        .collect();
    let use_worktree =
        !caps.read_only && profile.isolation == profiles::SubagentIsolation::Worktree;
    let writer_semaphore =
        use_worktree.then(|| Arc::new(tokio::sync::Semaphore::new(writer_cap.max(1))));
    if use_worktree
        && let Some(repo_root) = tools.workspace_root.as_deref()
        && services.workspace_env.lookup(run_id, "git").is_none()
    {
        let git_path = repo_root.join(".git");
        let has_git = tokio::task::spawn_blocking(move || std::fs::symlink_metadata(git_path))
            .await
            .is_ok_and(|res| res.is_ok());
        let status = if has_git {
            scheduler::EnvProbeStatus::Available
        } else {
            scheduler::EnvProbeStatus::Unavailable("not_a_git_repo".into())
        };
        services.workspace_env.record(run_id, "git", status);
    }
    let handoff_ref = &handoff_ledgers;
    let runs = tasks
        .iter()
        .zip(sub_run_ids.iter())
        .enumerate()
        .map(|(index, (task, sub_rid))| {
            let tools_base = tools.clone();
            let writer_sem = writer_semaphore.clone();
            async move {
                let (res, final_cost, status_override) =
                    match acquire_writer_permit(writer_sem, ctx.cancel_flag).await {
                        Ok(_writer_permit) => {
                            let mut child_tools = tools_base;
                            let mut wt_state = None;
                            if use_worktree
                                && let Some(repo_root) = child_tools.workspace_root.as_deref()
                                && let Some(srid) = sub_rid.as_deref()
                                && let Ok(state) = worktree::prepare_overlay_worktree(
                                    repo_root,
                                    &services.data_dir,
                                    srid,
                                )
                                .await
                            {
                                worktree::record_subagent_worktree(
                                    storage,
                                    srid,
                                    &state.worktree_path,
                                );
                                bistre_storage::fail_point_bail!("subagent_after_worktree_create");
                                let wt_pb = std::path::PathBuf::from(&state.worktree_path);
                                child_tools.workspace_root = Some(wt_pb.clone());
                                child_tools.workspace_roots = vec![wt_pb];
                                note_write(
                                    "helper_worktree_path",
                                    storage.update_agent_run(
                                        srid.to_owned(),
                                        AgentRunUpdate {
                                            worktree_path: Some(Some(state.worktree_path.clone())),
                                            ..AgentRunUpdate::default()
                                        },
                                    ),
                                );
                                wt_state = Some(state);
                            }
                            let helper = Helper {
                                storage,
                                services,
                                events_tx,
                                ctx,
                                tools: &child_tools,
                                handoff_ledgers: handoff_ref,
                                thread_id,
                                run_id,
                                sub_run_id: sub_rid.as_deref(),
                                child_run_id: Uuid::now_v7().to_string(),
                                index: index + 1,
                            };
                            let res = helper.run(task).await;
                            let status_override = match wt_state.as_ref() {
                                Some(state) => {
                                    worktree::finish_subagent_worktree(state, res.is_ok()).await
                                }
                                None => None,
                            };
                            (res, helper.accumulated_cost(), status_override)
                        }
                        Err(err) => (Err(err), MoneyMicros::ZERO, None),
                    };
                finish_helper_run_record(
                    storage,
                    events_tx,
                    sub_rid.as_deref(),
                    &res,
                    ctx.cancel_flag.load(Ordering::SeqCst),
                    final_cost,
                    status_override,
                );
                res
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
    ToolExecutionOutput::simple(
        "agent_delegate",
        ToolRiskTier::Tier0ReadOnly,
        ok,
        summary,
        output_text,
    )
    .with_duration(started)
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
    handoff_ledgers: &StageHandoffLedgers,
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
        let ledgers_c = handoff_ledgers.clone();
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
                handoff_ledgers: &ledgers_c,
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
                cancel_c.load(Ordering::SeqCst),
                final_cost,
                None,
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

fn start_helper_run_record(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    thread_id: &str,
    parent_run_id: &str,
    task: &str,
) -> Option<String> {
    let Ok(mut run) = storage
        .create_agent_run(CreateAgentRunParams {
            thread_id: thread_id.to_owned(),
            parent_run_id: Some(parent_run_id.to_owned()),
            root_node_id: None,
            mode: ThreadMode::Act,
            max_steps: MAX_HELPER_STEPS,
            unattended_policy: UnattendedPolicy::DenyTier2AndContinue,
            worktree_path: None,
        })
        .inspect_err(|err| tracing::debug!(key = err.key.as_key(), "helper run record skipped"))
    else {
        return None;
    };
    let label: String = task.trim().chars().take(160).collect();
    note_write(
        "helper_run_label",
        storage.update_agent_run(
            run.id.clone(),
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

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit storage, event bus, run result, cost, and optional worktree status override."
)]
pub(crate) fn finish_helper_run_record(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    sub_run_id: Option<&str>,
    res: &BistreResult<String>,
    cancelled: bool,
    cost_micros: MoneyMicros,
    status_override: Option<RunStatus>,
) -> (BackgroundTaskStatus, String) {
    let (bg_status, default_status, summary_text, err_key) = match res {
        Ok(s) => (
            BackgroundTaskStatus::Completed,
            RunStatus::Completed,
            cap_subagent_summary(s),
            None,
        ),
        Err(err) => {
            let (bg, rs, prefix) = if cancelled {
                (
                    BackgroundTaskStatus::Killed,
                    RunStatus::Cancelled,
                    "Cancelled",
                )
            } else {
                (
                    BackgroundTaskStatus::Failed,
                    RunStatus::Failed,
                    "Helper failed",
                )
            };
            (
                bg,
                rs,
                format!("{prefix}: {err}"),
                Some(err.key.as_key().to_owned()),
            )
        }
    };
    let run_status = status_override.unwrap_or(default_status);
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

struct Helper<'a> {
    storage: &'a Arc<StorageHandle>,
    services: &'a StreamServices,
    events_tx: &'a broadcast::Sender<EngineEvent>,
    ctx: &'a HelperContext<'a>,
    tools: &'a ActiveToolCatalog,
    handoff_ledgers: &'a StageHandoffLedgers,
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
            Ok(run) => run.map_or(MoneyMicros::ZERO, |r| r.cost_micros),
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
        adv: &ProviderAdvancedPrefs,
        res: &crate::wire_stream::StreamOutcome,
        estimated_input: u64,
        step: u32,
    ) -> BistreResult<MoneyMicros> {
        let (provider, model) = (self.ctx.provider, self.ctx.model);
        let counted = [res.full_text.as_str(), res.thinking_text.as_str()]
            .into_iter()
            .chain(res.tool_calls.iter().map(|c| c.arguments_json.as_str()))
            .map(|t| estimate_tokens_for_model(t, Some(model)))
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
        reservation.settle_for_request(
            Some(format!("{helper_scope}:step:{step}")),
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
        let adv = load_provider_advanced(self.storage, &provider.id);
        let overrides = load_provider_overrides(self.storage, &provider.id)?;
        let is_local = crate::net::is_loopback_url(&provider.base_url);
        let tools_wire = self.tools.wire_tools_for_dialect(provider.dialect);
        let tools_canonical = self.tools.canonical_json();
        let initial_prompt = format_subagent_task_prompt(task, self.handoff_ledgers);
        let first = self.node(NodeRole::User, initial_prompt, None);
        self.persist_transcript_node(&first, 0);
        let mut history = vec![first];
        let child_scope = self.sub_run_id.unwrap_or(&self.child_run_id).to_owned();
        let child_stop = self.services.subagent_registry.register(&child_scope);
        let mut total_cost = MoneyMicros::ZERO;
        let res = async {
            for step in 0..MAX_HELPER_STEPS {
                if self.ctx.cancel_flag.load(Ordering::SeqCst) || child_stop.load(Ordering::SeqCst) {
                    crate::agent::subagent::reconcile_stopped_transcript(&mut history, None);
                    return Err(cancelled());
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
                    let summary = compact_subagent_history_summary(&history, self.handoff_ledgers);
                    history = vec![self.node(NodeRole::User, summary, None)];
                    history.extend(keep_tail);
                }
                if let Some(sub_id) = self.sub_run_id
                    && let Ok(run) = self.storage.update_agent_run(
                        sub_id.to_owned(),
                        AgentRunUpdate {
                            step_index: Some(step.saturating_add(1)),
                            cost_micros: Some(total_cost),
                            ..AgentRunUpdate::default()
                        },
                    )
                {
                    emit(self.events_tx, EngineEvent::RunStateChanged { run });
                }
                let (reservation, estimated_input) = if is_local {
                    (None, 0)
                } else {
                    let (r, est) = reserve_paid_request(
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
                let replay_ctx = ReplayContext::new(
                    provider.dialect,
                    &provider.id,
                    model,
                    HELPER_PROMPT,
                    &tools_canonical,
                    Some(&cache_seed),
                );
                if step + 1 == MAX_HELPER_STEPS {
                    history.push(self.node(
                        NodeRole::User,
                        "Final step: do not call any more tools. Reply now with your concise factual summary naming exact file paths and line numbers.".to_owned(),
                        None,
                    ));
                }
                let options = StreamRequestOptions {
                    replay_ctx: Some(&replay_ctx),
                    // Keep tools_wire intact on the final step so KV-cache prefix & ReplayContext stay stable.
                    tools_wire: (!tools_wire.is_empty()).then_some(tools_wire.as_slice()),
                    allow_insecure_http: adv.allow_insecure_http,
                    endpoint_path: adv.endpoint_path.as_deref(),
                    auth_mode: adv.auth_mode,
                    disable_legacy_fallback: !adv.use_legacy_fallback,
                    extra_headers: overrides.headers.clone(),
                    extra_body_fields: overrides.body_fields.clone(),
                    ..StreamRequestOptions::default()
                };
                let helper_gen = GenerationParams {
                    reasoning_effort: bistre_protocol::ReasoningEffort::Low,
                    ..GenerationParams::default()
                };
                let res = stream_completion_with_options(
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
                if let Some(r) = reservation {
                    total_cost =
                        total_cost.saturating_add(self.settle(r, &adv, &res, estimated_input, step)?);
                }
                if res.cancelled || child_stop.load(Ordering::SeqCst) {
                    return Err(cancelled());
                }
                if res.tool_calls.is_empty() {
                    let final_node = self.node(NodeRole::Assistant, res.full_text.clone(), None);
                    self.persist_transcript_node(&final_node, step.saturating_add(1));
                    return Ok(res.full_text);
                }
                let mut meta = json!({ "tool_calls": res.tool_calls });
                if !res.reasoning_blocks.is_empty()
                    && let Ok(blocks) = serde_json::to_value(&res.reasoning_blocks)
                    && let Some(obj) = meta.as_object_mut()
                {
                    obj.insert("reasoning_blocks".to_owned(), blocks);
                }
                let asst_node = self.node(NodeRole::Assistant, res.full_text, Some(meta));
                self.persist_transcript_node(&asst_node, step.saturating_add(1));
                history.push(asst_node);
                self.append_tool_results(&mut history, res.tool_calls, step.saturating_add(1))
                    .await;
            }
            Err(BistreError::with_detail(DiagnosticKey::RunStepLimitReached, "helper"))
        }
        .await;
        self.services.subagent_registry.unregister(&child_scope);
        res
    }

    async fn append_tool_results(
        &self,
        history: &mut Vec<NodeRecord>,
        calls: Vec<StoredToolCall>,
        step_index: u32,
    ) {
        for call in calls {
            let output = self.call_tool(&call.name, &call.arguments_json).await;
            let (raw_text, is_error) = match output {
                Ok(out) => (out.output_text, !out.ok),
                Err(err) => (format!("Error: {}", err.key.as_key()), true),
            };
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
    }

    async fn call_tool(&self, name: &str, raw_args: &str) -> BistreResult<ToolExecutionOutput> {
        let trimmed = raw_args.trim();
        let args: Value = serde_json::from_str(if trimmed.is_empty() { "{}" } else { trimmed })
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "args_json"))?;
        let in_catalog = self
            .tools
            .canonical_schemas
            .iter()
            .any(|s| s.get("name").and_then(Value::as_str) == Some(name));
        if !in_catalog
            || crate::tools::classify_tool_risk(name, &args) != ToolRiskTier::Tier0ReadOnly
        {
            return Err(crate::tool_spill::err_tier("helper_tool_not_allowed"));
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
