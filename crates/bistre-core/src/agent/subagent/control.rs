//! Symmetric dual-actor resumable subagent control (`stop`, `continue`, `steer`, `inspect`),
//! clean boundary stop tombstones, two-stage transcript forensics, and `v19` mailbox (`4B-2`).

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use bistre_protocol::{
    AgentRunRecord, BackgroundTaskStatus, BistreError, BistreResult, DiagnosticKey, EngineEvent,
    NodeRecord, NodeRole, RunStatus, SubagentControlAction, SubagentControlRequest,
    SubagentControlResult, SubagentTranscriptSlice, lock_or_recover,
};
use bistre_storage::{AgentRunUpdate, StorageHandle};
use serde_json::{Value, json};
use tokio::sync::{Notify, broadcast};

use crate::agent::subagent::runtime::{SubagentResumeEnv, spawn_resumed_subagent};
use crate::bg_tasks::{BackgroundTaskManager, CompletedWakeup, WakeupKind};
use crate::events::emit;

pub(crate) use super::transcript::list_subagent_transcript;

const MAX_TOMBSTONE_OUTPUT_CHARS: usize = 1_024;

/// Actor issuing a subagent control action.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ControlActor<'a> {
    User,
    Parent { thread_id: &'a str, run_id: &'a str },
}

impl ControlActor<'_> {
    pub(crate) const fn as_sender(self) -> &'static str {
        match self {
            Self::User => "user",
            Self::Parent { .. } => "parent",
        }
    }
}

type StopTokenMap = HashMap<String, (Arc<AtomicBool>, Arc<Notify>)>;

/// Live per-child stop token + wake notifier registry keyed by `sub_run_id`.
#[derive(Debug, Clone, Default)]
pub(crate) struct SubagentRuntimeRegistry {
    stop_tokens: Arc<Mutex<StopTokenMap>>,
}

/// RAII guard that removes a `SubagentRuntimeRegistry` entry on every exit path.
pub(crate) struct SubagentRegistryGuard<'a> {
    registry: &'a SubagentRuntimeRegistry,
    sub_run_id: String,
}

impl Drop for SubagentRegistryGuard<'_> {
    fn drop(&mut self) {
        self.registry.unregister(&self.sub_run_id);
    }
}

impl SubagentRuntimeRegistry {
    /// Registers and returns an independent `(stop_flag, stop_notify, raii_guard)` for `sub_run_id`.
    pub(crate) fn register_guarded(
        &self,
        sub_run_id: &str,
    ) -> (Arc<AtomicBool>, Arc<Notify>, SubagentRegistryGuard<'_>) {
        let token = Arc::new(AtomicBool::new(false));
        let notify = Arc::new(Notify::new());
        lock_or_recover(&self.stop_tokens, "subagent_stop_tokens").insert(
            sub_run_id.to_owned(),
            (Arc::clone(&token), Arc::clone(&notify)),
        );
        let guard = SubagentRegistryGuard {
            registry: self,
            sub_run_id: sub_run_id.to_owned(),
        };
        (token, notify, guard)
    }

    /// Returns whether `sub_run_id` currently has a live registered worker.
    #[must_use]
    pub(crate) fn is_active(&self, sub_run_id: &str) -> bool {
        lock_or_recover(&self.stop_tokens, "subagent_stop_tokens").contains_key(sub_run_id)
    }

    /// Signals a running child's stop token and wakes its stream immediately.
    /// Returns `true` if a live token was found.
    pub(crate) fn signal_stop(&self, sub_run_id: &str) -> bool {
        let map = lock_or_recover(&self.stop_tokens, "subagent_stop_tokens");
        if let Some((tok, notify)) = map.get(sub_run_id) {
            tok.store(true, Ordering::SeqCst);
            notify.notify_waiters();
            true
        } else {
            false
        }
    }

    pub(crate) fn unregister(&self, sub_run_id: &str) {
        lock_or_recover(&self.stop_tokens, "subagent_stop_tokens").remove(sub_run_id);
    }
}

