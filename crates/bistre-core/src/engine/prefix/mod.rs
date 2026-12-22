//! Frozen prefix state and append-only trailing context helpers for `DurableRun`.

use std::collections::HashMap;

use bistre_protocol::{NodeRecord, ThreadMode};
use bistre_storage::StorageHandle;

use crate::agent_tools::ActiveToolCatalog;
use crate::compaction;

/// Baseline saved-memory snapshot keyed by `scope:key` with `(content, updated_at)`.
pub(crate) type MemorySnapshot = HashMap<String, (String, String)>;

/// Immutable-prefix snapshots held across steps of a single `DurableRun` for a given `ThreadMode`.
#[derive(Default)]
pub(crate) struct FrozenPrefixState {
    pub(crate) system_prompt: Option<(ThreadMode, String, u64)>,
    pub(crate) tool_catalog: Option<(ThreadMode, ActiveToolCatalog)>,
    pub(crate) memory_snapshot: Option<(ThreadMode, MemorySnapshot)>,
}

impl FrozenPrefixState {
    /// Returns the frozen system prompt and base token estimate for `mode`, computing and
    /// snapshotting saved memory on the first step of a run (or after a mode switch).
    pub(crate) fn resolve_system_prompt(
        &mut self,
        storage: &StorageHandle,
        thread_id: &str,
        mode: ThreadMode,
        base_system_prompt: &str,
    ) -> bistre_protocol::BistreResult<(String, u64)> {
        if let Some((m, cached, tokens)) = &self.system_prompt
            && *m == mode
        {
            return Ok((cached.clone(), *tokens));
        }
        let prompt = crate::turn_context::build_frozen_system_prompt(
            storage,
            thread_id,
            mode,
            base_system_prompt,
        )?;
        let base_tokens = compaction::estimate_tokens_for_text(&prompt);
        self.system_prompt = Some((mode, prompt.clone(), base_tokens));
        self.memory_snapshot = Some((
            mode,
            crate::agent_context::snapshot_saved_memory_entries(storage, thread_id),
        ));
        Ok((prompt, base_tokens))
    }

    /// Reuses the frozen tool catalog for `mode` (keeping live safety/workspace policy), runs
    /// turn + dynamic tool offers without mutating frozen manifests, and returns
    /// `(catalog, branch_tokens, schema_tokens, notices)`.
    #[expect(
        clippy::too_many_arguments,
        reason = "Coordinates frozen tool catalog reuse, turn offers, and schema token accounting."
    )]
    pub(crate) fn build_step_tool_catalog(
        &mut self,
        storage: &StorageHandle,
        bg_tasks: &crate::bg_tasks::BackgroundTaskManager,
        thread_id: &str,
        model: &str,
        mode: ThreadMode,
        history: &[NodeRecord],
        base_tokens: u64,
        ctx_window: Option<u64>,
        live_catalog: ActiveToolCatalog,
        task_control_offered: &mut bool,
        prune_offered: &mut bool,
    ) -> (ActiveToolCatalog, u64, u64, Vec<String>) {
        let mut catalog = self.reuse_tool_catalog(mode, live_catalog);
        let mut notices =
            crate::agent_tools::offer_turn_tools(&mut catalog, storage, thread_id, mode, history);
        let hist_tokens = compaction::estimate_history_tokens_for_model(history, Some(model));
        let branch_tokens = base_tokens.saturating_add(hist_tokens);
        let mut schema_tokens = catalog.schema_tokens(Some(model));
        let schemas_before = catalog.canonical_schemas.len();
        notices.extend(crate::agent_tools::offer_dynamic_turn_tools(
            &mut catalog,
            bg_tasks,
            thread_id,
            mode,
            branch_tokens.saturating_add(schema_tokens),
            ctx_window,
            task_control_offered,
            prune_offered,
        ));
        let added = catalog
            .canonical_schemas
            .get(schemas_before..)
            .unwrap_or_default();
        schema_tokens = added.iter().fold(schema_tokens, |acc, s| {
            acc.saturating_add(crate::context_breakdown::tool_schema_tokens(s, Some(model)))
        });
        self.freeze_tool_catalog(mode, &mut catalog);
        (catalog, branch_tokens, schema_tokens, notices)
    }

    /// Returns the frozen tool catalog for `mode` with live safety/workspace policy overlaid,
    /// or `live_catalog` when no frozen catalog has been captured for `mode` yet.
    pub(crate) fn reuse_tool_catalog(
        &self,
        mode: ThreadMode,
        live_catalog: ActiveToolCatalog,
    ) -> ActiveToolCatalog {
        match &self.tool_catalog {
            Some((frozen_mode, frozen)) if *frozen_mode == mode => {
                let mut reused = frozen.clone();
                reused.permissions = live_catalog.permissions;
                reused.trust_preset = live_catalog.trust_preset;
                reused.policy_unreadable = live_catalog.policy_unreadable;
                reused.read_only = live_catalog.read_only;
                reused.workspace_root = live_catalog.workspace_root;
                reused.workspace_roots = live_catalog.workspace_roots;
                reused.web_search_endpoint = live_catalog.web_search_endpoint;
                reused
            }
            _ => live_catalog,
        }
    }

    /// Freezes `catalog` after step-0 tool offers if not already frozen.
    pub(crate) fn freeze_tool_catalog(
        &mut self,
        mode: ThreadMode,
        catalog: &mut ActiveToolCatalog,
    ) {
        if !catalog.manifest_frozen {
            catalog.manifest_frozen = true;
            self.tool_catalog = Some((mode, catalog.clone()));
        }
    }

    /// Appends dynamic tool notices, saved-memory deltas, and unloaded-skill overlays to
    /// `history` outside the frozen system prompt, returning the estimated token delta.
    pub(crate) fn inject_trailing_context(
        &self,
        storage: &StorageHandle,
        thread_id: &str,
        model: &str,
        tool_notices: &[String],
        history: &mut Vec<NodeRecord>,
    ) -> u64 {
        let mut sections: Vec<String> = Vec::new();
        if !tool_notices.is_empty() {
            sections.push(format!(
                "[Turn tool availability updates]\n{}",
                tool_notices.join("\n")
            ));
        }
        if let Some((_, baseline)) = &self.memory_snapshot
            && let Some(delta) =
                crate::agent_context::saved_memory_delta_section(storage, thread_id, baseline)
        {
            sections.push(delta);
        }
        match crate::context::skills::load_unloaded_skills(storage, thread_id) {
            Ok(unloaded_skills) => {
                if let Some(unloaded) =
                    crate::context::skills::format_unloaded_skills_overlay(&unloaded_skills)
                {
                    sections.push(unloaded);
                }
            }
            Err(err) => {
                tracing::warn!(
                    key = err.key.as_key(),
                    thread_id,
                    "failed to load unloaded skills overlay"
                );
            }
        }
        if sections.is_empty() {
            return 0;
        }
        let len_before = history.len();
        crate::turn_context::append_ephemeral_trailing_context(
            thread_id,
            sections.join("\n\n"),
            history,
        );
        history
            .get(len_before..)
            .filter(|added| !added.is_empty())
            .map_or(0, |added| {
                compaction::estimate_history_tokens_for_model(added, Some(model))
            })
    }
}
