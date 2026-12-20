//! Goal mode: a chat's goal, which the model works toward across its steps and closes with
//! `goal_complete`. A reply that ends while the goal is open gets a work check, a user turn
//! that sends the model back to the goal, at most [`MAX_GOAL_CHECKS`] times per message the
//! user wrote.

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, EngineEvent, GoalStatus, NodeRecord, NodeRole,
    ThreadMode, ToolRiskTier, TrustPreset,
};
use bistre_storage::StorageHandle;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::sync::broadcast;

use crate::agent_tools::{ActiveToolCatalog, ToolPermission};
use crate::events::emit;
use crate::tools::ToolExecutionOutput;
use crate::turn_context::utc_now_unix_ms;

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

const fn default_max_checks() -> u32 {
    3
}

/// The user turn a work check sends for an explicit open goal.
pub(crate) const GOAL_CHECK_PROMPT: &str = "The goal is still open. Compare the work so far with the goal. If any part is unfinished or unchecked, continue it now. If every part is done and checked, call `goal_complete`.";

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
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                thread_id,
                "persistent mode override unreadable; falling back to global setting"
            );
        }
    }
    match storage.load_settings() {
        Ok(settings) => settings.persistent_mode,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "settings unreadable for persistent mode; defaulting to false fail-closed"
            );
            false
        }
    }
}

/// The goal set for one chat (strictly distinct from `todo_write` working checklists).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ThreadGoal {
    pub objective: String,
    pub completed: bool,
    /// What `goal_complete` reported was done and how it was checked.
    pub summary: String,
    /// Separate verification evidence recorded by `goal_complete`.
    #[serde(default)]
    pub verification: String,
    /// Current goal lifecycle status (`active`, `waiting_tasks`, `checking`, `completed`, `stopped`).
    #[serde(default)]
    pub status: GoalStatus,
    /// Work checks triggered on the current user turn.
    #[serde(default)]
    pub check_count: u32,
    /// Maximum work checks allowed per user turn (default 3, clamped 1..=10).
    #[serde(default = "default_max_checks")]
    pub max_checks: u32,
    /// Last update timestamp (Unix ms).
    #[serde(default)]
    pub updated_at_ms: i64,
}

/// The `kv_meta` key prefix; the chat id follows.
pub(crate) const KEY_PREFIX: &str = "thread_goal:";

fn key(thread_id: &str) -> String {
    format!("{KEY_PREFIX}{thread_id}")
}

/// The chat's goal; `None` when none is set. A stored value that does not parse is an error.
pub fn load(storage: &StorageHandle, thread_id: &str) -> BistreResult<Option<ThreadGoal>> {
    let Some(raw) = storage.get_kv_meta(&key(thread_id))? else {
        return Ok(None);
    };
    serde_json::from_str(&raw)
        .map(Some)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "goal_decode"))
}

fn save(storage: &StorageHandle, thread_id: &str, goal: &ThreadGoal) -> BistreResult<()> {
    let encoded = serde_json::to_string(goal)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "goal_encode"))?;
    storage.set_kv_meta(key(thread_id), encoded)
}

/// Broadcasts the current goal state to UI subscribers immediately.
pub(crate) fn emit_goal_updated(
    events_tx: &broadcast::Sender<EngineEvent>,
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
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "goal_too_long",
        ));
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
    events_tx: &broadcast::Sender<EngineEvent>,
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
    events_tx: &broadcast::Sender<EngineEvent>,
    thread_id: &str,
) {
    update_live_status(storage, events_tx, thread_id, GoalStatus::Stopped, None);
}

/// Reconciles live Persistent Mode mid-run: if the user turned Persistent Mode off while a run
/// was active, flips `*run_persistent_mode` to `false` and marks any open goal `Stopped`.
pub fn reconcile_live_persistent_mode(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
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

/// Positive metadata JSON stamped on human-authored user turns so synthetic follow-ups never
/// reset per-turn goal check budgets.
#[must_use]
pub fn human_turn_meta() -> String {
    json!({ TURN_ORIGIN_KEY: ORIGIN_HUMAN }).to_string()
}

fn has_bool_meta_flag(node: &NodeRecord, flag: &str) -> bool {
    node.provider_meta_json.as_deref().is_some_and(|m| {
        serde_json::from_str::<Value>(m).is_ok_and(|v| v.get(flag) == Some(&Value::Bool(true)))
    })
}

/// Returns `true` when `node` is an ephemeral trailing goal reminder injected outside the frozen
/// system prompt.
#[must_use]
pub fn is_goal_reminder(node: &NodeRecord) -> bool {
    has_bool_meta_flag(node, GOAL_REMINDER_MARK)
}

/// Positive human-turn predicate used to scope `max_checks` without a negative denylist.
#[must_use]
pub fn is_human_user_turn(node: &NodeRecord) -> bool {
    crate::turn_context::is_human_user_turn(node)
}

/// Returns `true` only when `"goal_complete"` is actually present in the resolved outbound wire
/// tool array (`OpenAI` Responses, Anthropic, Gemini, or `CustomOpenAi`).
#[must_use]
pub fn tools_wire_has_goal_complete(tools_wire: &[Value]) -> bool {
    crate::turn_context::tools_wire_has_tool(tools_wire, GOAL_COMPLETE)
}

fn effective_trust_allows_goal(storage: &StorageHandle, thread_id: &str) -> bool {
    match crate::assistant_tools::load_thread_assistant_overrides(storage, Some(thread_id)) {
        Ok(Some(ov)) => {
            if let Some(preset) = ov.trust_preset {
                return preset != TrustPreset::Off;
            }
        }
        Ok(None) => {}
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                thread_id,
                "goal trust override unreadable"
            );
            return false;
        }
    }
    match storage.load_settings() {
        Ok(settings) => settings.trust_preset != TrustPreset::Off,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                thread_id,
                "goal trust settings unreadable"
            );
            false
        }
    }
}

