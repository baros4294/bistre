//! Turn history projection, continuation-aware tool compaction gating, and strict tool catalog
//! resolution (`PM-P1-11`, `3B-P0-3`, `D4-2`, `D4-4`).

use bistre_protocol::{BistreResult, NodeRecord, NodeRole, ThreadMode, TrustPreset};
use bistre_storage::StorageHandle;
use serde_json::Value;

use crate::agent_tools::{ActiveToolCatalog, ToolPermission};
use crate::compaction;

/// Whether `history_open` is permitted by `catalog` (independent of whether the current branch
/// opens with a compaction summary).
#[must_use]
pub(crate) fn history_open_permitted(catalog: &ActiveToolCatalog) -> bool {
    catalog.trust_preset != TrustPreset::Off
        && catalog.permissions.get(crate::history_recall::OPEN) != Some(&ToolPermission::Off)
}

pub(crate) use crate::compaction::TurnHistoryOptions;

/// Resolves the active tool catalog, failing cleanly on storage errors instead of silently
/// substituting an empty catalog (`flatten_tool_history = true`).
pub(crate) fn resolve_turn_tool_catalog_strict(
    storage: &StorageHandle,
    thread_id: &str,
    thread_mode: ThreadMode,
) -> BistreResult<ActiveToolCatalog> {
    #[cfg(test)]
    crate::engine::engine_runs_step_tests::note_resolve_turn_tool_catalog_strict();
    crate::agent_tools::resolve_active_tool_catalog(storage, Some(thread_id), thread_mode)
}

/// Returns `true` only when `tool_name` is actually present in `catalog.canonical_schemas`.
#[must_use]
pub(crate) fn catalog_has_tool(catalog: &ActiveToolCatalog, tool_name: &str) -> bool {
    catalog
        .canonical_schemas
        .iter()
        .any(|schema| schema.get("name").and_then(Value::as_str) == Some(tool_name))
}

/// Returns `true` only when `tool_name` is actually present in a dialect-formatted outbound
/// `tools_wire` array (`OpenAI` Responses, Anthropic, Gemini, or `CustomOpenAi`).
#[must_use]
pub(crate) fn tools_wire_has_tool(tools_wire: &[Value], tool_name: &str) -> bool {
    tools_wire.iter().any(|entry| {
        entry.get("name").and_then(Value::as_str) == Some(tool_name)
            || entry
                .get("function")
                .and_then(|f| f.get("name"))
                .and_then(Value::as_str)
                == Some(tool_name)
            || entry
                .get("functionDeclarations")
                .and_then(Value::as_array)
                .is_some_and(|decls| {
                    decls
                        .iter()
                        .any(|d| d.get("name").and_then(Value::as_str) == Some(tool_name))
                })
    })
}

/// Positive human-turn predicate used to scope goal work-check budgets: accepts explicit
/// `origin == "human"`, legacy bare user turns (`None`/empty), and legacy attachment-only user
/// metadata, automatically excluding all synthetic turns without a negative denylist.
#[must_use]
pub(crate) fn is_human_user_turn(node: &NodeRecord) -> bool {
    if node.role != NodeRole::User {
        return false;
    }
    let Some(raw) = node
        .provider_meta_json
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    else {
        return true;
    };
    let Ok(Value::Object(map)) = serde_json::from_str::<Value>(raw) else {
        return false;
    };
    if let Some(origin) = map
        .get(crate::goal::TURN_ORIGIN_KEY)
        .and_then(Value::as_str)
    {
        return origin == crate::goal::ORIGIN_HUMAN;
    }
    map.keys().all(|k| k == "attachments")
}

/// Loads everything one model turn needs: branch history (respecting context pin, masked tools,
/// and continuation-aware tool compaction), `ThreadMode`, and the frozen system prompt (excluding
/// dynamic goal reminders so `system_hash` and KV prefixes remain immutable).
pub(crate) fn load_turn_context(
    storage: &StorageHandle,
    thread_id: &str,
    parent_id: &str,
    system_prompt: &str,
) -> BistreResult<(Vec<NodeRecord>, ThreadMode, String)> {
    let mode = load_thread_mode(storage, thread_id)?;
    let prompt = build_frozen_system_prompt(storage, thread_id, mode, system_prompt);
    let opts = TurnHistoryOptions::default();
    let history = project_turn_history_with_mode(storage, thread_id, parent_id, mode, opts)?;
    Ok((history, mode, prompt))
}

/// Reads the live [`ThreadMode`] for `thread_id` from storage (defaulting to `Act` when absent).
pub(crate) fn load_thread_mode(
    storage: &StorageHandle,
    thread_id: &str,
) -> BistreResult<ThreadMode> {
    Ok(storage
        .get_thread(thread_id)?
        .map_or(ThreadMode::Act, |t| t.mode))
}

