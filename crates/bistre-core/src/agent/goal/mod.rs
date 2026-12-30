//! Goal mode: a chat's goal, which the model works toward across its steps and closes with
//! `goal_complete`. A reply that ends while the goal is open gets a work check, a user turn
//! that sends the model back to the goal, at most [`MAX_GOAL_CHECKS`] times per message the
//! user wrote.

mod checks;

use std::sync::LazyLock;

use bistre_protocol::{BistreResult, EngineEvent, GoalStatus, ThreadMode, TrustPreset};
use bistre_storage::StorageHandle;
use serde_json::Value;
use tokio::sync::broadcast;

use crate::{
    agent_tools::{ActiveToolCatalog, ToolPermission, WireFunctionDef},
    events::emit,
    tools::ToolExecutionOutput,
    turn_context::utc_now_unix_ms,
};

pub use bistre_protocol::ThreadGoal;
pub(crate) use checks::{CheckAction, GoalCheckPolicy, check_due_with_persistence, check_meta};
pub use checks::{
    active_goal_reminder, has_goal_chain_drift, human_turn_meta, inject_goal_reminder,
    is_goal_reminder, is_human_user_turn, tools_wire_has_goal_complete,
};
#[cfg(test)]
pub(crate) use checks::{append_prompt, check_due_with_policy};

/// The tool that closes the goal.
pub const GOAL_COMPLETE: &str = "goal_complete";
/// Longest goal, in characters.
pub const MAX_GOAL_CHARS: usize = 2_000;
/// Longest summary `goal_complete` keeps, in characters.
const MAX_GOAL_SUMMARY_CHARS: usize = 4_000;
/// Work checks sent after one message the user wrote, before the run stops.
pub const MAX_GOAL_CHECKS: usize = 3;
/// Hard ceiling on user-configured work checks (`--checks N`).
pub const MAX_CONFIGURABLE_GOAL_CHECKS: u32 = 10;
/// The node metadata mark of a work check.
pub const GOAL_CHECK_MARK: &str = "goal_check";
/// Metadata key recording positive turn origin (`"human"`, `"goal_check"`, `"steering"`, etc.).
pub const TURN_ORIGIN_KEY: &str = "origin";
/// Positive origin value for human-authored user turns (resets per-turn goal check budgets).
pub const ORIGIN_HUMAN: &str = "human";
/// Metadata mark for an ephemeral trailing goal reminder injected outside `frozen_system_prompt`.
pub const GOAL_REMINDER_MARK: &str = "goal_reminder";
/// Deterministic synthetic node id for an ephemeral trailing goal reminder.
pub const GOAL_REMINDER_NODE_ID: &str = "goal-reminder-ephemeral";
/// The `kv_meta` key prefix for per-thread Persistent Mode override (`"1"` or `"0"`).
pub const PERSISTENT_KEY_PREFIX: &str = "thread_persistent:";
/// The `kv_meta` key prefix; the chat id follows.
pub(crate) const KEY_PREFIX: &str = "thread_goal:";

const fn default_max_checks() -> u32 {
    3
}

/// The user turn a work check sends for an explicit open goal.
pub(crate) const GOAL_CHECK_PROMPT: &str = "The goal is still open. Compare the work against the goal using concrete evidence. Continue any unfinished or unchecked part; once every part is verified, stop polishing and call `goal_complete`.";

static GOAL_COMPLETE_SCHEMA: LazyLock<WireFunctionDef> = LazyLock::new(|| {
    crate::tools::parse_tool_def(
        "goal_complete",
        "Mark the chat's goal complete. Call it only when every part is done and checked.",
        r#"{"type":"object","properties":{"summary":{"type":"string","description":"What was done."},"verification":{"type":"string","description":"How each part was checked."}},"required":["summary","verification"]}"#,
    )
});

pub(super) fn load_settings_or_warn(
    storage: &StorageHandle,
    thread_id: &str,
    msg: &str,
) -> Option<bistre_protocol::AppSettings> {
    match storage.load_settings() {
        Ok(settings) => Some(settings),
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), thread_id, "{msg}");
            None
        }
    }
}

