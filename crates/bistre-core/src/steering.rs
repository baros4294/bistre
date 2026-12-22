//! Dual-lane steering turn-handoff helpers and turn resource meter formatting.

use bistre_protocol::{EngineEvent, MoneyMicros, SteeringLane, SteeringMessage};
use bistre_storage::StorageHandle;
use tokio::sync::broadcast;

use super::{RunTurn, Steering, emit, emit_diag, evaluate_goal_check_step};

fn commit_drained_steering(
    run: &RunTurn<'_>,
    parent_id: String,
    step_index: &mut u32,
    pending: &[SteeringMessage],
    lane: Option<SteeringLane>,
) -> Steering {
    let pending_count = if lane.is_some() {
        run.storage
            .list_pending_steering(run.thread_id)
            .map_or(0, |v| u32::try_from(v.len()).unwrap_or(u32::MAX))
    } else {
        0
    };
    emit(
        run.events_tx,
        EngineEvent::SteeringQueueChanged {
            thread_id: run.thread_id.to_owned(),
            pending_count,
        },
    );
    let steer_text = pending
        .iter()
        .map(|m| m.content.as_str())
        .collect::<Vec<_>>()
        .join("\n\n");
    let meta = serde_json::json!({
        "steered_mid_run": true,
        "steering_lane": lane.map(SteeringLane::as_str),
        crate::goal::TURN_ORIGIN_KEY: "steering",
        "run_id": run.run_id,
    })
    .to_string();
    run.continue_with(parent_id, &steer_text, meta, "steering", step_index)
}

pub(crate) fn has_pending_steer_lane(storage: &StorageHandle, thread_id: &str) -> bool {
    match storage.has_pending_steering_in_lane(thread_id, SteeringLane::Steer) {
        Ok(found) => found,
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), thread_id, "steer-lane poll failed");
            false
        }
    }
}

fn drain_steering(
    run: &RunTurn<'_>,
    lane: Option<SteeringLane>,
) -> Result<Vec<SteeringMessage>, Steering> {
    let tid = run.thread_id.to_owned();
    let res = match lane {
        Some(l) => run.storage.drain_pending_steering_in_lane(tid, l),
        None => run.storage.drain_pending_steering(tid),
    };
    res.map_err(|err| {
        emit_diag(run.events_tx, err.key, "steering_queue_unavailable");
        Steering::Failed(None)
    })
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
    match drain_steering(&run, None) {
        Err(failed) => failed,
        Ok(pending) if pending.is_empty() => {
            evaluate_goal_check_step(&run, parent_id, step_index, policy)
        }
        Ok(pending) => commit_drained_steering(&run, parent_id, step_index, &pending, None),
    }
}

#[expect(
    clippy::too_many_arguments,
    reason = "Matches take_steering signature for tool-boundary turn-handoff commit."
)]
pub(crate) fn take_steer_lane_messages(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    thread_id: &str,
    run_id: &str,
    parent_id: String,
    step_index: &mut u32,
    total_cost: MoneyMicros,
) -> Option<Steering> {
    let lane = SteeringLane::Steer;
    let run = RunTurn {
        storage,
        events_tx,
        thread_id,
        run_id,
        total_cost,
    };
    match drain_steering(&run, Some(lane)) {
        Err(failed) => Some(failed),
        Ok(pending) if pending.is_empty() => None,
        Ok(pending) => Some(commit_drained_steering(
            &run,
            parent_id,
            step_index,
            &pending,
            Some(lane),
        )),
    }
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
        |win| {
            format!(
                "ctx {}/{} ({}%)",
                fmt_k(ctx_tokens),
                fmt_k(win),
                ctx_tokens.saturating_mul(100) / win
            )
        },
    );
    let cache_pct = cum_cached
        .saturating_mul(100)
        .checked_div(cum_in)
        .unwrap_or(0);
    let cost_part = if show_cost {
        let cents = total_cost.as_micros().max(0) / 10_000;
        format!(" | ${}.{:02}", cents / 100, cents % 100)
    } else {
        String::new()
    };
    format!(
        "[meter: turn {turn} | {ctx_part} | in {} ({cache_pct}% cached) out {}{cost_part} | {elapsed_secs}s]",
        fmt_k(cum_in),
        fmt_k(cum_out),
    )
}
