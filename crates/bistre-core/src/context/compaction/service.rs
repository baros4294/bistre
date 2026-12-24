//! Unified [`CompactionService`] entrypoint for all reversible branch compaction triggers:
//! auto-precompact, overflow recovery, `context_prune` fold, and manual compact commands.
//!
//! Folds incrementally from the latest active `CompactionSummary` using SQLite's bounded
//! `list_effective_branch` query, enforcing identical token-budget scaling, atomic turn-group
//! boundaries, Fixed Context Start pin preservation, single-pass ledger merge, frontier
//! checkpoint invalidation, and `NodeCommitted` event emission.

use bistre_protocol::compaction::{
    CompactionBudget, CompactionPolicy, SummaryMetaInput, append_provenance_footer,
    build_summary_meta_json, extract_provenance_refs, prior_summary_lineage, slice_after_pin,
    split_branch_recent_turns,
};
use bistre_protocol::{BistreResult, EngineEvent, NodeRecord, NodeRole};
use bistre_storage::StorageHandle;

use super::frontier::CompactionFrontier;
use super::handoff_ledger::{
    StageHandoffLedgers, apply_ledgers_to_summary_body, collect_branch_ledgers,
};
use super::synthesize_local_summary;
use super::tool_compaction::evict_superseded_reads_for_summary;
use super::turn_groups::{partition_atomic_turn_groups, split_branch_with_policy};

/// Parameters for one [`CompactionService::compact`] invocation.
#[derive(Clone, Copy)]
pub(crate) struct CompactionRequest<'a> {
    pub(crate) thread_id: &'a str,
    pub(crate) leaf_id: Option<&'a str>,
    pub(crate) budget: CompactionBudget,
    pub(crate) custom_summary_text: Option<&'a str>,
    pub(crate) extra_ledgers: Option<&'a StageHandoffLedgers>,
    pub(crate) events_tx: Option<&'a tokio::sync::broadcast::Sender<EngineEvent>>,
}

impl<'a> CompactionRequest<'a> {
    #[must_use]
    pub(crate) fn auto(
        thread_id: &'a str,
        leaf_id: &'a str,
        ctx_window: Option<u64>,
        cache_ratio_permille: u64,
        events_tx: &'a tokio::sync::broadcast::Sender<EngineEvent>,
    ) -> Self {
        Self {
            thread_id,
            leaf_id: Some(leaf_id),
            budget: CompactionBudget::scaled_with_fallback(ctx_window, cache_ratio_permille),
            custom_summary_text: None,
            extra_ledgers: None,
            events_tx: Some(events_tx),
        }
    }
}

/// Unified compaction coordinator shared across all compaction triggers.
pub(crate) struct CompactionService;

impl CompactionService {
    /// Compacts the effective branch ending at `req.leaf_id` (or the thread's active head)
    /// incrementally from any prior `CompactionSummary`, persists the new summary node,
    /// invalidates any cached frontier checkpoint, and emits `NodeCommitted` if `events_tx` is set.
    pub(crate) fn compact(
        storage: &StorageHandle,
        req: CompactionRequest<'_>,
    ) -> BistreResult<NodeRecord> {
        let leaf_id = resolve_leaf_id(storage, req.thread_id, req.leaf_id)?;
        let pin = storage.get_kv_meta(&format!("thread_context_start:{}", req.thread_id))?;
        let effective = storage.list_effective_branch(req.thread_id, &leaf_id, pin.as_deref())?;
        let (pin_id, compactable) =
            slice_after_pin(&effective, pin.as_deref(), partition_atomic_turn_groups);
        let Some((to_compact, [first_kept, ..])) =
            compute_split(&compactable, req.budget).and_then(|i| compactable.split_at_checked(i))
        else {
            return Err(crate::tool_spill::err_invalid(
                "not_enough_messages_to_compact",
            ));
        };
        let (summary_level, child_summary_ids) = prior_summary_lineage(&compactable);
        let (touched_files, blob_refs) = extract_provenance_refs(to_compact);
        let span = (
            to_compact.first().map_or("", |n| n.id.as_str()),
            to_compact.last().map_or("", |n| n.id.as_str()),
        );
        let base_body = req
            .custom_summary_text
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map_or_else(
                || synthesize_local_summary(&evict_superseded_reads_for_summary(to_compact)),
                str::to_owned,
            );
        let mut ledgers = collect_branch_ledgers(&effective);
        if let Some(extra) = req.extra_ledgers {
            ledgers.merge_from(extra);
        }
        let (ledger_body, merged_ledgers) = apply_ledgers_to_summary_body(base_body, &ledgers);
        let recall_on = crate::events::ok_or_warn(
            storage.load_settings(),
            "settings unreadable; omitting recall hint",
        )
        .is_some_and(|s| s.trust_preset != bistre_protocol::TrustPreset::Off);
        let summary_body = append_provenance_footer(
            ledger_body,
            to_compact.len(),
            span,
            &touched_files,
            &blob_refs,
            recall_on,
        );
        let meta = build_summary_meta_json(&SummaryMetaInput {
            compacted_count: to_compact.len(),
            first_kept_node_id: &first_kept.id,
            summary_level,
            child_summary_ids: &child_summary_ids,
            span,
            touched_files: &touched_files,
            blob_refs: &blob_refs,
            pin_id: pin_id.as_deref(),
            merged_ledgers: &merged_ledgers,
        });
        let summary = storage.append_node(
            req.thread_id.to_owned(),
            Some(leaf_id),
            NodeRole::CompactionSummary,
            summary_body,
            Some(meta),
        )?;
        CompactionFrontier::invalidate_checkpoint(storage, req.thread_id);
        if let Some(tx) = req.events_tx {
            let ev = EngineEvent::NodeCommitted {
                node: summary.clone(),
            };
            crate::events::emit_logged(storage, tx, Some(req.thread_id.to_owned()), ev);
        }
        Ok(summary)
    }
}

fn resolve_leaf_id(
    storage: &StorageHandle,
    thread_id: &str,
    explicit_leaf: Option<&str>,
) -> BistreResult<String> {
    if let Some(leaf) = explicit_leaf.map(str::trim).filter(|s| !s.is_empty()) {
        return Ok(leaf.to_owned());
    }
    if let Some(head) = storage
        .get_thread(thread_id)?
        .and_then(|t| t.active_head_node_id)
    {
        return Ok(head);
    }
    storage
        .list_nodes(thread_id)?
        .pop()
        .map(|n| n.id)
        .ok_or_else(|| crate::tool_spill::err_not_found("no_messages"))
}

fn compute_split(nodes: &[&NodeRecord], budget: CompactionBudget) -> Option<usize> {
    let by_turns = |keep| split_branch_recent_turns(&partition_atomic_turn_groups(nodes), keep);
    match budget {
        CompactionBudget::Tokens {
            keep_recent_tokens,
            min_recent_turn_groups,
            cache_ratio_permille,
            fallback_keep_turns,
        } => {
            let policy = CompactionPolicy::for_cache_ratio(
                keep_recent_tokens,
                min_recent_turn_groups,
                cache_ratio_permille,
            );
            split_branch_with_policy(nodes, policy)
                .or_else(|| fallback_keep_turns.and_then(by_turns))
        }
        CompactionBudget::RecentTurns(keep) => by_turns(keep),
    }
}