/// JSON schema for the parent orchestrator's `subagent_control` tool (`4B-2`).
pub(crate) fn subagent_control_schema() -> Value {
    serde_json::from_str(r#"{"name":"subagent_control","description":"Control or inspect a child subagent (stop, continue, steer, inspect). Use mode='index' first for compact step rows, then mode='slice' for targeted step payloads.","parameters":{"type":"object","properties":{"sub_run_id":{"type":"string","description":"Target child subagent run ID."},"action":{"type":"string","enum":["stop","continue","steer","inspect"]},"message":{"type":"string","description":"Optional steering or continuation message."},"interrupt":{"type":"boolean","description":"When steering a running child, stop at clean boundary and continue immediately."},"mode":{"type":"string","enum":["index","slice"],"description":"Two-stage forensics mode for inspect (default: index)."},"step_range":{"type":"array","items":{"type":"integer","minimum":0},"minItems":2,"maxItems":2},"max_chars":{"type":"integer","minimum":100,"maximum":16000}},"required":["sub_run_id","action"]}}"#).unwrap_or(Value::Null)
}

/// Reconciles an in-memory child history at a clean stop boundary so continuation never triggers
/// provider HTTP 400 or orphaned `tool_use` errors:
/// - If the last message is an assistant `tool_use` with partial output, emits paired `tool_result`
///   tombstones (`status: "stopped_by_user"`).
/// - If no tool execution started, strips the unexecuted trailing `tool_calls` cleanly.
pub(crate) fn reconcile_stopped_transcript(
    history: &mut Vec<NodeRecord>,
    partial_tool_output: Option<&str>,
) {
    let Some(last) = history.last_mut().filter(|n| n.role == NodeRole::Assistant) else {
        return;
    };
    let Some(raw_meta) = last.provider_meta_json.as_deref() else {
        return;
    };
    let Ok(mut meta) = serde_json::from_str::<Value>(raw_meta) else {
        return;
    };
    let Some(calls) = meta
        .get("tool_calls")
        .and_then(Value::as_array)
        .filter(|arr| !arr.is_empty())
        .cloned()
    else {
        return;
    };

    if let Some(partial) = partial_tool_output {
        let bounded: String = partial.chars().take(MAX_TOMBSTONE_OUTPUT_CHARS).collect();
        let thread_id = last.thread_id.clone();
        for call in calls {
            let result_meta = json!({
                "tool_result": {
                    "call_id": call.get("call_id").and_then(Value::as_str).unwrap_or("stopped_call"),
                    "name": call.get("name").and_then(Value::as_str).unwrap_or("tool"),
                    "is_error": true,
                    "status": "stopped_by_user",
                    "media_attachments": []
                }
            });
            history.push(NodeRecord {
                id: uuid::Uuid::now_v7().to_string(),
                thread_id: thread_id.clone(),
                parent_id: None,
                role: NodeRole::Tool,
                content: if bounded.is_empty() {
                    "[stopped_by_user]".to_owned()
                } else {
                    format!("[stopped_by_user]\n{bounded}")
                },
                provider_meta_json: Some(result_meta.to_string()),
                created_at_ms: crate::engine_runs::utc_now_unix_ms(),
            });
        }
    } else if let Some(obj) = meta.as_object_mut() {
        obj.remove("tool_calls");
        last.provider_meta_json = (!obj.is_empty()).then(|| meta.to_string());
    }
}

/// Verifies that `run` is a descendant subagent of `caller_run_id` within `caller_thread_id`.
fn is_owned_descendant(
    storage: &StorageHandle,
    run: &AgentRunRecord,
    caller_thread_id: &str,
    caller_run_id: &str,
) -> BistreResult<bool> {
    if run.thread_id != caller_thread_id {
        return Ok(false);
    }
    let mut parent_id = run.parent_run_id.clone();
    for _ in 0..=super::profiles::MAX_SPAWN_DEPTH {
        let Some(pid) = parent_id else {
            return Ok(false);
        };
        if pid == caller_run_id {
            return Ok(true);
        }
        let Some(parent_run) = storage
            .get_agent_run(&pid)?
            .filter(|r| r.thread_id == caller_thread_id)
        else {
            return Ok(false);
        };
        parent_id = parent_run.parent_run_id;
    }
    Ok(false)
}

/// Executes symmetric dual-actor control (`stop`, `continue`, `steer`, `inspect`) on a child run.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit storage, event bus, runtime registry, bg tasks, resume env, actor, and request."
)]
pub(crate) fn control_subagent(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    registry: &SubagentRuntimeRegistry,
    bg_tasks: &BackgroundTaskManager,
    resume_env: Option<SubagentResumeEnv>,
    actor: ControlActor<'_>,
    req: &SubagentControlRequest,
) -> BistreResult<SubagentControlResult> {
    let run = storage
        .get_agent_run(&req.sub_run_id)?
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
    if let ControlActor::Parent { thread_id, run_id } = actor
        && !is_owned_descendant(storage, &run, thread_id, run_id)?
    {
        return Err(BistreError::new(DiagnosticKey::StorageNotFound));
    }
    let ctx = ControlCtx {
        storage,
        events_tx,
        registry,
        bg_tasks,
        resume_env,
        actor,
    };
    match req.action {
        SubagentControlAction::Inspect => {
            let slice = list_subagent_transcript(
                storage,
                &req.sub_run_id,
                None,
                req.mode,
                req.step_range,
                req.max_chars,
            )?;
            let msg = format!("inspected {} transcript entries", slice.total_entries);
            Ok(control_result(
                run,
                req.action,
                true,
                None,
                msg,
                Some(slice),
            ))
        }
        SubagentControlAction::Stop => ctx.stop(&req.sub_run_id),
        SubagentControlAction::Continue => ctx.continue_run(run, req),
        SubagentControlAction::Steer => ctx.steer(run, req),
    }
}

