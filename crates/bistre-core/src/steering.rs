//! Dual-lane steering turn-handoff helpers and turn resource meter formatting.

use bistre_protocol::{EngineEvent, MoneyMicros, SteeringLane};
pub(crate) use bistre_runtime::steering::{
    SteeringTurnMeta, encode_steering_payload, fallback_attachment_text, format_turn_meter,
    parse_steering_payload, sort_steering_messages_by_lane,
};
use bistre_storage::StorageHandle;
use tokio::sync::broadcast;

use super::{RunTurn, Steering, emit, emit_diag, evaluate_goal_check_step};

impl RunTurn<'_> {
    pub(crate) fn take_steering_in_lane(
        &self,
        parent_id: &str,
        step_index: &mut u32,
        lane: Option<SteeringLane>,
    ) -> Option<Steering> {
        let tid = self.thread_id.to_owned();
        let res = match lane {
            Some(l) => self.storage.drain_pending_steering_in_lane(tid, l),
            None => self.storage.drain_pending_steering(tid),
        };
        let mut pending = match res {
            Ok(pending) if pending.is_empty() => return None,
            Ok(pending) => pending,
            Err(err) => {
                emit_diag(self.events_tx, err.key, "steering_queue_unavailable");
                return Some(Steering::Failed(None));
            }
        };
        if lane.is_none() {
            sort_steering_messages_by_lane(&mut pending);
        }
        let pending_count = if lane.is_some() {
            self.storage
                .list_pending_steering(self.thread_id)
                .inspect_err(|err| {
                    tracing::warn!(
                        key = err.key.as_key(),
                        thread_id = self.thread_id,
                        "steering pending count lookup failed"
                    );
                })
                .map_or(0, |v| u32::try_from(v.len()).unwrap_or(u32::MAX))
        } else {
            0
        };
        emit(
            self.events_tx,
            EngineEvent::SteeringQueueChanged {
                thread_id: self.thread_id.to_owned(),
                pending_count,
            },
        );
        let mut all_attachments = Vec::new();
        let mut all_context = Vec::new();
        let mut parts = Vec::new();
        for msg in &pending {
            let trimmed = msg.content.trim();
            if !trimmed.is_empty() {
                parts.push(trimmed);
            }
            let (atts, ctx) = parse_steering_payload(&msg.attachments_json);
            all_attachments.extend(atts);
            all_context.extend(ctx);
        }
        if parts.is_empty() && all_attachments.is_empty() && all_context.is_empty() {
            tracing::debug!(
                thread_id = self.thread_id,
                "drained steering messages had no usable content or attachments"
            );
            return None;
        }
        let steer_text = if parts.is_empty() {
            fallback_attachment_text(&all_attachments)
        } else {
            parts.join("\n\n")
        };
        let meta = SteeringTurnMeta {
            steered_mid_run: true,
            steering_lane: lane.map(SteeringLane::as_str),
            origin: "steering",
            run_id: self.run_id,
            attachments: &all_attachments,
            context_attachments: &all_context,
        };
        let meta_json = match serde_json::to_string(&meta) {
            Ok(json) => json,
            Err(err) => {
                tracing::warn!(error = %err, "failed to serialize steering turn metadata");
                "{}".to_owned()
            }
        };
        Some(self.continue_with(
            parent_id.to_owned(),
            &steer_text,
            meta_json,
            "steering",
            step_index,
        ))
    }
}

pub(crate) fn has_pending_steer_lane(storage: &StorageHandle, thread_id: &str) -> bool {
    storage
        .has_pending_steering_in_lane(thread_id, SteeringLane::Steer)
        .inspect_err(|e| tracing::warn!(key = e.key.as_key(), thread_id, "steer-lane poll failed"))
        .unwrap_or(false)
}

pub(crate) fn take_steering(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    thread_id: &str,
    run_id: &str,
    parent_id: String,
    step_index: &mut u32,
    total_cost: MoneyMicros,
    policy: crate::goal::GoalCheckPolicy,
) -> Steering {
    let run = RunTurn {
        storage,
        events_tx,
        thread_id,
        run_id,
        total_cost,
    };
    run.take_steering_in_lane(&parent_id, step_index, None)
        .unwrap_or_else(|| evaluate_goal_check_step(&run, parent_id, step_index, policy))
}

#[cfg(test)]
mod tests {
    use bistre_protocol::StoredAttachment;

    use super::*;

    fn sample_att(id: &str) -> StoredAttachment {
        StoredAttachment {
            id: id.to_owned(),
            name: "doc.txt".to_owned(),
            mime_type: "text/plain".to_owned(),
            blob_rel_path: "attachments/abc.txt".to_owned(),
            size_bytes: 12,
            blake3_hex: "abc".to_owned(),
        }
    }

