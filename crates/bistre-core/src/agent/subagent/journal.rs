//! Durable subagent lifecycle finalization, transcript/mailbox persistence, and tool-intent journaling.

use bistre_protocol::{
    BackgroundTaskStatus as B, BistreResult, EngineEvent, MoneyMicros, NodeRecord, NodeRole,
    RunStatus as R, stage_handoff::cap_subagent_summary,
};
use bistre_storage::{AgentRunUpdate, StorageHandle, ToolIntentState};
use serde_json::{Value, json};
use tokio::sync::broadcast;
use uuid::Uuid;

use std::sync::atomic::Ordering;

use crate::agent::subagent::runner::{ChildStopScope, Helper};
use crate::engine::run_machine::RunMachineState;
use crate::engine::run_machine::interpreter::{persist_live_status, persist_status_patch};
use crate::events::{emit, note_write};
use crate::replay_policy::{StoredToolCall, StoredToolResult};
use crate::tool_spill::spill_off_worker;

const MAX_MAILBOX_DRAIN_PER_STEP: usize = 8;

#[derive(Clone, Copy)]
pub(crate) struct HelperFinishMeta {
    pub(crate) cancelled: bool,
    pub(crate) child_stopped: bool,
    pub(crate) status_override: Option<R>,
    pub(crate) cost_micros: MoneyMicros,
}

pub(crate) fn finish_helper_run_record(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    sub_run_id: Option<&str>,
    res: &BistreResult<String>,
    meta: HelperFinishMeta,
) -> (B, String) {
    let existing = sub_run_id
        .and_then(|id| note_write("read_helper_status", storage.get_agent_run(id)))
        .flatten()
        .map(|r| r.status);
    let sum = |p: &str| {
        res.as_ref()
            .map_or_else(|e| format!("{p}: {e}"), |s| cap_subagent_summary(s))
    };
    let (bg, st, summary, err_key) = if meta.status_override == Some(R::ConflictPreserved)
        || existing == Some(R::ConflictPreserved)
    {
        (
            B::Completed,
            R::ConflictPreserved,
            sum("Conflict preserved"),
            None,
        )
    } else if meta.child_stopped || existing == Some(R::Stopped) {
        (B::Killed, R::Stopped, "Stopped".to_owned(), None)
    } else if let Some(ov) = meta.status_override {
        (B::Completed, ov, sum("Helper finished"), None)
    } else {
        match res {
            Ok(s) => (B::Completed, R::Completed, cap_subagent_summary(s), None),
            Err(e) if meta.cancelled => (
                B::Killed,
                R::Cancelled,
                format!("Cancelled: {e}"),
                Some(e.key.as_key().to_owned()),
            ),
            Err(e) => (
                B::Failed,
                R::Failed,
                format!("Helper failed: {e}"),
                Some(e.key.as_key().to_owned()),
            ),
        }
    };
    if let Some(id) = sub_run_id {
        let patch = AgentRunUpdate {
            status: Some(st),
            partial_text_buffer: Some(summary.clone()),
            cost_micros: Some(meta.cost_micros),
            error_key: Some(err_key),
            ..AgentRunUpdate::default()
        };
        persist_status_patch(storage, Some((events_tx, None, false)), id, patch);
    }
    (bg, summary)
}

pub(crate) fn journal_subagent_tool_start(
    storage: &StorageHandle,
    sub_run_id: Option<&str>,
    step_index: u32,
    call: &StoredToolCall,
) {
    let Some(run_id) = sub_run_id else { return };
    let raw = Some(call.arguments_json.trim())
        .filter(|s| !s.is_empty())
        .unwrap_or("{}");
    let risk_tier = crate::tools::classify_tool_risk(
        &call.name,
        &serde_json::from_str::<Value>(raw).unwrap_or(Value::Null),
    );
    let input = crate::durability::ToolPreDispatchInput {
        run_id,
        step_index,
        call_id: &call.call_id,
        tool_name: &call.name,
        risk_tier,
        arguments_json: &call.arguments_json,
        now_ms: crate::engine_runs::utc_now_unix_ms(),
    };
    note_write(
        "subagent_tool_pre_dispatch",
        crate::durability::begin_tool_pre_dispatch(storage, &input),
    );
}

