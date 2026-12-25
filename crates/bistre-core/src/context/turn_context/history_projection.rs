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

pub(crate) use bistre_protocol::compaction::TurnHistoryOptions;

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
    let prompt = build_frozen_system_prompt(storage, thread_id, mode, system_prompt)?;
    let opts = TurnHistoryOptions {
        base_tokens: compaction::estimate_tokens_for_text(&prompt),
        ..TurnHistoryOptions::default()
    };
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
) -> BistreResult<String> {
    let mut prompt = system_prompt.to_owned();
    crate::projects::append_project_instructions(storage, thread_id, &mut prompt)?;
    // Reads AGENTS.md and walks SKILL.md files: off the worker a reply may stream on.
    crate::off_worker::in_place(|| {
        crate::agent_context::append_agent_prompt_context(storage, thread_id, mode, &mut prompt);
    });
    Ok(prompt)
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

pub(crate) fn project_turn_history_with_mode(
    storage: &StorageHandle,
    thread_id: &str,
    leaf_id: &str,
    mode: ThreadMode,
    opts: TurnHistoryOptions,
) -> BistreResult<Vec<NodeRecord>> {
    let mut ephemeral_frontier = None;
    project_turn_history_with_frontier(
        storage,
        thread_id,
        leaf_id,
        mode,
        opts,
        &mut ephemeral_frontier,
    )
}

fn sync_frontier_slot(
    storage: &StorageHandle,
    thread_id: &str,
    effective: Vec<NodeRecord>,
    policy_hash: u64,
    history_open_available: bool,
    frontier_slot: &mut Option<compaction::CompactionFrontier>,
) -> bool {
    if let Some(frontier) = frontier_slot.as_mut()
        && let Some(offset) = frontier.incremental_append_offset(&effective, policy_hash)
    {
        let mut dirty = false;
        for node in effective.into_iter().skip(offset) {
            frontier.push_node(std::sync::Arc::new(node));
            dirty = true;
        }
        return dirty;
    }
    let cp = compaction::CompactionFrontier::load_checkpoint(storage, thread_id);
    let built = compaction::CompactionFrontier::from_effective_nodes(
        effective,
        policy_hash,
        1_200,
        history_open_available,
        cp.as_ref(),
    );
    let dirty = cp.as_ref().is_none_or(|c| {
        c.policy_hash != built.policy_hash()
            || c.branch_head_id.as_str() != built.branch_head_id().unwrap_or("")
    });
    *frontier_slot = Some(built);
    dirty
}

/// Projects the active branch via the DAG `BranchFold` pipeline when a folded DAG ref matches
/// `leaf_id`, falling back transparently to `list_effective_branch` for legacy pre-fold threads.
pub(crate) fn project_branch_via_dag_fold(
    storage: &StorageHandle,
    thread_id: &str,
    leaf_id: &str,
    pinned_start: Option<&str>,
) -> BistreResult<Vec<NodeRecord>> {
    let legacy = storage.list_effective_branch(thread_id, leaf_id, pinned_start)?;
    let Some(summary) = legacy
        .iter()
        .find(|n| n.role == NodeRole::CompactionSummary)
    else {
        return Ok(legacy);
    };
    let fold_id = compaction::parse_meta_json(summary.provider_meta_json.as_deref())
        .and_then(|v| v.get("dag_fold_node_id")?.as_str().map(str::to_owned));
    let Some(fold_id) = fold_id else {
        return Ok(legacy);
    };
    if storage.get_dag_ref(thread_id, "folded")?.is_none() || leaf_id != summary.id {
        return Ok(legacy);
    }
    let dag = storage.load_thread_dag(thread_id)?;
    let Some(mut records) =
        bistre_protocol::dag::project_dag_ref_records(&dag, thread_id, "folded")?
    else {
        return Ok(legacy);
    };
    if let Some(rec) = records
        .iter_mut()
        .find(|n| n.role == NodeRole::CompactionSummary && n.id == fold_id)
    {
        rec.id.clone_from(&summary.id);
        rec.content.clone_from(&summary.content);
        rec.provider_meta_json
            .clone_from(&summary.provider_meta_json);
    }
    Ok(records)
}

/// Projects branch history using the DAG branch-folding pipeline and an incremental
/// [`compaction::CompactionFrontier`] reused across consecutive steps of a run.
pub(crate) fn project_turn_history_with_frontier(
    storage: &StorageHandle,
    thread_id: &str,
    leaf_id: &str,
    mode: ThreadMode,
    opts: TurnHistoryOptions,
    frontier_slot: &mut Option<compaction::CompactionFrontier>,
) -> BistreResult<Vec<NodeRecord>> {
    let pinned_start = storage.get_kv_meta(&format!("thread_context_start:{thread_id}"))?;
    let raw_effective =
        project_branch_via_dag_fold(storage, thread_id, leaf_id, pinned_start.as_deref())?;
    let excluded = crate::context_exclusion::load(storage, thread_id)?;
    let projected = crate::context_exclusion::apply(raw_effective, &excluded);
    let history_open_available = if let Some(flag) = opts.history_open_available {
        flag
    } else if let Some(permitted) = opts.history_open_permitted {
        permitted && compaction::history_opens_with_summary(&projected)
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
    let policy_hash = compaction::compute_frontier_policy_hash(
        (1_200, opts.cache_ratio_permille, history_open_available),
        pinned_start.as_deref(),
        &excluded,
        &masked_tools,
        history_limit,
    );
    let checkpoint_dirty = sync_frontier_slot(
        storage,
        thread_id,
        effective,
        policy_hash,
        history_open_available,
        frontier_slot,
    );
    let Some(frontier) = frontier_slot.as_mut() else {
        return Ok(Vec::new());
    };
    let prev_upto = frontier.compact_upto_idx();
    if !opts.is_continuing
        && let Some(win) = opts.ctx_window.filter(|&w| w > 0)
        && opts
            .base_tokens
            .saturating_add(frontier.total_tokens())
            .saturating_mul(100)
            >= win.saturating_mul(60)
    {
        frontier.advance_compaction(
            1_200,
            opts.cache_ratio_permille,
            false,
            history_open_available,
        );
    }
    if (checkpoint_dirty || frontier.compact_upto_idx() != prev_upto)
        && let Err(err) = frontier.save_checkpoint(storage, thread_id)
    {
        crate::events::warn_err(&err, "compaction frontier checkpoint save failed");
    }
    let nodes: Vec<NodeRecord> = frontier.nodes().iter().map(|n| (**n).clone()).collect();
    let compacted =
        crate::context::parsed_history::ParsedHistory::from_parts(nodes, frontier.metas().to_vec());
    // An assistant turn with no text and no tool call (a stopped reply that only
    // thought) is never sent back: providers reject an empty assistant message.
    let mut sendable = crate::context::parsed_history::answer_dangling_tool_calls_parsed(compacted);
    sendable.retain_with_meta(|n, meta| {
        n.role != NodeRole::Assistant || !n.content.trim().is_empty() || !meta.tool_calls.is_empty()
    });
    Ok(compaction::enforce_role_alternation_parsed(
        sendable,
        opts.keep_assistant_tail,
    ))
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
