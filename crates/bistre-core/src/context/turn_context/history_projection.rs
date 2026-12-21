//! Turn history projection, continuation-aware tool compaction gating, and strict tool catalog
//! resolution (`PM-P1-11`, `3B-P0-3`, `D4-2`, `D4-4`).

use bistre_protocol::{BistreResult, NodeRecord, NodeRole, ThreadMode, TrustPreset};
use bistre_storage::StorageHandle;
use serde_json::Value;

use crate::agent_tools::{ActiveToolCatalog, ToolPermission};
use crate::compaction::{self, TurnToolCompactionPolicy};

/// Per-step token estimate shared across pre-compaction, continuation planning, and budget
/// reservation so `prepare_step` avoids repeated full-branch and schema BPE passes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct StepTokenEstimate {
    pub(crate) branch_tokens: u64,
    pub(crate) schema_tokens: u64,
}

impl StepTokenEstimate {
    #[must_use]
    pub(crate) const fn total(self) -> u64 {
        self.branch_tokens.saturating_add(self.schema_tokens)
    }

    pub(crate) fn add_nodes(&mut self, nodes: &[NodeRecord], model: Option<&str>) {
        self.branch_tokens = self
            .branch_tokens
            .saturating_add(compaction::estimate_history_tokens_for_model(nodes, model));
    }

    pub(crate) fn add_schemas(&mut self, schemas: &[Value], model: Option<&str>) {
        for schema in schemas {
            self.schema_tokens = self
                .schema_tokens
                .saturating_add(crate::context_breakdown::tool_schema_tokens(schema, model));
        }
    }

    /// Injects the ephemeral `[Goal for this chat]` reminder into `history` and updates
    /// `branch_tokens` incrementally for any appended or refreshed node.
    #[expect(
        clippy::too_many_arguments,
        reason = "Forwards goal reminder parameters plus model id for exact incremental token update."
    )]
    pub(crate) fn inject_goal_reminder(
        &mut self,
        storage: &StorageHandle,
        thread_id: &str,
        thread_mode: ThreadMode,
        trust_preset: TrustPreset,
        tools_wire: &[Value],
        history: &mut Vec<NodeRecord>,
        model: Option<&str>,
    ) {
        let len_before = history.len();
        let replaced_tokens = history
            .last()
            .filter(|n| crate::goal::is_goal_reminder(n))
            .map(|n| compaction::estimate_node_tokens_for_model(n, model));
        if crate::goal::inject_goal_reminder(
            storage,
            thread_id,
            thread_mode,
            trust_preset,
            tools_wire,
            history,
        ) {
            if let Some(added) = history.get(len_before..)
                && !added.is_empty()
            {
                self.add_nodes(added, model);
            } else if let (Some(old_tokens), Some(new_last)) = (replaced_tokens, history.last()) {
                self.branch_tokens = self
                    .branch_tokens
                    .saturating_sub(old_tokens)
                    .saturating_add(compaction::estimate_node_tokens_for_model(new_last, model));
            }
        }
    }
}

/// Whether `history_open` is permitted by `catalog` (independent of whether the current branch
/// opens with a compaction summary).
#[must_use]
pub(crate) fn history_open_permitted(catalog: &ActiveToolCatalog) -> bool {
    catalog.trust_preset != TrustPreset::Off
        && catalog.permissions.get(crate::history_recall::OPEN) != Some(&ToolPermission::Off)
}

/// Projection options controlling continuation-aware tool compaction and recall-hint gating.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct TurnHistoryOptions {
    pub(crate) keep_assistant_tail: bool,
    pub(crate) is_continuing: bool,
    pub(crate) ctx_window: Option<u64>,
    pub(crate) base_tokens: u64,
    pub(crate) cache_ratio_permille: u64,
    pub(crate) history_open_available: Option<bool>,
    pub(crate) history_open_permitted: Option<bool>,
}

impl Default for TurnHistoryOptions {
    fn default() -> Self {
        Self {
            keep_assistant_tail: false,
            is_continuing: false,
            ctx_window: None,
            base_tokens: 0,
            cache_ratio_permille: 100,
            history_open_available: None,
            history_open_permitted: None,
        }
    }
}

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
    let Some(raw) = node.provider_meta_json.as_deref().map(str::trim) else {
        return true;
    };
    if raw.is_empty() {
        return true;
    }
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
    load_turn_context_with(storage, thread_id, parent_id, system_prompt, false)
}