/// The open goal that runs work toward: set, not complete, and in `ThreadMode::Act`.
fn open_goal(storage: &StorageHandle, thread_id: &str, mode: ThreadMode) -> Option<ThreadGoal> {
    if mode != ThreadMode::Act {
        return None;
    }
    match load(storage, thread_id) {
        Ok(goal) => goal.filter(|g| !g.completed),
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "chat goal unreadable; runs go on without it"
            );
            None
        }
    }
}

/// Returns the formatted `[Goal for this chat]` reminder text when `mode == Act`,
/// `trust_preset != Off`, `"goal_complete"` is present in outbound `tools_wire`, and a goal is open.
#[must_use]
pub fn active_goal_reminder(
    storage: &StorageHandle,
    thread_id: &str,
    mode: ThreadMode,
    trust_preset: TrustPreset,
    tools_wire: &[Value],
) -> Option<String> {
    if mode != ThreadMode::Act
        || trust_preset == TrustPreset::Off
        || !tools_wire_has_goal_complete(tools_wire)
    {
        return None;
    }
    let goal = open_goal(storage, thread_id, mode)?;
    Some(format!(
        "[Goal for this chat]\n{}\nWork toward this goal across your steps. Call `goal_complete` once every part is done and checked; never call it while a part is unfinished or unchecked.",
        goal.objective
    ))
}

/// Appends the active `[Goal for this chat]` block to a dynamic trailing reminder buffer (NEVER
/// `frozen_system_prompt`), strictly gated on `ThreadMode::Act`, `trust_preset != Off`, and
/// `"goal_complete"` actually being present in outbound `tools_wire`.
#[cfg(test)]
pub(crate) fn append_prompt(
    storage: &StorageHandle,
    thread_id: &str,
    mode: ThreadMode,
    trust_preset: TrustPreset,
    tools_wire: &[Value],
    target: &mut String,
) -> bool {
    let Some(body) = active_goal_reminder(storage, thread_id, mode, trust_preset, tools_wire)
    else {
        return false;
    };
    if !target.trim().is_empty() {
        target.push_str("\n\n");
    }
    target.push_str(&body);
    true
}

/// Injects the active `[Goal for this chat]` as an ephemeral trailing `User` reminder node
/// OUTSIDE `frozen_system_prompt` so `system_hash` and KV-cache prefixes stay immutable.
/// Never merges into or mutates any prior user message in place.
pub fn inject_goal_reminder(
    storage: &StorageHandle,
    thread_id: &str,
    mode: ThreadMode,
    trust_preset: TrustPreset,
    tools_wire: &[Value],
    history: &mut Vec<NodeRecord>,
) -> bool {
    let Some(body) = active_goal_reminder(storage, thread_id, mode, trust_preset, tools_wire)
    else {
        return false;
    };
    crate::turn_context::append_ephemeral_goal_reminder(thread_id, body, history);
    true
}

/// Returns `true` when the thread's goal state changed after `last_assistant_created_ms` (or is
/// unreadable), signaling stateful `previous_response_id` chains to reset cleanly.
#[must_use]
pub fn has_goal_chain_drift(
    storage: &StorageHandle,
    thread_id: &str,
    last_assistant_created_ms: i64,
) -> bool {
    crate::turn_context::has_goal_chain_drift(storage, thread_id, last_assistant_created_ms)
}

