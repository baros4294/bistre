//! Turn history projection, continuation-aware tool compaction gating, and strict tool catalog
//! resolution (`PM-P1-11`, `3B-P0-3`, `D4-2`, `D4-4`).

use std::collections::HashMap;

use bistre_protocol::dag::{
    FoldBranchRequest, FoldBudget, FoldOutcome, NodeId, default_dag_node_tokens,
    deterministic_fold_summary, fold_branch_in_dag, plan_branch_fold, project_dag_nodes_to_records,
    project_folded_context,
};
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

/// Default active context token threshold when a model's context window is unknown.
const DEFAULT_FOLD_CONTEXT_TOKENS: u64 = 96_000;
/// Share of a model's context window reserved before automatic branch folding triggers.
const FOLD_TRIGGER_PERCENT: u64 = 75;
/// Minimum target history token budget for automatic branch folding.
const MIN_FOLD_TARGET_TOKENS: u64 = 128;
/// Maximum active branch nodes before depth-based automatic branch folding triggers.
const DEFAULT_MAX_ACTIVE_BRANCH_DEPTH: usize = 128;
/// Verbatim recent-tail token budget when depth-based folding triggers on short turns.
const DEPTH_FOLD_KEEP_RECENT_TOKENS: u64 = 512;
/// Minimum recent atomic turn groups retained on depth-based folding.
const DEPTH_FOLD_MIN_RECENT_GROUPS: usize = 6;

fn compute_fold_budget(ctx_window: Option<u64>, base_tokens: u64, active_len: usize) -> FoldBudget {
    let target_tokens = ctx_window.map_or(DEFAULT_FOLD_CONTEXT_TOKENS, |win| {
        win.saturating_mul(FOLD_TRIGGER_PERCENT)
            .saturating_div(100)
            .saturating_sub(base_tokens)
            .max(MIN_FOLD_TARGET_TOKENS)
    });
    if active_len > DEFAULT_MAX_ACTIVE_BRANCH_DEPTH {
        return FoldBudget::with_recent(
            0,
            (target_tokens / 4).clamp(1, DEPTH_FOLD_KEEP_RECENT_TOKENS),
            DEPTH_FOLD_MIN_RECENT_GROUPS,
        );
    }
    FoldBudget::for_window(target_tokens)
}

fn remap_kv_node_ids(
    storage: &StorageHandle,
    key: &str,
    existing: Vec<String>,
    id_map: &HashMap<&str, &str>,
) -> BistreResult<()> {
    if existing.is_empty() || id_map.is_empty() {
        return Ok(());
    }
    let mut updated = existing;
    let mut changed = false;
    let mut additions = Vec::new();
    for id in &updated {
        if let Some(&new_id) = id_map.get(id.as_str())
            && !updated.iter().any(|cur| cur == new_id)
        {
            additions.push(new_id.to_owned());
            changed = true;
        }
    }
    if changed {
        updated.extend(additions);
        let encoded = serde_json::to_string(&updated)
            .map_err(|_| crate::tool_spill::err_internal("fold_remap_encode"))?;
        storage.set_kv_meta(key.to_owned(), encoded)?;
    }
    Ok(())
}

/// Checks token pressure and branch depth for `current_parent_id` and persists a deterministic
/// `BranchFold` node when the threshold is crossed, advancing `current_parent_id` to the folded head.
pub(crate) fn maybe_fold_active_branch(
    storage: &StorageHandle,
    thread_id: &str,
    current_parent_id: &mut String,
    ctx_window: Option<u64>,
    base_tokens: u64,
    now_ms: i64,
) -> BistreResult<Option<NodeId>> {
    fold_active_branch_with_budget(
        storage,
        thread_id,
        current_parent_id,
        now_ms,
        |active_len| compute_fold_budget(ctx_window, base_tokens, active_len),
    )
}