/// Whether Persistent Mode is active for `thread_id` (per-thread override in `kv_meta`, falling
/// back to global `AppSettings.persistent_mode`, default `true`).
#[must_use]
pub fn is_persistent_mode(storage: &StorageHandle, thread_id: &str) -> bool {
    let key = format!("{PERSISTENT_KEY_PREFIX}{thread_id}");
    match storage.get_kv_meta(&key) {
        Ok(Some(raw)) => match raw.trim() {
            "0" | "false" => return false,
            "1" | "true" => return true,
            _ => {}
        },
        Ok(None) => {}
        Err(err) => crate::events::warn_err(
            &err,
            "persistent mode override unreadable; falling back to global setting",
        ),
    }
    load_settings_or_warn(
        storage,
        thread_id,
        "settings unreadable for persistent mode; defaulting to false fail-closed",
    )
    .is_some_and(|s| s.persistent_mode)
}

fn key(thread_id: &str) -> String {
    format!("{KEY_PREFIX}{thread_id}")
}

/// Decodes a raw `thread_goal:<id>` JSON payload, failing closed on malformed JSON.
pub(crate) fn decode(raw: Option<&str>) -> BistreResult<Option<ThreadGoal>> {
    ThreadGoal::decode_json(raw)
}

/// The chat's goal; `None` when none is set. A stored value that does not parse is an error.
pub fn load(storage: &StorageHandle, thread_id: &str) -> BistreResult<Option<ThreadGoal>> {
    let raw = storage.get_kv_meta(&key(thread_id))?;
    decode(raw.as_deref())
}

fn save(storage: &StorageHandle, thread_id: &str, goal: &ThreadGoal) -> BistreResult<()> {
    let encoded =
        serde_json::to_string(goal).map_err(|_| crate::tool_spill::err_internal("goal_encode"))?;
    storage.set_kv_meta(key(thread_id), encoded)
}

/// The open goal that runs work toward: set, not complete, and in `ThreadMode::Act`.
pub(super) fn open_goal(
    storage: &StorageHandle,
    thread_id: &str,
    mode: ThreadMode,
) -> Option<ThreadGoal> {
    if mode != ThreadMode::Act {
        return None;
    }
    match load(storage, thread_id) {
        Ok(goal) => goal.filter(|g| !g.completed),
        Err(err) => {
            crate::events::warn_err(&err, "chat goal unreadable; runs go on without it");
            None
        }
    }
}

/// Broadcasts the current goal state to UI subscribers immediately.
pub(crate) fn emit_goal_updated(
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    thread_id: &str,
    goal: Option<&ThreadGoal>,
) {
    let ev = EngineEvent::GoalUpdated {
        thread_id: thread_id.to_owned(),
        objective: goal.map_or_else(String::new, |g| g.objective.clone()),
        status: goal.map_or(GoalStatus::Stopped, |g| {
            if g.completed {
                GoalStatus::Completed
            } else {
                g.status
            }
        }),
        completed: goal.is_some_and(|g| g.completed),
        summary: goal.map_or_else(String::new, |g| g.summary.clone()),
        verification: goal.map_or_else(String::new, |g| g.verification.clone()),
        check_count: goal.map_or(0, |g| g.check_count),
        max_checks: goal.map_or_else(default_max_checks, |g| g.max_checks),
    };
    emit(events_tx, ev);
}

/// Parses an optional leading `--checks N` flag from `/goal` text.
fn parse_objective_and_checks(raw: &str) -> (u32, &str) {
    let trimmed = raw.trim();
    if let Some(rest) = trimmed.strip_prefix("--checks ") {
        let mut parts = rest.trim_start().splitn(2, char::is_whitespace);
        if let Some(num_str) = parts.next()
            && let Ok(n) = num_str.parse::<u32>()
        {
            let body = parts.next().unwrap_or("").trim();
            return (n.clamp(1, MAX_CONFIGURABLE_GOAL_CHECKS), body);
        }
    }
    (default_max_checks(), trimmed)
}

/// Sets a new open goal for the chat; blank text clears it. Control characters are dropped
/// (newlines kept), so a pasted goal cannot add prompt structure.
pub fn set_objective(
    storage: &StorageHandle,
    thread_id: &str,
    objective: &str,
) -> BistreResult<Option<ThreadGoal>> {
    let clean: String = objective
        .chars()
        .filter(|c| !c.is_control() || *c == '\n')
        .collect();
    let (max_checks, clean) = parse_objective_and_checks(&clean);
    if clean.is_empty() {
        storage.delete_kv_meta(key(thread_id))?;
        return Ok(None);
    }
    if clean.chars().count() > MAX_GOAL_CHARS {
        return Err(crate::tool_spill::err_invalid("goal_too_long"));
    }
    let goal = ThreadGoal {
        objective: clean.to_owned(),
        completed: false,
        summary: String::new(),
        verification: String::new(),
        status: GoalStatus::Active,
        check_count: 0,
        max_checks,
        updated_at_ms: utc_now_unix_ms(),
    };
    save(storage, thread_id, &goal)?;
    Ok(Some(goal))
}

