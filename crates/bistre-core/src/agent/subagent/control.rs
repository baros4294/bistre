//! Symmetric dual-actor resumable subagent control (`stop`, `continue`, `steer`, `inspect`),
//! clean boundary stop tombstones, two-stage transcript forensics, and `v19` mailbox (`4B-2`).

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use bistre_protocol::{
    BackgroundTaskStatus, BistreError, BistreResult, DiagnosticKey, EngineEvent, NodeRecord,
    NodeRole, RunStatus, SubagentControlAction, SubagentControlRequest, SubagentControlResult,
    lock_or_recover,
};
use bistre_storage::{AgentRunUpdate, StorageHandle};
use serde_json::{Value, json};
use tokio::sync::broadcast;

use crate::bg_tasks::{BackgroundTaskManager, CompletedWakeup, WakeupKind};
use crate::events::emit;

pub(crate) use super::transcript::list_subagent_transcript;

const MAX_TOMBSTONE_OUTPUT_CHARS: usize = 1_024;

/// Actor issuing a subagent control action.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ControlActor {
    User,
    Parent,
}

impl ControlActor {
    pub(crate) const fn as_sender(self) -> &'static str {
        match self {
            Self::User => "user",
            Self::Parent => "parent",
        }
    }
}

/// Live per-child stop token registry keyed by `sub_run_id`.
#[derive(Debug, Clone, Default)]
pub(crate) struct SubagentRuntimeRegistry {
    stop_tokens: Arc<Mutex<HashMap<String, Arc<AtomicBool>>>>,
}

impl SubagentRuntimeRegistry {
    /// Registers and returns an independent per-child stop token for `sub_run_id`.
    pub(crate) fn register(&self, sub_run_id: &str) -> Arc<AtomicBool> {
        let token = Arc::new(AtomicBool::new(false));
        lock_or_recover(&self.stop_tokens, "subagent_stop_tokens")
            .insert(sub_run_id.to_owned(), Arc::clone(&token));
        token
    }