pub(crate) fn journal_subagent_tool_finish(
    storage: &StorageHandle,
    sub_run_id: Option<&str>,
    call_id: &str,
    is_error: bool,
) {
    let Some(sub_id) = sub_run_id else { return };
    let state = if is_error {
        ToolIntentState::Failed
    } else {
        ToolIntentState::Completed
    };
    let now = crate::engine_runs::utc_now_unix_ms();
    note_write(
        "subagent_tool_intent_finish",
        storage.transition_tool_execution_intent(sub_id.to_owned(), call_id.to_owned(), state, now),
    );
}

impl Helper<'_> {
    pub(crate) fn node(&self, role: NodeRole, content: String, meta: Option<Value>) -> NodeRecord {
        crate::events::make_node(
            (Uuid::now_v7().to_string(), self.thread_id, None),
            role,
            content,
            meta.map(|m| m.to_string()),
            self.services.now_unix_ms(),
        )
    }

    pub(crate) fn persist_transcript_node(&self, node: &NodeRecord, step_index: u32) {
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

    pub(crate) fn persist_reconciled_stop(
        &self,
        history: &mut Vec<NodeRecord>,
        partial: Option<&str>,
        step: u32,
    ) {
        let before_len = history.len();
        let before_meta = history.last().and_then(|n| n.provider_meta_json.clone());
        crate::agent::subagent::reconcile_stopped_transcript(history, partial);
        if history.len() > before_len {
            for node in history.get(before_len..).unwrap_or_default() {
                self.persist_transcript_node(node, step);
            }
        } else if let Some(sub_id) = self.sub_run_id
            && let Some(last) = history.last()
            && last.provider_meta_json != before_meta
        {
            note_write(
                "reconcile_stopped_meta",
                self.storage.update_last_subagent_transcript_meta(
                    sub_id.to_owned(),
                    last.provider_meta_json.clone(),
                ),
            );
        }
    }

    pub(crate) fn drain_mailbox(&self, history: &mut Vec<NodeRecord>, step: u32) {
        let Some(sub_id) = self.sub_run_id else {
            return;
        };
        for _ in 0..MAX_MAILBOX_DRAIN_PER_STEP {
            let msg = match self
                .storage
                .consume_next_subagent_mailbox(sub_id.to_owned(), i64::from(step))
            {
                Ok(Some(m)) => m,
                Ok(None) => break,
                Err(err) => {
                    tracing::warn!(key = err.key.as_key(), "subagent mailbox drain failed");
                    break;
                }
            };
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
    }
    pub(crate) fn record_assistant_tool_turn(
        &self,
        history: &mut Vec<NodeRecord>,
        res: &crate::providers::StreamOutcome,
        step_index: u32,
    ) {
        let mut meta = json!({ "tool_calls": &res.tool_calls });
        if !res.reasoning_blocks.is_empty()
            && let Some(obj) = meta.as_object_mut()
            && let Ok(blocks) = serde_json::to_value(&res.reasoning_blocks)
        {
            obj.insert("reasoning_blocks".to_owned(), blocks);
        }
        let asst_node = self.node(NodeRole::Assistant, res.full_text.clone(), Some(meta));
        self.persist_transcript_node(&asst_node, step_index);
        history.push(asst_node);
    }

    pub(crate) fn apply_machine_effects(&self, effects: &[crate::engine::run_machine::RunEffect]) {
        use crate::engine::run_machine::RunEffect as E;
        for effect in effects {
            match effect {
                E::TransitionStatus { to, error_key, .. } => {
                    if let Some(sub_id) = self.sub_run_id {
                        persist_live_status(
                            self.storage,
                            Some((self.events_tx, None)),
                            sub_id,
                            *to,
                            error_key.clone(),
                        );
                    }
                }
                E::EmitDiagnostic { key, detail_code } => {
                    crate::events::emit_diag(self.events_tx, *key, detail_code.clone());
                }
                _ => {}
            }
        }
    }

    pub(crate) fn prepare_step(&self, history: &mut Vec<NodeRecord>, step: u32, cost: MoneyMicros) {
        self.drain_mailbox(history, step);
        if history.len() > 24 {
            let keep_tail = history.split_off(history.len().saturating_sub(10));
            let sum = crate::compaction::compact_subagent_history_summary(
                history,
                &self.cfg.handoff_ledgers,
            );
            *history = vec![self.node(NodeRole::User, sum, None)];
            history.extend(keep_tail);
        }
        if let Some(sub_id) = self.sub_run_id {
            let patch = AgentRunUpdate {
                step_index: Some(step.saturating_add(1)),
                cost_micros: Some(cost),
                ..AgentRunUpdate::default()
            };
            persist_status_patch(
                self.storage,
                Some((self.events_tx, None, false)),
                sub_id,
                patch,
            );
        }
    }

    pub(crate) fn tombstone_remaining(
        &self,
        history: &mut Vec<NodeRecord>,
        first: StoredToolCall,
        rest: impl Iterator<Item = StoredToolCall>,
        step_index: u32,
    ) {
        for call in std::iter::once(first).chain(rest) {
            let meta = stopped_tool_result_meta(&call.call_id, &call.name);
            let node = self.node(NodeRole::Tool, "[stopped_by_user]".to_owned(), Some(meta));
            self.persist_transcript_node(&node, step_index);
            history.push(node);
        }
    }

    pub(crate) fn pause_for_interrupt(
        &self,
        stop_scope: &ChildStopScope<'_>,
        history: &mut Vec<NodeRecord>,
        step: u32,
    ) {
        stop_scope.combined.store(false, Ordering::SeqCst);
        self.persist_reconciled_stop(history, None, step);
        self.drain_mailbox(history, step);
    }

    fn take_boundary_stop(
        &self,
        stop_scope: &ChildStopScope<'_>,
        history: &mut Vec<NodeRecord>,
        call: StoredToolCall,
        iter: impl Iterator<Item = StoredToolCall>,
        step_index: u32,
    ) -> Option<(bool, bool)> {
        if !self.is_cancelled(stop_scope) && !stop_scope.take_interrupt() {
            return None;
        }
        let stopped = self.is_cancelled(stop_scope);
        if stopped {
            stop_scope.combined.store(true, Ordering::SeqCst);
        }
        self.tombstone_remaining(history, call, iter, step_index);
        Some((stopped, !stopped))
    }

    pub(crate) async fn append_tool_results(
        &self,
        machine: &mut RunMachineState,
        history: &mut Vec<NodeRecord>,
        calls: Vec<StoredToolCall>,
        step_index: u32,
        stop_scope: &ChildStopScope<'_>,
    ) -> (bool, bool, bool, bool) {
        let (mut any_ok, mut any_failed, mut stopped, mut interrupted) =
            (false, false, false, false);
        let mut iter = calls.into_iter();
        while let Some(call) = iter.next() {
            if let Some((s, i)) =
                self.take_boundary_stop(stop_scope, history, call.clone(), iter.clone(), step_index)
            {
                (stopped, interrupted) = (s, i);
                break;
            }
            journal_subagent_tool_start(self.storage, self.sub_run_id, step_index, &call);
            let (raw_text, is_error) = match self
                .execute_subagent_tool_call(machine, &call, stop_scope)
                .await
            {
                Ok(out) => (out.output_text, !out.ok),
                Err(err) => (format!("Error: {}", err.key.as_key()), true),
            };
            journal_subagent_tool_finish(self.storage, self.sub_run_id, &call.call_id, is_error);
            if let Some((s, i)) =
                self.take_boundary_stop(stop_scope, history, call.clone(), iter.clone(), step_index)
            {
                (stopped, interrupted) = (s, i);
                break;
            }
            any_failed |= is_error;
            any_ok |= !is_error;
            let text = spill_off_worker(
                &self.services.data_dir,
                self.thread_id,
                &call.call_id,
                &raw_text,
            )
            .await;
            let result = StoredToolResult {
                call_id: call.call_id,
                name: call.name,
                is_error,
                media_attachments: Vec::new(),
            };
            let tool_node = self.node(NodeRole::Tool, text, Some(json!({ "tool_result": result })));
            self.persist_transcript_node(&tool_node, step_index);
            history.push(tool_node);
        }
        (stopped, interrupted, any_ok, any_failed && !any_ok)
    }
}

pub(crate) fn stopped_tool_result_meta(call_id: &str, name: &str) -> Value {
    json!({
        "tool_result": {
            "call_id": call_id,
            "name": name,
            "is_error": true,
            "status": "stopped_by_user",
            "media_attachments": [],
        }
    })
}