struct ControlCtx<'a> {
    storage: &'a StorageHandle,
    events_tx: &'a broadcast::Sender<EngineEvent>,
    registry: &'a SubagentRuntimeRegistry,
    bg_tasks: &'a BackgroundTaskManager,
    resume_env: Option<SubagentResumeEnv>,
    actor: ControlActor<'a>,
}

fn control_result(
    run: AgentRunRecord,
    action: SubagentControlAction,
    ok: bool,
    mailbox_seq: Option<i64>,
    message: String,
    inspect: Option<SubagentTranscriptSlice>,
) -> SubagentControlResult {
    SubagentControlResult {
        sub_run_id: run.id,
        action,
        ok,
        status: run.status,
        held_by: run.held_by,
        stop_reason: run.stop_reason,
        mailbox_seq,
        message,
        inspect,
    }
}

impl ControlCtx<'_> {
    fn enqueue_mailbox(
        &self,
        run: &AgentRunRecord,
        delivery_mode: &str,
        content: String,
    ) -> BistreResult<i64> {
        let queued = self.storage.enqueue_subagent_mailbox(
            run.id.clone(),
            self.actor.as_sender(),
            delivery_mode,
            content,
        )?;
        emit(
            self.events_tx,
            EngineEvent::SubagentMailboxUpdated {
                thread_id: run.thread_id.clone(),
                sub_run_id: run.id.clone(),
                seq: queued.seq,
                sender: queued.sender,
                delivery_mode: queued.delivery_mode,
                consumed: false,
            },
        );
        Ok(queued.seq)
    }

    fn update_run(&self, id: String, update: AgentRunUpdate) -> BistreResult<AgentRunRecord> {
        let run = self.storage.update_agent_run(id, update)?;
        emit(
            self.events_tx,
            EngineEvent::RunStateChanged { run: run.clone() },
        );
        Ok(run)
    }

    fn stop(&self, sub_run_id: &str) -> BistreResult<SubagentControlResult> {
        let _signaled = self.registry.signal_stop(sub_run_id);
        let reason = format!("stopped_by_{}", self.actor.as_sender());
        let updated = self.update_run(
            sub_run_id.to_owned(),
            AgentRunUpdate {
                status: Some(RunStatus::Stopped),
                held_by: Some(Some(self.actor.as_sender().to_owned())),
                stop_reason: Some(Some(reason.clone())),
                ..AgentRunUpdate::default()
            },
        )?;
        if matches!(self.actor, ControlActor::User) {
            emit_user_control_wakeup(self.bg_tasks, &updated, "User stopped child subagent.");
        }
        Ok(control_result(
            updated,
            SubagentControlAction::Stop,
            true,
            None,
            reason,
            None,
        ))
    }

    fn continue_run(
        self,
        run: AgentRunRecord,
        req: &SubagentControlRequest,
    ) -> BistreResult<SubagentControlResult> {
        if matches!(self.actor, ControlActor::Parent { .. })
            && run.held_by.as_deref() == Some("user")
        {
            let msg = "held_by_user: awaiting user continue".to_owned();
            return Ok(control_result(run, req.action, false, None, msg, None));
        }
        let seq = trimmed_message(req)
            .map(|text| self.enqueue_mailbox(&run, "continue", text.to_owned()))
            .transpose()?;
        if self.registry.is_active(&run.id) {
            return Ok(control_result(
                run,
                req.action,
                true,
                seq,
                "already_running".to_owned(),
                None,
            ));
        }
        let Some(env) = self.resume_env.clone() else {
            return Err(BistreError::with_detail(
                DiagnosticKey::InternalError,
                "subagent_resume_unavailable",
            ));
        };
        let updated = self.update_run(
            req.sub_run_id.clone(),
            AgentRunUpdate {
                status: Some(RunStatus::Running),
                held_by: Some(None),
                stop_reason: Some(None),
                ..AgentRunUpdate::default()
            },
        )?;
        spawn_resumed_subagent(env, updated.clone());
        Ok(control_result(
            updated,
            req.action,
            true,
            seq,
            "continued".to_owned(),
            None,
        ))
    }

    fn steer(
        &self,
        run: AgentRunRecord,
        req: &SubagentControlRequest,
    ) -> BistreResult<SubagentControlResult> {
        let content = trimmed_message(req)
            .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InvalidInput, "steer_empty"))?;
        let mode = if req.interrupt {
            "interrupt"
        } else {
            "next_step"
        };
        let seq = self.enqueue_mailbox(&run, mode, content.to_owned())?;
        if req.interrupt && !self.registry.signal_stop(&req.sub_run_id) {
            tracing::debug!(sub_run_id = %req.sub_run_id, "interrupt signal queued for inactive subagent");
        }
        Ok(control_result(
            run,
            req.action,
            true,
            Some(seq),
            format!("queued ({mode})"),
            None,
        ))
    }
}