    /// Signals a running child's stop token. Returns `true` if a live token was found.
    pub(crate) fn signal_stop(&self, sub_run_id: &str) -> bool {
        let map = lock_or_recover(&self.stop_tokens, "subagent_stop_tokens");
        if let Some(tok) = map.get(sub_run_id) {
            tok.store(true, Ordering::SeqCst);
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
    json!({
        "name": "subagent_control",
        "description": "Control or inspect a child subagent (stop, continue, steer, inspect). Use mode='index' first for compact step rows, then mode='slice' for targeted step payloads.",
        "parameters": {
            "type": "object",
            "properties": {
                "sub_run_id": { "type": "string", "description": "Target child subagent run ID." },
                "action": { "type": "string", "enum": ["stop", "continue", "steer", "inspect"] },
                "message": { "type": "string", "description": "Optional steering or continuation message." },
                "interrupt": { "type": "boolean", "description": "When steering a running child, stop at clean boundary and continue immediately." },
                "mode": { "type": "string", "enum": ["index", "slice"], "description": "Two-stage forensics mode for inspect (default: index)." },
                "step_range": {
                    "type": "array",
                    "items": { "type": "integer", "minimum": 0 },
                    "minItems": 2,
                    "maxItems": 2
                },
                "max_chars": { "type": "integer", "minimum": 100, "maximum": 16000 }
            },
            "required": ["sub_run_id", "action"]
        }
    })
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
    let Some(last) = history.last_mut() else {
        return;
    };
    if last.role != NodeRole::Assistant {
        return;
    }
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
            let call_id = call
                .get("call_id")
                .and_then(Value::as_str)
                .unwrap_or("stopped_call")
                .to_owned();
            let name = call
                .get("name")
                .and_then(Value::as_str)
                .unwrap_or("tool")
                .to_owned();
            let result_meta = json!({
                "tool_result": {
                    "call_id": call_id,
                    "name": name,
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
        last.provider_meta_json = if obj.is_empty() {
            None
        } else {
            Some(meta.to_string())
        };
    }
}

/// Executes symmetric dual-actor control (`stop`, `continue`, `steer`, `inspect`) on a child run.
pub(crate) fn control_subagent(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    registry: &SubagentRuntimeRegistry,
    bg_tasks: &BackgroundTaskManager,
    actor: ControlActor,
    req: &SubagentControlRequest,
) -> BistreResult<SubagentControlResult> {
    let run = storage
        .get_agent_run(&req.sub_run_id)?
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;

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
            Ok(SubagentControlResult {
                sub_run_id: run.id,
                action: req.action,
                ok: true,
                status: run.status,
                held_by: run.held_by,
                stop_reason: run.stop_reason,
                mailbox_seq: None,
                message: format!("inspected {} transcript entries", slice.total_entries),
                inspect: Some(slice),
            })
        }
        SubagentControlAction::Stop => {
            let _signaled = registry.signal_stop(&req.sub_run_id);
            let reason = match actor {
                ControlActor::User => "stopped_by_user",
                ControlActor::Parent => "stopped_by_parent",
            };
            let updated = storage.update_agent_run(
                req.sub_run_id.clone(),
                AgentRunUpdate {
                    status: Some(RunStatus::Stopped),
                    held_by: Some(Some(actor.as_sender().to_owned())),
                    stop_reason: Some(Some(reason.to_owned())),
                    ..AgentRunUpdate::default()
                },
            )?;
            emit(
                events_tx,
                EngineEvent::RunStateChanged {
                    run: updated.clone(),
                },
            );
            if actor == ControlActor::User {
                emit_user_control_wakeup(bg_tasks, &updated, "User stopped child subagent.");
            }
            Ok(SubagentControlResult {
                sub_run_id: updated.id,
                action: req.action,
                ok: true,
                status: updated.status,
                held_by: updated.held_by,
                stop_reason: updated.stop_reason,
                mailbox_seq: None,
                message: reason.to_owned(),
                inspect: None,
            })
        }
        SubagentControlAction::Continue => {
            if actor == ControlActor::Parent && run.held_by.as_deref() == Some("user") {
                return Ok(SubagentControlResult {
                    sub_run_id: run.id,
                    action: req.action,
                    ok: false,
                    status: run.status,
                    held_by: run.held_by,
                    stop_reason: run.stop_reason,
                    mailbox_seq: None,
                    message: "held_by_user: awaiting user continue".to_owned(),
                    inspect: None,
                });
            }
            let mut seq = None;
            if let Some(msg) = req
                .message
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                let queued = storage.enqueue_subagent_mailbox(
                    req.sub_run_id.clone(),
                    actor.as_sender(),
                    "continue",
                    msg.to_owned(),
                )?;
                seq = Some(queued.seq);
                emit(
                    events_tx,
                    EngineEvent::SubagentMailboxUpdated {
                        thread_id: run.thread_id.clone(),
                        sub_run_id: run.id.clone(),
                        seq: queued.seq,
                        sender: queued.sender,
                        delivery_mode: queued.delivery_mode,
                        consumed: false,
                    },
                );
            }
            let updated = storage.update_agent_run(
                req.sub_run_id.clone(),
                AgentRunUpdate {
                    status: Some(RunStatus::Running),
                    held_by: Some(None),
                    stop_reason: Some(None),
                    ..AgentRunUpdate::default()
                },
            )?;
            emit(
                events_tx,
                EngineEvent::RunStateChanged {
                    run: updated.clone(),
                },
            );
            Ok(SubagentControlResult {
                sub_run_id: updated.id,
                action: req.action,
                ok: true,
                status: updated.status,
                held_by: updated.held_by,
                stop_reason: updated.stop_reason,
                mailbox_seq: seq,
                message: "continued".to_owned(),
                inspect: None,
            })
        }
        SubagentControlAction::Steer => {
            let content = req
                .message
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| {
                    BistreError::with_detail(DiagnosticKey::InvalidInput, "steer_empty")
                })?;
            let delivery_mode = if req.interrupt {
                "interrupt"
            } else {
                "next_step"
            };
            let queued = storage.enqueue_subagent_mailbox(
                req.sub_run_id.clone(),
                actor.as_sender(),
                delivery_mode,
                content.to_owned(),
            )?;
            if req.interrupt && !registry.signal_stop(&req.sub_run_id) {
                tracing::debug!(sub_run_id = %req.sub_run_id, "interrupt signal queued for inactive subagent");
            }
            emit(
                events_tx,
                EngineEvent::SubagentMailboxUpdated {
                    thread_id: run.thread_id.clone(),
                    sub_run_id: run.id.clone(),
                    seq: queued.seq,
                    sender: queued.sender,
                    delivery_mode: queued.delivery_mode,
                    consumed: false,
                },
            );
            Ok(SubagentControlResult {
                sub_run_id: run.id,
                action: req.action,
                ok: true,
                status: run.status,
                held_by: run.held_by,
                stop_reason: run.stop_reason,
                mailbox_seq: Some(queued.seq),
                message: format!("queued ({delivery_mode})"),
                inspect: None,
            })
        }
    }
}

fn emit_user_control_wakeup(
    bg_tasks: &BackgroundTaskManager,
    run: &bistre_protocol::AgentRunRecord,
    summary: &str,
) {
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
