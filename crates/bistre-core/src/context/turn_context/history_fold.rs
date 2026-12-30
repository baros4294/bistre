//! Automatic and forced DAG branch folding budgets and persistence.

use bistre_protocol::dag::{
    FoldBranchRequest, FoldBudget, FoldOutcome, FoldProjection, NodeId, default_dag_node_tokens,
    deterministic_fold_summary, fold_and_project_branch_in_dag, project_folded_context,
};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use bistre_storage::StorageHandle;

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

/// Checks token pressure and branch depth for `expected_head_id` and persists a deterministic
/// `BranchFold` node when the threshold is crossed, returning the committed active head.
pub(crate) fn maybe_fold_active_branch(
    storage: &StorageHandle,
    thread_id: &str,
    expected_head_id: &str,
    ctx_window: Option<u64>,
    base_tokens: u64,
    now_ms: i64,
) -> BistreResult<Option<NodeId>> {
    fold_active_branch_with_budget(storage, thread_id, expected_head_id, now_ms, |active_len| {
        compute_fold_budget(ctx_window, base_tokens, active_len)
    })
}

/// Forces a deterministic `BranchFold` on `expected_head_id` after a mid-turn provider context
/// overflow, keeping the most recent two atomic turn groups verbatim and returning the committed
/// active head.
pub(crate) fn force_fold_active_branch(
    storage: &StorageHandle,
    thread_id: &str,
    expected_head_id: &str,
    now_ms: i64,
) -> BistreResult<Option<NodeId>> {
    fold_active_branch_with_budget(storage, thread_id, expected_head_id, now_ms, |_| {
        FoldBudget::with_recent(0, 1, 2)
    })
}

fn fold_active_branch_with_budget(
    storage: &StorageHandle,
    thread_id: &str,
    expected_head_id: &str,
    now_ms: i64,
    budget_for_len: impl FnOnce(usize) -> FoldBudget,
) -> BistreResult<Option<NodeId>> {
    let Ok(head_id) = NodeId::parse(expected_head_id) else {
        return Ok(None);
    };
    let mut dag = storage.load_thread_dag(thread_id)?;
    if dag.get(&head_id).is_none() {
        return Ok(None);
    }
    let active_len = project_folded_context(&dag, &head_id)?.len();
    let pinned_raw = storage.get_kv_meta(&format!("thread_context_start:{thread_id}"))?;
    let pinned_node = pinned_raw
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .and_then(|s| {
            if let Ok(id) = NodeId::parse(s) {
                Some(id)
            } else {
                tracing::warn!(
                    thread_id,
                    pinned = s,
                    "ignoring malformed thread_context_start pin during branch fold"
                );
                None
            }
        });
    let budget = budget_for_len(active_len);
    let req = FoldBranchRequest {
        thread_id,
        head_id: &head_id,
        budget,
        pinned_start: pinned_node.as_ref(),
        ref_name: None,
        created_at_ms: now_ms,
    };
    let FoldProjection {
        outcome:
            FoldOutcome::Folded {
                fold_node_id,
                reanchored_tail_ids,
                ..
            },
        projected_slots,
    } = fold_and_project_branch_in_dag(
        &mut dag,
        &req,
        deterministic_fold_summary,
        default_dag_node_tokens,
    )?
    else {
        return Ok(None);
    };
    let fold_pos = projected_slots
        .len()
        .checked_sub(reanchored_tail_ids.len().saturating_add(1))
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
    let fold_node = projected_slots
        .get(&dag, fold_pos)
        .filter(|n| n.id == fold_node_id)
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
    let mut reanchored_tail = Vec::with_capacity(reanchored_tail_ids.len());
    for offset in 0..reanchored_tail_ids.len() {
        let node = projected_slots
            .get(&dag, fold_pos + 1 + offset)
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        reanchored_tail.push(node.clone());
    }
    let persisted_head =
        storage.persist_branch_fold(&head_id, fold_node, &reanchored_tail, &reanchored_tail_ids)?;
    Ok(Some(persisted_head))
}

#[cfg(test)]
mod tests {
    use super::{
        DEFAULT_FOLD_CONTEXT_TOKENS, DEFAULT_MAX_ACTIVE_BRANCH_DEPTH,
        DEPTH_FOLD_KEEP_RECENT_TOKENS, DEPTH_FOLD_MIN_RECENT_GROUPS, MIN_FOLD_TARGET_TOKENS,
        compute_fold_budget,
    };

