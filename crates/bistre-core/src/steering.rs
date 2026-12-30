//! Dual-lane steering turn-handoff helpers and turn resource meter formatting.

use std::fmt;

use bistre_protocol::{
    EngineEvent, MoneyMicros, ResolvedContextItem, SteeringLane, StoredAttachment,
};
use bistre_storage::StorageHandle;
use serde::de::{DeserializeOwned, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;
use tokio::sync::broadcast;

use super::{RunTurn, Steering, emit, emit_diag, evaluate_goal_check_step};

pub(crate) fn fallback_attachment_text(stored_attachments: &[StoredAttachment]) -> String {
    stored_attachments
        .iter()
        .map(|a| format!("[Attachment: {} ({})]", a.name, a.mime_type))
        .collect::<Vec<_>>()
        .join("\n")
}

fn slice_is_empty<T>(items: &[T]) -> bool {
    items.is_empty()
}

#[derive(Serialize)]
struct EncodedSteeringPayload<'a> {
    #[serde(skip_serializing_if = "slice_is_empty")]
    attachments: &'a [StoredAttachment],
    context_attachments: &'a [ResolvedContextItem],
}

#[derive(Serialize)]
struct SteeringTurnMeta<'a> {
    steered_mid_run: bool,
    steering_lane: Option<&'a str>,
    origin: &'static str,
    run_id: &'a str,
    #[serde(skip_serializing_if = "slice_is_empty")]
    attachments: &'a [StoredAttachment],
    #[serde(skip_serializing_if = "slice_is_empty")]
    context_attachments: &'a [ResolvedContextItem],
}

pub(crate) fn encode_steering_payload(
    stored_attachments: &[StoredAttachment],
    context_attachments: &[ResolvedContextItem],
) -> String {
    if stored_attachments.is_empty() && context_attachments.is_empty() {
        return "[]".to_owned();
    }
    if context_attachments.is_empty() {
        return match serde_json::to_string(stored_attachments) {
            Ok(json) => json,
            Err(err) => {
                tracing::warn!(error = %err, "failed to serialize steering attachments");
                "[]".to_owned()
            }
        };
    }
    let payload = EncodedSteeringPayload {
        attachments: stored_attachments,
        context_attachments,
    };
    match serde_json::to_string(&payload) {
        Ok(json) => json,
        Err(err) => {
            tracing::warn!(error = %err, "failed to serialize steering payload");
            "{}".to_owned()
        }
    }
}

fn decode_tolerant_seq<'de, T, A>(mut seq: A) -> Result<Vec<T>, A::Error>
where
    T: DeserializeOwned,
    A: SeqAccess<'de>,
{
    let mut items = Vec::new();
    while let Some(raw) = seq.next_element::<&'de RawValue>()? {
        match serde_json::from_str::<T>(raw.get()) {
            Ok(item) => items.push(item),
            Err(err) => {
                tracing::debug!(error = %err, "ignored malformed steering payload item");
            }
        }
    }
    Ok(items)
}

struct TolerantVec<T>(Vec<T>);

impl<'de, T: DeserializeOwned> Deserialize<'de> for TolerantVec<T> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct SeqOrIgnore<T>(std::marker::PhantomData<T>);

        impl<'de, T: DeserializeOwned> Visitor<'de> for SeqOrIgnore<T> {
            type Value = TolerantVec<T>;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a JSON array or ignored value")
            }

            fn visit_seq<A: SeqAccess<'de>>(self, seq: A) -> Result<Self::Value, A::Error> {
                Ok(TolerantVec(decode_tolerant_seq(seq)?))
            }

            fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                Ok(TolerantVec(Vec::new()))
            }

            fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
                Ok(TolerantVec(Vec::new()))
            }

            fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
                Ok(TolerantVec(Vec::new()))
            }

            fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                Ok(TolerantVec(Vec::new()))
            }

            fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> {
                Ok(TolerantVec(Vec::new()))
            }

            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(TolerantVec(Vec::new()))
            }

            fn visit_none<E>(self) -> Result<Self::Value, E> {
                Ok(TolerantVec(Vec::new()))
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(TolerantVec(Vec::new()))
            }
        }

        deserializer.deserialize_any(SeqOrIgnore(std::marker::PhantomData))
    }
}