/// [`load_turn_context`]; `resume_paused` keeps the trailing assistant turn.
pub(crate) fn load_turn_context_with(
    storage: &StorageHandle,
    thread_id: &str,
    parent_id: &str,
    system_prompt: &str,
    resume_paused: bool,
) -> BistreResult<(Vec<NodeRecord>, ThreadMode, String)> {
    load_turn_context_with_options(
        storage,
        thread_id,
        parent_id,
        system_prompt,
        TurnHistoryOptions {
            keep_assistant_tail: resume_paused,
            ..TurnHistoryOptions::default()
        },
    )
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

/// Loads turn context with explicit continuation/context-budget options (`PM-P1-11`, `D4-2`, `D4-4`).
/// Active goals are intentionally NOT appended to the returned frozen system prompt; callers inject
/// `[Goal for this chat]` via [`crate::goal::inject_goal_reminder`] after resolving `tools_wire`.
pub(crate) fn load_turn_context_with_options(
    storage: &StorageHandle,
    thread_id: &str,
    parent_id: &str,
    system_prompt: &str,
    mut opts: TurnHistoryOptions,
) -> BistreResult<(Vec<NodeRecord>, ThreadMode, String)> {
    let mode = load_thread_mode(storage, thread_id)?;
    let prompt = build_frozen_system_prompt(storage, thread_id, mode, system_prompt)?;
    if opts.base_tokens == 0 {
        opts.base_tokens = compaction::estimate_tokens_for_text(&prompt);
    }
    let history = project_turn_history_with_mode(storage, thread_id, parent_id, mode, opts)?;
    Ok((history, mode, prompt))
}

/// True when client-side history filtering (`thread_context_start`, `context_exclusion`,
/// `thread_masked_tools`, or `history_limit`) may have dropped or masked turns that a server-side
/// chain still holds.
pub(crate) fn history_has_client_filter(storage: &StorageHandle, thread_id: &str) -> bool {
    let has_pin = match storage.get_kv_meta(&format!("thread_context_start:{thread_id}")) {
        Ok(Some(s)) => !s.trim().is_empty(),
        Ok(None) => false,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "context_start read failed; disabling chain"
            );
            true
        }
    };
    let has_exclusions = match crate::context_exclusion::load(storage, thread_id) {
        Ok(set) => !set.is_empty(),
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "context_exclusion read failed; disabling chain"
            );
            true
        }
    };
    let has_masked_tools = match crate::context_prune::load_masked_tools(storage, thread_id) {
        Ok(set) => !set.is_empty(),
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "masked_tools read failed; disabling chain"
            );
            true
        }
    };
    let has_limit = crate::history_limit::load(storage).is_some();
    has_pin || has_exclusions || has_masked_tools || has_limit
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
    let mode = storage
        .get_thread(thread_id)?
        .map_or(ThreadMode::Act, |t| t.mode);
    project_turn_history_with_mode(storage, thread_id, leaf_id, mode, opts)
}

pub(crate) fn project_turn_history_with_mode(
    storage: &StorageHandle,
    thread_id: &str,
    leaf_id: &str,
    mode: ThreadMode,
    opts: TurnHistoryOptions,
) -> BistreResult<Vec<NodeRecord>> {
    // Only this branch is read, not every node of the thread.
    let raw_history = storage.list_branch(thread_id, leaf_id)?;
    let pinned_start = storage.get_kv_meta(&format!("thread_context_start:{thread_id}"))?;
    let projected = crate::context_exclusion::apply(
        compaction::project_effective_history(&raw_history, pinned_start.as_deref()),
        &crate::context_exclusion::load(storage, thread_id)?,
    );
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
    let effective = crate::history_limit::apply(
        crate::context_prune::apply_masked_tools(projected, &masked_tools, history_open_available),
        crate::history_limit::load(storage),
    );
    let tool_policy = TurnToolCompactionPolicy {
        max_tool_chars: 1_200,
        ctx_window: opts.ctx_window,
        base_tokens: opts.base_tokens,
        cache_ratio_permille: opts.cache_ratio_permille,
        is_continuing: opts.is_continuing,
        history_open_available,
    };
    let parsed = crate::context::parsed_history::ParsedHistory::from_vec(effective);
    let compacted = compaction::compact_tool_outputs_for_turn_parsed(parsed, &tool_policy);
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

/// Appends or refreshes the single ephemeral trailing `[Goal for this chat]` `User` reminder
/// outside `frozen_system_prompt` without mutating any prior persisted user message.
pub(crate) fn append_ephemeral_goal_reminder(
    thread_id: &str,
    body: String,
    history: &mut Vec<NodeRecord>,
) {
    if let Some(last) = history.last_mut()
        && crate::goal::is_goal_reminder(last)
    {
        last.content = body;
        return;
    }
    let meta = serde_json::json!({
        crate::goal::GOAL_REMINDER_MARK: true,
        crate::goal::TURN_ORIGIN_KEY: crate::goal::GOAL_REMINDER_MARK,
        "ephemeral": true,
    })
    .to_string();
    history.push(NodeRecord {
        id: crate::goal::GOAL_REMINDER_NODE_ID.to_owned(),
        thread_id: thread_id.to_owned(),
        parent_id: history.last().map(|n| n.id.clone()),
        role: NodeRole::User,
        content: body,
        provider_meta_json: Some(meta),
        created_at_ms: 0,
    });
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
            tracing::warn!(
                key = err.key.as_key(),
                thread_id,
                "goal unreadable during chain drift check; disabling chain fail-closed"
            );
            true
        }
    }
}