    #[test]
    fn compute_fold_budget_clamps_underflow_and_switches_on_branch_depth() {
        let default_budget = compute_fold_budget(None, 0, 10);
        assert_eq!(
            default_budget.max_context_tokens,
            DEFAULT_FOLD_CONTEXT_TOKENS
        );

        // When base_tokens exceeds 75% of window, target clamps to MIN_FOLD_TARGET_TOKENS.
        let saturated = compute_fold_budget(Some(1_000), 10_000, 10);
        assert_eq!(saturated.max_context_tokens, MIN_FOLD_TARGET_TOKENS);

        // Deep branches trigger recent-tail folding with bounded verbatim tokens and groups.
        let deep = compute_fold_budget(Some(200_000), 1_000, DEFAULT_MAX_ACTIVE_BRANCH_DEPTH + 1);
        assert_eq!(deep.max_context_tokens, 0);
        assert_eq!(deep.keep_recent_tokens, DEPTH_FOLD_KEEP_RECENT_TOKENS);
        assert_eq!(deep.min_recent_groups, DEPTH_FOLD_MIN_RECENT_GROUPS);
    }

    #[test]
    fn pin_fold_unpin_force_fold_absorbs_prior_fold_and_allows_delete()
    -> Result<(), Box<dyn std::error::Error>> {
        use bistre_protocol::dag::{NodePayload, unfold_branch};
        use bistre_protocol::{NodeKind, NodeRole, ThreadMode};
        use bistre_storage::StorageHandle;
        use tempfile::tempdir;

        let dir = tempdir()?;
        let storage =
            StorageHandle::open_test_ephemeral(dir.path().join("core_pin_unpin_fold.sqlite"))?;
        let thread = storage.create_thread(None, "CorePinFold", ThreadMode::Act, None, None)?;
        let mut ids = Vec::new();
        let mut expected = Vec::new();
        let mut parent: Option<String> = None;
        for i in 0..8 {
            let role = if i % 2 == 0 {
                NodeRole::User
            } else {
                NodeRole::Assistant
            };
            let text = format!("turn-{i}");
            let rec =
                storage.append_node(thread.id.clone(), parent.clone(), role, text.clone(), None)?;
            parent = Some(rec.id.clone());
            ids.push(rec.id);
            expected.push(text);
        }
        let pin_key = format!("thread_context_start:{}", thread.id);
        let pin_id = ids.get(1).ok_or("missing pin")?;
        storage.set_kv_meta(pin_key.clone(), pin_id.clone())?;
        let head0 = ids.last().ok_or("missing head0")?;

        let head1 = super::force_fold_active_branch(&storage, &thread.id, head0, 100)?
            .ok_or("expected first forced fold")?;
        storage.delete_kv_meta(pin_key)?;
        let head2 =
            super::force_fold_active_branch(&storage, &thread.id, head1.to_hex().as_str(), 200)?
                .ok_or("expected second forced fold after unpin")?;

        let dag = storage.load_thread_dag(&thread.id)?;
        let active = bistre_protocol::dag::project_folded_context(&dag, &head2)?;
        let active_folds: Vec<_> = active
            .iter()
            .filter(|n| n.kind == NodeKind::BranchFold)
            .collect();
        assert_eq!(active_folds.len(), 1);
        match active_folds.first().ok_or("missing fold")?.payload.as_ref() {
            NodePayload::BranchFold { folded_count, .. } => assert_eq!(*folded_count, 6),
            other => return Err(format!("expected BranchFold, got {other:?}").into()),
        }
        let unfolded: Vec<String> = unfold_branch(&dag, &head2)?
            .into_iter()
            .filter_map(|n| match n.payload.as_ref() {
                NodePayload::Message { content, .. } => Some(content.clone()),
                _ => None,
            })
            .collect();
        assert_eq!(unfolded, expected);

        storage.delete_node(
            thread.id.clone(),
            ids.get(2).ok_or("missing turn-2")?.clone(),
        )?;
        let head3_hex = storage
            .get_thread(&thread.id)?
            .and_then(|th| th.active_head_node_id)
            .ok_or("missing head after delete")?;
        let head3 = bistre_protocol::dag::NodeId::parse(&head3_hex)?;
        let dag_after = storage.load_thread_dag(&thread.id)?;
        let unfolded_after: Vec<String> = unfold_branch(&dag_after, &head3)?
            .into_iter()
            .filter_map(|n| match n.payload.as_ref() {
                NodePayload::Message { content, .. } => Some(content.clone()),
                _ => None,
            })
            .collect();
        let expected_after: Vec<String> = expected.into_iter().filter(|m| m != "turn-2").collect();
        assert_eq!(unfolded_after, expected_after);
        Ok(())
    }
}