struct DecodedSteeringPayload {
    attachments: Vec<StoredAttachment>,
    context_attachments: Vec<ResolvedContextItem>,
}

impl<'de> Deserialize<'de> for DecodedSteeringPayload {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct PayloadVisitor;

        impl<'de> Visitor<'de> for PayloadVisitor {
            type Value = DecodedSteeringPayload;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a steering payload array or object")
            }

            fn visit_seq<A: SeqAccess<'de>>(self, seq: A) -> Result<Self::Value, A::Error> {
                Ok(DecodedSteeringPayload {
                    attachments: decode_tolerant_seq(seq)?,
                    context_attachments: Vec::new(),
                })
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut attachments = Vec::new();
                let mut context_attachments = Vec::new();
                while let Some(key) = map.next_key::<String>()? {
                    match key.as_str() {
                        "attachments" => {
                            attachments = map.next_value::<TolerantVec<StoredAttachment>>()?.0;
                        }
                        "context_attachments" => {
                            context_attachments =
                                map.next_value::<TolerantVec<ResolvedContextItem>>()?.0;
                        }
                        _ => {
                            let _ignored = map.next_value::<IgnoredAny>()?;
                        }
                    }
                }
                Ok(DecodedSteeringPayload {
                    attachments,
                    context_attachments,
                })
            }
        }

        deserializer.deserialize_any(PayloadVisitor)
    }
}

pub(crate) fn parse_steering_payload(
    raw: &str,
) -> (Vec<StoredAttachment>, Vec<ResolvedContextItem>) {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed == "[]" {
        return (Vec::new(), Vec::new());
    }
    match serde_json::from_str::<DecodedSteeringPayload>(trimmed) {
        Ok(decoded) => (decoded.attachments, decoded.context_attachments),
        Err(err) => {
            tracing::debug!(error = %err, "ignored malformed steering payload");
            (Vec::new(), Vec::new())
        }
    }
}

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
            // Preserve strict FIFO within each lane while prioritizing Steer over FollowUp.
            pending.sort_by_key(|msg| match msg.lane {
                SteeringLane::Steer => 0_u8,
                SteeringLane::FollowUp => 1_u8,
            });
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

#[expect(
    clippy::too_many_arguments,
    reason = "Steering and goal-check handoff needs policy flags to avoid premature or illegal rehooking."
)]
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

#[expect(
    clippy::too_many_arguments,
    reason = "Pure formatting helper taking immutable run counters."
)]
pub(crate) fn format_turn_meter(
    turn: u32,
    ctx_tokens: u64,
    ctx_window: Option<u64>,
    cum_in: u64,
    cum_cached: u64,
    cum_out: u64,
    total_cost: MoneyMicros,
    show_cost: bool,
    elapsed_secs: u64,
) -> String {
    let fmt_k = |n: u64| {
        if n >= 1_000 {
            format!("{}.{}k", n / 1_000, (n % 1_000) / 100)
        } else {
            n.to_string()
        }
    };
    let ctx_part = ctx_window.filter(|&w| w > 0).map_or_else(
        || format!("ctx {}", fmt_k(ctx_tokens)),
        |w| {
            format!(
                "ctx {}/{} ({}%)",
                fmt_k(ctx_tokens),
                fmt_k(w),
                ctx_tokens.saturating_mul(100) / w
            )
        },
    );
    let cache_pct = cum_cached
        .saturating_mul(100)
        .checked_div(cum_in)
        .unwrap_or(0);
    let cost_part = if show_cost {
        let c = total_cost.as_micros().max(0) / 10_000;
        format!(" | ${}.{:02}", c / 100, c % 100)
    } else {
        String::new()
    };
    format!(
        "[meter: turn {turn} | {ctx_part} | in {} ({cache_pct}% cached) out {}{cost_part} | {elapsed_secs}s]",
        fmt_k(cum_in),
        fmt_k(cum_out),
    )
}

#[cfg(test)]
mod tests {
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
    fn parse_steering_payload_handles_legacy_array_object_and_malformed_items()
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
    fn steering_drain_prioritizes_steer_lane_preserves_fifo_and_excludes_cancelled()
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
    fn steering_lane_drain_reports_remaining_and_skips_malformed_empty_payload()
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