/// Assembles the frozen system prompt (project instructions, workspace `AGENTS.md`/`CLAUDE.md`,
/// skills index, and saved memory entries) without dynamic goal reminders so `system_hash` and
/// provider KV prefixes remain immutable.
pub(crate) fn build_frozen_system_prompt(
    storage: &StorageHandle,
    thread_id: &str,
    mode: ThreadMode,
    system_prompt: &str,
) -> String {
    let mut prompt = system_prompt.to_owned();
    // Reads AGENTS.md and walks SKILL.md files: off the worker a reply may stream on.
    crate::off_worker::in_place(|| {
        crate::agent_context::append_agent_prompt_context(storage, thread_id, mode, &mut prompt);
    });
    prompt
}

fn fail_closed_filter<T>(res: BistreResult<T>, msg: &str, pred: impl FnOnce(T) -> bool) -> bool {
    match res {
        Ok(v) => pred(v),
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), "{msg}; disabling chain");
            true
        }
    }
}

/// True when client-side history filtering (`thread_context_start`, `context_exclusion`,
/// `thread_masked_tools`, or `history_limit`) may have dropped or masked turns that a server-side
/// chain still holds.
pub(crate) fn history_has_client_filter(storage: &StorageHandle, thread_id: &str) -> bool {
    let has_pin = fail_closed_filter(
        storage.get_kv_meta(&format!("thread_context_start:{thread_id}")),
        "context_start read failed",
        |v| v.is_some_and(|s| !s.trim().is_empty()),
    );
    let has_exclusions = fail_closed_filter(
        crate::context_exclusion::load(storage, thread_id),
        "context_exclusion read failed",
        |set| !set.is_empty(),
    );
    let has_masked_tools = fail_closed_filter(
        crate::context_prune::load_masked_tools(storage, thread_id),
        "masked_tools read failed",
        |set| !set.is_empty(),
    );
    has_pin || has_exclusions || has_masked_tools || crate::history_limit::load(storage).is_some()
}

/// The history the next request sends for the branch ending at `leaf_id`: its ancestry from
/// the context-start pin or the latest compaction summary onward, without excluded turns,
/// with masked tool payloads replaced (preserving `tool_call_id`), cut to the history limit,
/// and with roles alternating.
pub(crate) fn project_turn_history(
    storage: &StorageHandle,
    thread_id: &str,
    leaf_id: &str,
    keep_assistant_tail: bool,
) -> BistreResult<Vec<NodeRecord>> {
    project_turn_history_with_options(
        storage,
        thread_id,
        leaf_id,
        TurnHistoryOptions {
            keep_assistant_tail,
            ..TurnHistoryOptions::default()
        },
    )
}

/// Projects branch history under explicit [`TurnHistoryOptions`] (`PM-P1-11`, `3B-P0-3`, `D4-2`).
pub(crate) fn project_turn_history_with_options(
    storage: &StorageHandle,
    thread_id: &str,
    leaf_id: &str,
    opts: TurnHistoryOptions,
) -> BistreResult<Vec<NodeRecord>> {
    let mode = load_thread_mode(storage, thread_id)?;
    project_turn_history_with_mode(storage, thread_id, leaf_id, mode, opts)
}

/// Projects branch history via the DAG branch-folding pipeline and stateless tool-output pruning.
pub(crate) fn project_turn_history_with_mode(
    storage: &StorageHandle,
    thread_id: &str,
    leaf_id: &str,
    mode: ThreadMode,
    opts: TurnHistoryOptions,
) -> BistreResult<Vec<NodeRecord>> {
    let pinned_start = storage.get_kv_meta(&format!("thread_context_start:{thread_id}"))?;
    let raw_effective =
        project_branch_via_dag_fold(storage, thread_id, leaf_id, pinned_start.as_deref())?;
    let excluded = crate::context_exclusion::load(storage, thread_id)?;
    let projected = crate::context_exclusion::apply(raw_effective, &excluded);
    let history_open_available = if let Some(flag) = opts.history_open_available {
        flag
    } else if opts.history_open_permitted.is_some() {
        false
    } else {
        let mut catalog = resolve_turn_tool_catalog_strict(storage, thread_id, mode)?;
        crate::history_recall::offer(&mut catalog, &projected);
        catalog_has_tool(&catalog, crate::history_recall::OPEN)
    };
    let masked_tools = crate::context_prune::load_masked_tools(storage, thread_id)?;
    let history_limit = crate::history_limit::load(storage);
    let effective = crate::history_limit::apply(
        crate::context_prune::apply_masked_tools(projected, &masked_tools, history_open_available),
        history_limit,
    );
    let parsed = crate::context::parsed_history::ParsedHistory::from_vec(effective);
    // An assistant turn with no text and no tool call (a stopped reply that only
    // thought) is never sent back: providers reject an empty assistant message.
    let mut sendable = crate::context::parsed_history::answer_dangling_tool_calls_parsed(parsed);
    sendable.retain_with_meta(|n, meta| {
        n.role != NodeRole::Assistant || !n.content.trim().is_empty() || !meta.tool_calls.is_empty()
    });
    Ok(compaction::enforce_role_alternation_parsed(
        sendable,
        opts.keep_assistant_tail,
    ))
}