/// Updates an open goal's live status and optional check count, emitting `GoalUpdated`.
pub(crate) fn update_live_status(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    thread_id: &str,
    status: GoalStatus,
    check_count: Option<u32>,
) {
    match load(storage, thread_id) {
        Ok(Some(mut goal)) if !goal.completed => {
            goal.status = status;
            if let Some(c) = check_count {
                goal.check_count = c;
            }
            goal.updated_at_ms = utc_now_unix_ms();
            match save(storage, thread_id, &goal) {
                Ok(()) => emit_goal_updated(events_tx, thread_id, Some(&goal)),
                Err(err) => {
                    tracing::warn!(key = err.key.as_key(), thread_id, "goal status save failed");
                }
            }
        }
        Ok(_) => {}
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), thread_id, "goal status load failed");
        }
    }
}

/// Persists `GoalStatus::Stopped` if an open goal exists when a run stops without completing it.
pub(crate) fn mark_stopped_if_open(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    thread_id: &str,
) {
    update_live_status(storage, events_tx, thread_id, GoalStatus::Stopped, None);
}

/// Reconciles live Persistent Mode mid-run: if the user turned Persistent Mode off while a run
/// was active, flips `*run_persistent_mode` to `false` and marks any open goal `Stopped`.
pub fn reconcile_live_persistent_mode(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    thread_id: &str,
    run_persistent_mode: &mut bool,
) -> bool {
    if !*run_persistent_mode {
        return false;
    }
    if is_persistent_mode(storage, thread_id) {
        return true;
    }
    *run_persistent_mode = false;
    mark_stopped_if_open(storage, events_tx, thread_id);
    false
}

fn schema() -> WireFunctionDef {
    GOAL_COMPLETE_SCHEMA.clone()
}

/// Offers `goal_complete`, in name order, while the chat has an open goal in `Act` mode and tools are on.
pub fn offer(
    catalog: &mut ActiveToolCatalog,
    storage: &StorageHandle,
    thread_id: &str,
    mode: ThreadMode,
) {
    if mode != ThreadMode::Act
        || catalog.trust_preset == TrustPreset::Off
        || catalog.permissions.get(GOAL_COMPLETE) == Some(&ToolPermission::Off)
        || open_goal(storage, thread_id, mode).is_none()
        || catalog
            .canonical_schemas
            .iter()
            .any(|s| s.name.as_ref() == GOAL_COMPLETE)
    {
        return;
    }
    catalog.canonical_schemas.push(schema());
}

/// Runs `goal_complete`: closes the open goal with what was done and how it was checked.
pub fn dispatch(
    storage: &StorageHandle,
    thread_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let field = |name: &str| {
        args.get(name)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| crate::tool_spill::err_invalid("goal_complete_args"))
    };
    let (summary, verification) = (field("summary")?, field("verification")?);
    let Some(mut goal) = load(storage, thread_id)?.filter(|g| !g.completed) else {
        return Err(crate::tool_spill::err_invalid("no_open_goal"));
    };
    goal.completed = true;
    goal.status = GoalStatus::Completed;
    goal.verification = verification
        .chars()
        .take(MAX_GOAL_SUMMARY_CHARS / 2)
        .collect();
    goal.summary = format!("{summary}\n\n{verification}")
        .chars()
        .take(MAX_GOAL_SUMMARY_CHARS)
        .collect();
    goal.updated_at_ms = utc_now_unix_ms();
    save(storage, thread_id, &goal)?;
    Ok(ToolExecutionOutput::readonly(
        GOAL_COMPLETE,
        summary.chars().take(120).collect::<String>(),
        "The goal is marked complete.",
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn goal_complete_schema_is_cached_and_well_formed() -> Result<(), serde_json::Error> {
        let first = schema();
        let second = schema();
        assert_eq!(first, second);
        assert_eq!(first.name.as_ref(), GOAL_COMPLETE);
        let params: Value = serde_json::from_str(first.parameters.as_str())?;
        assert_eq!(
            params.pointer("/required/0").and_then(Value::as_str),
            Some("summary")
        );
        assert_eq!(
            params.pointer("/required/1").and_then(Value::as_str),
            Some("verification")
        );
        Ok(())
    }
}
