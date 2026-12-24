//! Durable subagent lifecycle finalization, run-machine stepping, and tool-intent journaling
//! (extracted from `delegate.rs`).

use bistre_protocol::{
    BackgroundTaskStatus as B, BistreResult, EngineEvent, MoneyMicros, NodeRecord, NodeRole,
    RunStatus as R, ToolRiskTier,
};
use bistre_storage::{AgentRunUpdate, StorageHandle, ToolIntentState};
use tokio::sync::broadcast;

use crate::agent::subagent::runner::Helper;
use crate::engine::run_machine::interpreter::persist_status_patch;
use crate::events::{emit, note_write};
use crate::replay_policy::StoredToolCall;
use crate::subagents::cap_subagent_summary;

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
    let input = crate::durability::ToolPreDispatchInput {
        run_id,
        step_index,
        call_id: &call.call_id,
        tool_name: &call.name,
        risk_tier: ToolRiskTier::Tier0ReadOnly,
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
    pub(crate) fn persist_transcript_node(&self, node: &NodeRecord, step_index: u32) {
        let Some(sub_id) = self.sub_run_id else {
            return;
        };
        let res = self.storage.append_subagent_transcript_node(
            sub_id.to_owned(),
            self.thread_id.to_owned(),
            node.role,
            node.content.clone(),
            node.provider_meta_json.clone(),
        );
        note_write("subagent_transcript_node", res);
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
        let (before_len, before_meta) = (
            history.len(),
            history.last().and_then(|n| n.provider_meta_json.clone()),
        );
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
}
