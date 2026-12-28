//! Ephemeral goal reminder injection, turn metadata predicates, and post-turn work-check policy.

use bistre_protocol::{BistreResult, NodeRecord, NodeRole, ThreadMode, TrustPreset};
use bistre_storage::StorageHandle;
use serde::Serialize;

use super::{
    GOAL_CHECK_MARK, GOAL_COMPLETE, GOAL_REMINDER_MARK, MAX_CONFIGURABLE_GOAL_CHECKS,
    MAX_GOAL_CHECKS, load_settings_or_warn, open_goal,
};

const HUMAN_TURN_META_JSON: &str = r#"{"origin":"human"}"#;

/// Positive metadata JSON stamped on human-authored user turns so synthetic follow-ups never
/// reset per-turn goal check budgets.
#[must_use]
pub fn human_turn_meta() -> String {
    HUMAN_TURN_META_JSON.to_owned()
}

fn has_bool_meta_flag(node: &NodeRecord, flag: &str) -> bool {
    node.provider_meta_json
        .as_deref()
        .is_some_and(|raw| crate::context::parsed_history::json_has_true_bool_flag(raw, flag))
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
pub fn tools_wire_has_goal_complete(tools_wire: &[crate::agent_tools::WireTool]) -> bool {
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
            crate::events::warn_err(&err, "goal trust override unreadable");
            return false;
        }
    }
    load_settings_or_warn(storage, thread_id, "goal trust settings unreadable")
        .is_some_and(|s| s.trust_preset != TrustPreset::Off)
}

/// Returns the formatted `[Goal for this chat]` reminder text when `mode == Act`,
/// `trust_preset != Off`, `"goal_complete"` is present in outbound `tools_wire`, and a goal is open.
#[must_use]
pub fn active_goal_reminder(
    storage: &StorageHandle,
    thread_id: &str,
    mode: ThreadMode,
    trust_preset: TrustPreset,
    tools_wire: &[crate::agent_tools::WireTool],
) -> Option<String> {
    if mode != ThreadMode::Act
        || trust_preset == TrustPreset::Off
        || !tools_wire_has_goal_complete(tools_wire)
    {
        return None;
    }
    let goal = open_goal(storage, thread_id, mode)?;
    Some(format!(
        "[Goal for this chat]\n{}\nWork toward this goal across steps using verified evidence. Call `goal_complete` once every part is done and checked; stop without extra polish, and never call it while any part is unfinished or unchecked.",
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
    tools_wire: &[crate::agent_tools::WireTool],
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
    tools_wire: &[crate::agent_tools::WireTool],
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

#[derive(Serialize)]
struct GoalCheckMeta<'a> {
    goal_check: bool,
    origin: &'static str,
    run_id: &'a str,
}

/// The metadata a work check's user turn carries.
pub(crate) fn check_meta(run_id: &str) -> String {
    let payload = GoalCheckMeta {
        goal_check: true,
        origin: GOAL_CHECK_MARK,
        run_id,
    };
    match serde_json::to_string(&payload) {
        Ok(encoded) => encoded,
        Err(err) => {
            tracing::warn!(%err, "failed to serialize goal check metadata");
            "{}".to_owned()
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn goal_flag_predicates_handle_escaped_nested_and_malformed_json() {
        let node = |meta: Option<&str>| NodeRecord {
            id: "n".to_owned(),
            thread_id: "t".to_owned(),
            parent_id: None,
            role: NodeRole::User,
            content: String::new(),
            provider_meta_json: meta.map(str::to_owned),
            created_at_ms: 1,
        };
        assert!(is_goal_reminder(&node(Some(r#"{"goal_reminder":true}"#))));
        assert!(is_goal_reminder(&node(Some(
            r#"{"\u0067oal_reminder":true}"#
        ))));
        assert!(!is_goal_reminder(&node(Some(
            r#"{"nested":{"goal_reminder":true}}"#
        ))));
        assert!(!is_goal_reminder(&node(Some(r#"{"goal_reminder":true,"#))));
        assert!(is_check(&node(Some(&check_meta("run-1")))));
        assert!(!is_check(&node(Some(r#"{"goal_check":"true"}"#))));
        assert!(!is_check(&node(None)));
    }
}