/// Projects the active branch starting at `pinned_start` (if set).
pub(crate) fn project_branch_via_dag_fold(
    storage: &StorageHandle,
    thread_id: &str,
    leaf_id: &str,
    pinned_start: Option<&str>,
) -> BistreResult<Vec<NodeRecord>> {
    storage.list_effective_branch(thread_id, leaf_id, pinned_start)
}

/// Metadata marker identifying an ephemeral trailing turn context message (dynamic tool notices,
/// saved memory deltas, and skill unload overlays) kept outside `frozen_system_prompt`.
pub(crate) const TRAILING_CONTEXT_MARK: &str = "trailing_turn_context";
pub(crate) const TRAILING_CONTEXT_NODE_ID: &str = "__ephemeral_trailing_turn_context__";

/// Returns `true` when `node` is an ephemeral trailing turn context message.
#[must_use]
pub(crate) fn is_trailing_turn_context(node: &NodeRecord) -> bool {
    if node.role != NodeRole::User {
        return false;
    }
    if node.id == TRAILING_CONTEXT_NODE_ID {
        return true;
    }
    let Some(raw) = node.provider_meta_json.as_deref() else {
        return false;
    };
    match serde_json::from_str::<Value>(raw) {
        Ok(v) => v
            .get(TRAILING_CONTEXT_MARK)
            .and_then(Value::as_bool)
            .unwrap_or(false),
        Err(_) => false,
    }
}

/// Returns `true` for any ephemeral trailing user context message (goal reminder or turn delta).
#[must_use]
pub(crate) fn is_ephemeral_trailing_context(node: &NodeRecord) -> bool {
    crate::goal::is_goal_reminder(node) || is_trailing_turn_context(node)
}

/// Appends or refreshes a single ephemeral trailing `User` note outside `frozen_system_prompt`.
fn append_ephemeral_user_note(
    thread_id: &str,
    node_id: &str,
    mark: &str,
    body: String,
    is_match: impl FnOnce(&NodeRecord) -> bool,
    history: &mut Vec<NodeRecord>,
) {
    if let Some(last) = history.last_mut()
        && is_match(last)
    {
        last.content = body;
        return;
    }
    let meta = serde_json::json!({
        mark: true,
        crate::goal::TURN_ORIGIN_KEY: mark,
        "ephemeral": true,
    })
    .to_string();
    history.push(NodeRecord {
        id: node_id.to_owned(),
        thread_id: thread_id.to_owned(),
        parent_id: history.last().map(|n| n.id.clone()),
        role: NodeRole::User,
        content: body,
        provider_meta_json: Some(meta),
        created_at_ms: 0,
    });
}

/// Appends or refreshes the single ephemeral trailing turn context `User` message outside
/// `frozen_system_prompt` without mutating any prior persisted user message.
pub(crate) fn append_ephemeral_trailing_context(
    thread_id: &str,
    body: String,
    history: &mut Vec<NodeRecord>,
) {
    if !body.trim().is_empty() {
        append_ephemeral_user_note(
            thread_id,
            TRAILING_CONTEXT_NODE_ID,
            TRAILING_CONTEXT_MARK,
            body,
            is_trailing_turn_context,
            history,
        );
    }
}

/// Appends or refreshes the single ephemeral trailing `[Goal for this chat]` `User` reminder
/// outside `frozen_system_prompt` without mutating any prior persisted user message.
pub(crate) fn append_ephemeral_goal_reminder(
    thread_id: &str,
    body: String,
    history: &mut Vec<NodeRecord>,
) {
    append_ephemeral_user_note(
        thread_id,
        crate::goal::GOAL_REMINDER_NODE_ID,
        crate::goal::GOAL_REMINDER_MARK,
        body,
        crate::goal::is_goal_reminder,
        history,
    );
}

/// Returns `true` when the thread's goal state changed after `last_assistant_created_ms` (or is
/// unreadable), signaling stateful `previous_response_id` chains to reset cleanly.
#[must_use]
pub(crate) fn has_goal_chain_drift(
    storage: &StorageHandle,
    thread_id: &str,
    last_assistant_created_ms: i64,
) -> bool {
    match crate::goal::load(storage, thread_id) {
        Ok(Some(goal)) => goal.updated_at_ms > last_assistant_created_ms,
        Ok(None) => false,
        Err(err) => {
            crate::events::warn_err(
                &err,
                "goal unreadable during chain drift check; disabling chain fail-closed",
            );
            true
        }
    }
}