fn schema() -> Value {
    json!({
        "name": GOAL_COMPLETE,
        "description": "Mark the chat's goal complete. Call it only when every part is done and checked.",
        "parameters": {
            "type": "object",
            "properties": {
                "summary": { "type": "string", "description": "What was done." },
                "verification": { "type": "string", "description": "How each part was checked." }
            },
            "required": ["summary", "verification"]
        }
    })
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
            .any(|s| s.get("name").and_then(Value::as_str) == Some(GOAL_COMPLETE))
    {
        return;
    }
    let at = catalog
        .canonical_schemas
        .partition_point(|s| s.get("name").and_then(Value::as_str) < Some(GOAL_COMPLETE));
    catalog.canonical_schemas.insert(at, schema());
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
            .ok_or_else(|| {
                BistreError::with_detail(DiagnosticKey::InvalidInput, "goal_complete_args")
            })
    };
    let (summary, verification) = (field("summary")?, field("verification")?);
    let Some(mut goal) = load(storage, thread_id)?.filter(|g| !g.completed) else {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "no_open_goal",
        ));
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
    Ok(ToolExecutionOutput {
        tool_name: GOAL_COMPLETE.to_owned(),
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        ok: true,
        summary: summary.chars().take(120).collect(),
        output_text: "The goal is marked complete.".to_owned(),
        diff_text: None,
        checkpoint_id: None,
        duration_ms: 0,
        media_attachments: Vec::new(),
    })
}

fn is_check(node: &NodeRecord) -> bool {
    has_bool_meta_flag(node, GOAL_CHECK_MARK)
}

/// Decision returned by [`check_due_with_persistence`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum CheckAction {
    /// No follow-up check needed.
    None,
    /// Open pinned goal needs work check `check_num`.
    GoalCheck(u32),
    /// Open pinned goal exhausted `max_checks`; mark stopped.
    GoalExhausted,
}

/// Policy inputs for deciding whether an open goal gets a work check after a turn.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Four independent policy gates for post-turn goal verification."
)]
#[derive(Debug, Clone, Copy)]
pub(crate) struct GoalCheckPolicy {
    pub(crate) goal_complete_offered: bool,
    pub(crate) abnormal_stop: bool,
    pub(crate) has_active_tasks: bool,
    pub(crate) persistent_mode: bool,
}

fn count_checks_since_last_human_turn(branch: &[NodeRecord]) -> usize {
    let mut checks = 0_usize;
    for node in branch.iter().rev() {
        if node.role != NodeRole::User {
            continue;
        }
        if is_human_user_turn(node) {
            break;
        }
        if is_check(node) {
            checks = checks.saturating_add(1);
        }
    }
    checks
}

/// Evaluates whether a finished turn needs an open-goal verification check under Persistent Mode.
/// Incurs zero extra LLM calls when no explicit goal is open, Persistent Mode is disabled,
/// mode is not `Act`, trust is `Off`, or `goal_complete` was not offered on outbound `tools_wire`.
pub(crate) fn check_due_with_persistence(
    storage: &StorageHandle,
    thread_id: &str,
    leaf_id: &str,
    policy: GoalCheckPolicy,
) -> BistreResult<CheckAction> {
    if !policy.persistent_mode
        || policy.abnormal_stop
        || policy.has_active_tasks
        || !policy.goal_complete_offered
    {
        return Ok(CheckAction::None);
    }
    let mode = storage
        .get_thread(thread_id)?
        .map_or(ThreadMode::Act, |t| t.mode);
    if mode != ThreadMode::Act || !effective_trust_allows_goal(storage, thread_id) {
        return Ok(CheckAction::None);
    }
    if let Some(goal) = open_goal(storage, thread_id, mode) {
        let branch = storage.list_branch(thread_id, leaf_id)?;
        let checks = count_checks_since_last_human_turn(&branch);
        let max_checks = usize::try_from(goal.max_checks.clamp(1, MAX_CONFIGURABLE_GOAL_CHECKS))
            .unwrap_or(MAX_GOAL_CHECKS);
        return if checks < max_checks {
            Ok(CheckAction::GoalCheck(
                u32::try_from(checks.saturating_add(1)).unwrap_or(1),
            ))
        } else {
            Ok(CheckAction::GoalExhausted)
        };
    }
    Ok(CheckAction::None)
}

/// Whether the reply that ends the branch at `leaf_id` gets a work check, respecting
/// effective tool availability, abnormal stops, active background tasks, and `goal.max_checks`.
#[cfg(test)]
pub(crate) fn check_due_with_policy(
    storage: &StorageHandle,
    thread_id: &str,
    leaf_id: &str,
    goal_complete_offered: bool,
    abnormal_stop: bool,
    has_active_tasks: bool,
) -> BistreResult<Option<u32>> {
    match check_due_with_persistence(
        storage,
        thread_id,
        leaf_id,
        GoalCheckPolicy {
            goal_complete_offered,
            abnormal_stop,
            has_active_tasks,
            persistent_mode: true,
        },
    )? {
        CheckAction::GoalCheck(n) => Ok(Some(n)),
        _ => Ok(None),
    }
}

/// The metadata a work check's user turn carries.
pub(crate) fn check_meta(run_id: &str) -> String {
    json!({
        GOAL_CHECK_MARK: true,
        TURN_ORIGIN_KEY: GOAL_CHECK_MARK,
        "run_id": run_id,
    })
    .to_string()
}
