//! Run-loop continuation steering, goal work-check evaluation, and final run state persistence.

use super::{emit_diag, utc_now_unix_ms};
use crate::events::{emit_logged, note_write};
use crate::{
    AgentRunUpdate, EngineEvent, MoneyMicros, NodeRole, RunStepKind, StorageHandle, ToolRiskTier,
    Uuid, broadcast,
};

/// What the run does after a reply: go on with the follow-up the user queued meanwhile, stop,
/// or stop as failed (with the key, when one applies).
pub(crate) enum Steering {
    Continue {
        parent_id: String,
        stream_node_id: String,
    },
    Done,
    Failed(Option<String>),
}

pub(super) fn evaluate_goal_check_step(
    run: &RunTurn<'_>,
    parent_id: String,
    step_index: &mut u32,
    mut policy: crate::goal::GoalCheckPolicy,
) -> Steering {
    crate::goal::reconcile_live_persistent_mode(
        run.storage,
        run.events_tx,
        run.thread_id,
        &mut policy.persistent_mode,
    );
    match crate::goal::check_due_with_persistence(run.storage, run.thread_id, &parent_id, policy) {
        Ok(crate::goal::CheckAction::GoalCheck(check_num)) => {
            crate::goal::update_live_status(
                run.storage,
                run.events_tx,
                run.thread_id,
                bistre_protocol::GoalStatus::Checking,
                Some(check_num),
            );
            run.continue_with(
                parent_id,
                crate::goal::GOAL_CHECK_PROMPT,
                crate::goal::check_meta(run.run_id),
                crate::goal::GOAL_CHECK_MARK,
                step_index,
            )
        }
        Ok(crate::goal::CheckAction::GoalExhausted) => {
            crate::goal::mark_stopped_if_open(run.storage, run.events_tx, run.thread_id);
            Steering::Done
        }
        Ok(crate::goal::CheckAction::None) => Steering::Done,
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), "goal check skipped; the run ends");
            Steering::Done
        }
    }
}

/// The run that goes on with a user turn it adds itself (queued steering or a work check).
pub(crate) struct RunTurn<'a> {
    pub(crate) storage: &'a StorageHandle,
    pub(crate) events_tx: &'a broadcast::Sender<crate::BroadcastEvent>,
    pub(crate) thread_id: &'a str,
    pub(crate) run_id: &'a str,
    pub(crate) total_cost: MoneyMicros,
}

#[derive(serde::Serialize)]
struct SteeringStepInput<'a> {
    content: &'a str,
}

impl RunTurn<'_> {
    /// Saves `text` as the next user turn under `parent_id` (its step named `step_name`) and
    /// starts the next streamed turn.
    pub(crate) fn continue_with(
        &self,
        parent_id: String,
        text: &str,
        meta: String,
        step_name: &str,
        step_index: &mut u32,
    ) -> Steering {
        let Self {
            storage,
            events_tx,
            thread_id,
            run_id,
            total_cost,
        } = *self;
        let appended = storage.append_node(
            thread_id.to_owned(),
            Some(parent_id),
            NodeRole::User,
            text.to_owned(),
            Some(meta),
        );
        let steer_user_node = match appended {
            Ok(node) => node,
            Err(err) => {
                // The turn (a drained queue, or a work check) could not be saved: stop, say so.
                let key = err.key.as_key().to_owned();
                emit_diag(events_tx, err.key, "steering_append_failed");
                return Steering::Failed(Some(key));
            }
        };
        let step_input = match serde_json::to_string(&SteeringStepInput { content: text }) {
            Ok(json) => json,
            Err(err) => {
                tracing::warn!(%err, "failed to serialize steering step input");
                "{}".to_owned()
            }
        };
        *step_index = step_index.saturating_add(1);
        note_write(
            "run_step_record",
            storage.record_run_step(
                run_id.to_owned(),
                *step_index,
                RunStepKind::SteeringInjected,
                step_name.to_owned(),
                ToolRiskTier::Tier0ReadOnly,
                format!("{run_id}:steer:{step_index}"),
                bistre_protocol::RunStepStatus::Completed,
                step_input,
                "{}".to_owned(),
                0,
                Some(utc_now_unix_ms()),
            ),
        );
        let parent_id = steer_user_node.id.clone();
        let stream_node_id = Uuid::now_v7().to_string();
        let ev = EngineEvent::NodeCommitted {
            node: steer_user_node,
        };
        emit_logged(storage, events_tx, Some(thread_id.to_owned()), ev);
        // Reset the app's streaming buffer for the new turn so its deltas never join the
        // previous, already committed reply.
        let next_start = EngineEvent::RunStarted {
            thread_id: thread_id.to_owned(),
            node_id: stream_node_id.clone(),
        };
        emit_logged(storage, events_tx, Some(thread_id.to_owned()), next_start);
        note_write(
            "agent_run_update",
            crate::engine::run_machine::transitions::record_step_advance_metadata(
                storage,
                run_id,
                *step_index,
                total_cost,
            ),
        );
        Steering::Continue {
            parent_id,
            stream_node_id,
        }
    }
}

/// Saves the run's final status and updates any open goal to `Stopped` when the
/// run did not complete cleanly.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit persistence parameters from AgentRunMachine::FinalizeRun."
)]
pub(crate) fn finish_run(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    thread_id: &str,
    run_id: &str,
    final_status: bistre_protocol::RunStatus,
    error_key: Option<String>,
    step_index: u32,
    total_cost: MoneyMicros,
) {
    if final_status != bistre_protocol::RunStatus::Completed {
        crate::goal::mark_stopped_if_open(storage, events_tx, thread_id);
    }
    crate::diag_log::record(
        if error_key.is_some() { "warn" } else { "info" },
        "run",
        &format!(
            "finished status={final_status:?} steps={step_index} failed_key={}",
            error_key.as_deref().unwrap_or("none")
        ),
    );
    let patch = AgentRunUpdate {
        status: Some(final_status),
        step_index: Some(step_index),
        partial_text_buffer: Some(String::new()),
        cost_micros: Some(total_cost),
        retry_after_ms: Some(None),
        error_key: Some(error_key),
        ..AgentRunUpdate::default()
    };
    if let Err(err) = crate::engine::run_machine::transitions::transition_agent_run_emitting(
        storage,
        events_tx,
        Some(thread_id.to_owned()),
        run_id,
        patch,
        true,
    ) {
        tracing::error!(key = err.key.as_key(), "final run state write failed");
    }
}