/// Forces a deterministic `BranchFold` on `current_parent_id` after a mid-turn provider context
/// overflow, keeping the most recent two atomic turn groups verbatim.
pub(crate) fn force_fold_active_branch(
    storage: &StorageHandle,
    thread_id: &str,
    current_parent_id: &mut String,
    now_ms: i64,
) -> BistreResult<Option<NodeId>> {
    fold_active_branch_with_budget(storage, thread_id, current_parent_id, now_ms, |_| {
        FoldBudget::with_recent(0, 1, 2)
    })
}

fn fold_active_branch_with_budget(
    storage: &StorageHandle,
    thread_id: &str,
    current_parent_id: &mut String,
    now_ms: i64,
    budget_for_len: impl FnOnce(usize) -> FoldBudget,
) -> BistreResult<Option<NodeId>> {
    let Ok(head_id) = NodeId::parse(current_parent_id) else {
        return Ok(None);
    };
    let mut dag = storage.load_thread_dag(thread_id)?;
    if dag.get(&head_id).is_none() {
        return Ok(None);
    }
    let active = project_folded_context(&dag, &head_id)?;
    let pinned_raw = storage.get_kv_meta(&format!("thread_context_start:{thread_id}"))?;
    let pinned_node = pinned_raw
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .and_then(|s| match NodeId::parse(s) {
            Ok(id) => Some(id),
            Err(_) => None,
        });
    let budget = budget_for_len(active.len());
    let Some(plan) = plan_branch_fold(
        &active,
        &budget,
        pinned_node.as_ref(),
        &default_dag_node_tokens,
    ) else {
        return Ok(None);
    };
    let req = FoldBranchRequest {
        thread_id,
        head_id: &head_id,
        budget,
        pinned_start: pinned_node.as_ref(),
        ref_name: Some("folded"),
        created_at_ms: now_ms,
    };
    let FoldOutcome::Folded {
        fold_node,
        reanchored_tail,
        ..
    } = fold_branch_in_dag(
        &mut dag,
        &req,
        deterministic_fold_summary,
        &default_dag_node_tokens,
    )?
    else {
        return Ok(None);
    };
    let persisted_head =
        storage.persist_branch_fold(&fold_node, &reanchored_tail, Some("folded"))?;
    let id_map: HashMap<&str, &str> = plan
        .kept_node_ids
        .iter()
        .zip(reanchored_tail.iter())
        .map(|(old_id, new_node)| (old_id.as_str(), new_node.id.as_str()))
        .collect();
    let excluded = crate::context_exclusion::load(storage, thread_id)?;
    remap_kv_node_ids(
        storage,
        &format!("{}{thread_id}", crate::context_exclusion::KEY_PREFIX),
        excluded,
        &id_map,
    )?;
    let masked = crate::context_prune::load_masked_tools(storage, thread_id)?;
    remap_kv_node_ids(
        storage,
        &format!(
            "{}{thread_id}",
            crate::context_prune::MASKED_TOOL_KEY_PREFIX
        ),
        masked,
        &id_map,
    )?;
    persisted_head.as_str().clone_into(current_parent_id);
    Ok(Some(persisted_head))
}

/// Projects the active branch via the content-addressed thread DAG (`load_thread_dag` +
/// `project_folded_context`), falling back to `list_effective_branch` strictly for legacy
/// non-DAG imported threads whose nodes lack `payload_json`.
pub(crate) fn project_branch_via_dag_fold(
    storage: &StorageHandle,
    thread_id: &str,
    leaf_id: &str,
    pinned_start: Option<&str>,
) -> BistreResult<Vec<NodeRecord>> {
    if let Ok(head_id) = NodeId::parse(leaf_id) {
        let dag = storage.load_thread_dag(thread_id)?;
        if dag.get(&head_id).is_some() {
            let projected = project_folded_context(&dag, &head_id)?;
            let records = project_dag_nodes_to_records(&projected);
            return Ok(compaction::from_pin(&records, pinned_start).to_vec());
        }
        if !dag.is_empty() {
            return Err(bistre_protocol::BistreError::new(
                bistre_protocol::DiagnosticKey::StorageNotFound,
            ));
        }
    }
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