fn trimmed_message(req: &SubagentControlRequest) -> Option<&str> {
    req.message
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

fn emit_user_control_wakeup(bg_tasks: &BackgroundTaskManager, run: &AgentRunRecord, summary: &str) {
    bg_tasks.enqueue_external_wakeup(
        &run.thread_id,
        CompletedWakeup {
            kind: WakeupKind::Subagent,
            id: run.id.clone(),
            label: "subagent_control".to_owned(),
            status: BackgroundTaskStatus::Killed,
            exit_code: None,
            duration_ms: 0,
            output_tail: summary.to_owned(),
            overflow_path: None,
        },
    );
}

/// Dispatches the parent-agent `subagent_control` tool call, attaching `SubagentResumeEnv` on Continue.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit storage, services, events, helper context, catalog, caller identity, and args."
)]
pub(crate) fn dispatch_subagent_control_tool(
    storage: &Arc<StorageHandle>,
    services: &crate::engine_runs::StreamServices,
    events_tx: &broadcast::Sender<EngineEvent>,
    helper: &crate::agent::delegate::HelperContext<'_>,
    catalog: &crate::agent::agent_tools::ActiveToolCatalog,
    thread_id: &str,
    run_id: &str,
    args: &Value,
) -> BistreResult<crate::tools::ToolExecutionOutput> {
    let req: SubagentControlRequest = serde_json::from_value(args.clone()).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_subagent_control")
    })?;
    let resume_env = (req.action == SubagentControlAction::Continue).then(|| SubagentResumeEnv {
        storage: Arc::clone(storage),
        services: services.clone(),
        events_tx: events_tx.clone(),
        provider: helper.provider.clone(),
        keys: helper.keys.clone(),
        model: helper.model.to_owned(),
        catalog: catalog.clone(),
        parent_cancel_flag: Arc::clone(helper.cancel_flag),
    });
    let res = control_subagent(
        storage,
        events_tx,
        &services.subagent_registry,
        &services.bg_tasks,
        resume_env,
        ControlActor::Parent { thread_id, run_id },
        &req,
    )?;
    let output_text = serde_json::to_string_pretty(&res).unwrap_or_else(|_| res.message.clone());
    Ok(crate::tools::ToolExecutionOutput::simple(
        "subagent_control",
        bistre_protocol::ToolRiskTier::Tier1ReversibleEdit,
        res.ok,
        res.message,
        output_text,
    ))
}