    #[test]
    fn parse_steering_payload_handles_legacy_array_object_malformed()
    -> Result<(), Box<dyn std::error::Error>> {
        let att = sample_att("att_1");
        let att_json = serde_json::to_string(&att)?;
        let encoded_legacy = encode_steering_payload(std::slice::from_ref(&att), &[]);
        let (atts, ctx) = parse_steering_payload(&encoded_legacy);
        assert_eq!(atts.len(), 1);
        assert_eq!(ctx.len(), 0);

        let mixed_legacy = format!(r#"[{att_json},"bad_item",{{}}]"#);
        let (atts, ctx) = parse_steering_payload(&mixed_legacy);
        assert_eq!(atts.len(), 1);
        assert_eq!(ctx.len(), 0);

        let mixed_obj =
            format!(r#"{{"attachments":[{att_json},123],"context_attachments":[{{"bad":true}}]}}"#);
        let (atts, ctx) = parse_steering_payload(&mixed_obj);
        assert_eq!(atts.len(), 1);
        assert_eq!(ctx.len(), 0);
        assert_eq!(crate::goal::TURN_ORIGIN_KEY, "origin");
        Ok(())
    }

    #[test]
    fn steering_drain_prioritizes_steer_lane_preserves_fifo_excludes()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
        let thread = storage.create_thread(
            None,
            "Steering Ordering",
            bistre_protocol::ThreadMode::Act,
            None,
            None,
        )?;
        let root = storage.append_node(
            thread.id.clone(),
            None,
            bistre_protocol::NodeRole::User,
            "initial".to_owned(),
            None,
        )?;
        let _f1 = storage.enqueue_steering_message(
            thread.id.clone(),
            None,
            "follow-1",
            "[]".to_owned(),
            SteeringLane::FollowUp,
        )?;
        let cancelled = storage.enqueue_steering_message(
            thread.id.clone(),
            None,
            "cancel-me",
            "[]".to_owned(),
            SteeringLane::Steer,
        )?;
        let _s1 = storage.enqueue_steering_message(
            thread.id.clone(),
            None,
            "steer-1",
            "[]".to_owned(),
            SteeringLane::Steer,
        )?;
        let _s2 = storage.enqueue_steering_message(
            thread.id.clone(),
            None,
            "steer-2",
            "[]".to_owned(),
            SteeringLane::Steer,
        )?;
        storage.delete_steering_message(cancelled.id)?;

        let (events_tx, mut rx) = broadcast::channel(16);
        let run = RunTurn {
            storage: &storage,
            events_tx: &events_tx,
            thread_id: &thread.id,
            run_id: "run-1",
            total_cost: MoneyMicros(0),
        };
        let mut step_index = 1_u32;
        let outcome = run.take_steering_in_lane(&root.id, &mut step_index, None);
        assert!(matches!(outcome, Some(Steering::Continue { .. })));

        let ev = rx.try_recv()?.into_event();
        assert!(matches!(
            ev,
            EngineEvent::SteeringQueueChanged {
                pending_count: 0,
                ..
            }
        ));
        let nodes = storage.list_nodes(&thread.id)?;
        let injected = nodes
            .iter()
            .find(|n| n.parent_id.as_deref() == Some(root.id.as_str()))
            .ok_or("expected injected steering node")?;
        assert_eq!(injected.content, "steer-1\n\nsteer-2\n\nfollow-1");
        assert_eq!(storage.list_pending_steering(&thread.id)?.len(), 0);
        Ok(())
    }

    #[test]
    fn steering_lane_drain_reports_remaining_skips_malformed_empty()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
        let thread = storage.create_thread(
            None,
            "Lane Count",
            bistre_protocol::ThreadMode::Act,
            None,
            None,
        )?;
        let root = storage.append_node(
            thread.id.clone(),
            None,
            bistre_protocol::NodeRole::User,
            "initial".to_owned(),
            None,
        )?;
        let _fu = storage.enqueue_steering_message(
            thread.id.clone(),
            None,
            "later",
            "[]".to_owned(),
            SteeringLane::FollowUp,
        )?;
        let _bad = storage.enqueue_steering_message(
            thread.id.clone(),
            None,
            "   ",
            "not-json".to_owned(),
            SteeringLane::Steer,
        )?;

        let (events_tx, mut rx) = broadcast::channel(16);
        let run = RunTurn {
            storage: &storage,
            events_tx: &events_tx,
            thread_id: &thread.id,
            run_id: "run-2",
            total_cost: MoneyMicros(0),
        };
        let mut step_index = 1_u32;
        let outcome =
            run.take_steering_in_lane(&root.id, &mut step_index, Some(SteeringLane::Steer));
        assert!(outcome.is_none());
        let ev = rx.try_recv()?.into_event();
        assert!(matches!(
            ev,
            EngineEvent::SteeringQueueChanged {
                pending_count: 1,
                ..
            }
        ));
        assert_eq!(storage.list_nodes(&thread.id)?.len(), 1);
        assert_eq!(storage.list_pending_steering(&thread.id)?.len(), 1);
        Ok(())
    }
}
