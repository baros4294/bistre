//! Dual-lane steering turn-handoff helpers and turn resource meter formatting.

use bistre_protocol::{
    EngineEvent, MoneyMicros, ResolvedContextItem, SteeringLane, StoredAttachment,
};
use bistre_storage::StorageHandle;
use serde_json::Value;
use tokio::sync::broadcast;

use super::{RunTurn, Steering, emit, emit_diag, evaluate_goal_check_step};

pub(crate) fn fallback_attachment_text(stored_attachments: &[StoredAttachment]) -> String {
    stored_attachments
        .iter()
        .map(|a| format!("[Attachment: {} ({})]", a.name, a.mime_type))
        .collect::<Vec<_>>()
        .join("\n")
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
            Err(_) => "[]".to_owned(),
        };
    }
    let mut map = serde_json::Map::new();
    if !stored_attachments.is_empty()
        && let Ok(val) = bistre_protocol::to_json_value(&stored_attachments)
    {
        map.insert("attachments".to_owned(), val);
    }
    if let Ok(val) = bistre_protocol::to_json_value(&context_attachments) {
        map.insert("context_attachments".to_owned(), val);
    }
    Value::Object(map).to_string()
}

fn decode_json_vec<T: serde::de::DeserializeOwned>(val: &Value) -> Vec<T> {
    match bistre_protocol::from_json_value(val) {
        Ok(items) => items,
        Err(err) => {
            tracing::debug!(error = %err, "ignored malformed steering payload");
            Vec::new()
        }
    }
}

pub(crate) fn parse_steering_payload(
    raw: &str,
) -> (Vec<StoredAttachment>, Vec<ResolvedContextItem>) {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed == "[]" {
        return (Vec::new(), Vec::new());
    }
    let Ok(val) = serde_json::from_str::<Value>(trimmed) else {
        return (Vec::new(), Vec::new());
    };
    match val {
        Value::Array(_) => (decode_json_vec(&val), Vec::new()),
        Value::Object(ref map) => {
            let atts = map
                .get("attachments")
                .map_or_else(Vec::new, decode_json_vec);
            let ctx = map
                .get("context_attachments")
                .map_or_else(Vec::new, decode_json_vec);
            (atts, ctx)
        }
        _ => (Vec::new(), Vec::new()),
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
        let pending = match res {
            Ok(pending) if pending.is_empty() => return None,
            Ok(pending) => pending,
            Err(err) => {
                emit_diag(self.events_tx, err.key, "steering_queue_unavailable");
                return Some(Steering::Failed(None));
            }
        };
        let pending_count = if lane.is_some() {
            self.storage
                .list_pending_steering(self.thread_id)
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
        let steer_text = if parts.is_empty() {
            fallback_attachment_text(&all_attachments)
        } else {
            parts.join("\n\n")
        };
        let mut meta = serde_json::Map::new();
        meta.insert("steered_mid_run".to_owned(), Value::Bool(true));
        meta.insert(
            "steering_lane".to_owned(),
            lane.map_or(Value::Null, |l| Value::String(l.as_str().to_owned())),
        );
        meta.insert(
            crate::goal::TURN_ORIGIN_KEY.to_owned(),
            Value::String("steering".to_owned()),
        );
        meta.insert("run_id".to_owned(), Value::String(self.run_id.to_owned()));
        if !all_attachments.is_empty()
            && let Ok(val) = bistre_protocol::to_json_value(&all_attachments)
        {
            meta.insert("attachments".to_owned(), val);
        }
        if !all_context.is_empty()
            && let Ok(val) = bistre_protocol::to_json_value(&all_context)
        {
            meta.insert("context_attachments".to_owned(), val);
        }
        Some(self.continue_with(
            parent_id.to_owned(),
            &steer_text,
            Value::Object(meta).to_string(),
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
    events_tx: &broadcast::Sender<EngineEvent>,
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
