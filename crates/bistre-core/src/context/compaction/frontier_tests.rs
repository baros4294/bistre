use std::sync::Arc;

use bistre_protocol::{NodeRecord, NodeRole, ThreadMode};
use bistre_storage::StorageHandle;
use tempfile::tempdir;

use super::*;
use crate::compaction::{
    CompactionBudget, CompactionRequest, CompactionService, project_effective_history,
    read_index_full_build_count, reset_read_index_full_build_count, undo_compaction,
};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn make_turn_batch(start: usize, count: usize) -> Vec<Arc<NodeRecord>> {
    (start..start + count)
        .map(|i| {
            Arc::new(NodeRecord {
                id: format!("n-{i:04}"),
                thread_id: "t-frontier".to_owned(),
                parent_id: i.checked_sub(1).map(|p| format!("n-{p:04}")),
                role: match i % 3 {
                    0 => NodeRole::User,
                    1 => NodeRole::Assistant,
                    _ => NodeRole::Tool,
                },
                content: format!("Payload line #{i} {}", "word ".repeat(64)),
                provider_meta_json: None,
                created_at_ms: i64::try_from(i).unwrap_or(0),
            })
        })
        .collect()
}

#[test]
fn frontier_advance_reuses_arcs_without_rebuild() -> TestResult {
    reset_read_index_full_build_count();
    let mut frontier = CompactionFrontier::new(42);
    let batch1 = make_turn_batch(0, 60);
    frontier.advance(&batch1, 200, 100, true, false);
    let first_upto = frontier
        .compact_upto_idx()
        .ok_or("expected frozen prefix")?;
    let frozen_ptrs: Vec<Arc<NodeRecord>> = frontier
        .nodes()
        .get(..=first_upto)
        .ok_or("frozen slice")?
        .to_vec();

    let batch2 = make_turn_batch(60, 60);
    frontier.advance(&batch2, 200, 100, true, false);
    let second_upto = frontier
        .compact_upto_idx()
        .ok_or("expected second freeze")?;
    assert!(second_upto > first_upto);
    assert_eq!(read_index_full_build_count(), 0);
    for (idx, prev_arc) in frozen_ptrs.iter().enumerate() {
        let cur_arc = frontier.nodes().get(idx).ok_or("missing frozen node")?;
        assert!(
            Arc::ptr_eq(prev_arc, cur_arc),
            "frozen prefix node {idx} must reuse existing Arc handle"
        );
    }
    Ok(())
}

#[test]
fn effective_branch_matches_projected_history() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("eff.sqlite"))?;
    let thread = storage.create_thread(None, "Eff", ThreadMode::Act, None, None)?;
    let append_turns = |start: usize,
                        end: usize,
                        mut p: Option<String>|
     -> Result<Vec<String>, Box<dyn std::error::Error>> {
        let mut out = Vec::new();
        for i in start..end {
            let role = if i % 2 == 0 {
                NodeRole::User
            } else {
                NodeRole::Assistant
            };
            let n = storage.append_node(
                thread.id.clone(),
                p,
                role,
                format!("Turn {i} {}", "x".repeat(120)),
                None,
            )?;
            p = Some(n.id.clone());
            out.push(n.id);
        }
        Ok(out)
    };
    let ids = append_turns(0, 14, None)?;
    let leaf1 = ids.last().ok_or("leaf1")?.clone();
    assert_eq!(
        storage.list_effective_branch(&thread.id, &leaf1, None)?,
        project_effective_history(&storage.list_branch(&thread.id, &leaf1)?, None)
    );
    let pin_id = ids.get(2).ok_or("pin")?.clone();
    storage.set_kv_meta(
        format!("thread_context_start:{}", thread.id),
        pin_id.clone(),
    )?;
    let compact_at = |leaf: &str, text: &str| {
        CompactionService::compact(
            &storage,
            CompactionRequest {
                thread_id: &thread.id,
                leaf_id: Some(leaf),
                budget: CompactionBudget::RecentTurns(4),
                custom_summary_text: Some(text),
                extra_ledgers: None,
                events_tx: None,
            },
        )
    };
    let s1 = compact_at(&leaf1, "Summary 1")?;
    let stage2 = append_turns(14, 22, Some(s1.id))?;
    let s2 = compact_at(stage2.last().ok_or("head")?, "Summary 2")?;
    let after_s2 = storage.append_node(
        thread.id.clone(),
        Some(s2.id),
        NodeRole::User,
        "Follow-up".to_owned(),
        None,
    )?;
    for pin in [None, Some(pin_id.as_str()), Some(after_s2.id.as_str())] {
        assert_eq!(
            storage.list_effective_branch(&thread.id, &after_s2.id, pin)?,
            project_effective_history(&storage.list_branch(&thread.id, &after_s2.id)?, pin),
            "mismatch for pin={pin:?}"
        );
    }
    Ok(())
}

#[test]
fn frontier_checkpoint_invalidates_on_mutations() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("inv.sqlite"))?;
    let thread = storage.create_thread(None, "Inv", ThreadMode::Act, None, None)?;
    let mut parent = None;
    let mut user_id = String::new();
    for i in 0..8_usize {
        let role = if i % 2 == 0 {
            NodeRole::User
        } else {
            NodeRole::Assistant
        };
        let n = storage.append_node(thread.id.clone(), parent, role, format!("Msg {i}"), None)?;
        if i == 0 {
            user_id = n.id.clone();
        }
        parent = Some(n.id);
    }
    let summary = CompactionService::compact(
        &storage,
        CompactionRequest {
            thread_id: &thread.id,
            leaf_id: parent.as_deref(),
            budget: CompactionBudget::RecentTurns(2),
            custom_summary_text: Some("Initial summary"),
            extra_ledgers: None,
            events_tx: None,
        },
    )?;

    let seed_cp = |s: &StorageHandle, tid: &str, head: &str| -> BistreResult<()> {
        let mut f = CompactionFrontier::new(77);
        f.push_node(Arc::new(NodeRecord {
            id: head.to_owned(),
            thread_id: tid.to_owned(),
            parent_id: None,
            role: NodeRole::User,
            content: "x".to_owned(),
            provider_meta_json: None,
            created_at_ms: 0,
        }));
        f.save_checkpoint(s, tid)
    };

    // 1. rewrite_compaction_summary invalidates checkpoint
    seed_cp(&storage, &thread.id, &summary.id)?;
    assert!(CompactionFrontier::load_checkpoint(&storage, &thread.id).is_some());
    storage.rewrite_compaction_summary(&thread.id, &summary.id, "Edited summary")?;
    assert!(CompactionFrontier::load_checkpoint(&storage, &thread.id).is_none());

    // 2. context_exclusion::set invalidates checkpoint
    seed_cp(&storage, &thread.id, &summary.id)?;
    crate::context_exclusion::set(&storage, &thread.id, &user_id, true)?;
    assert!(CompactionFrontier::load_checkpoint(&storage, &thread.id).is_none());

    // 3. thread_context_start pin change invalidates checkpoint
    seed_cp(&storage, &thread.id, &summary.id)?;
    storage.set_kv_meta(
        format!("thread_context_start:{}", thread.id),
        user_id.clone(),
    )?;
    assert!(CompactionFrontier::load_checkpoint(&storage, &thread.id).is_none());

    // 4. thread_masked_tools change invalidates checkpoint
    seed_cp(&storage, &thread.id, &summary.id)?;
    storage.set_kv_meta(
        format!("thread_masked_tools:{}", thread.id),
        "[]".to_owned(),
    )?;
    assert!(CompactionFrontier::load_checkpoint(&storage, &thread.id).is_none());

    // 5. undo_compaction invalidates checkpoint
    seed_cp(&storage, &thread.id, &summary.id)?;
    undo_compaction(&storage, &thread.id, &summary.id)?;
    assert!(CompactionFrontier::load_checkpoint(&storage, &thread.id).is_none());
    Ok(())
}

#[test]
fn compact_persists_dag_fold_unfolds_losslessly() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("dag_fold.sqlite"))?;
    let thread = storage.create_thread(None, "DagFold", ThreadMode::Act, None, None)?;
    let mut parent = None;
    for i in 0..8_usize {
        let role = if i % 2 == 0 {
            NodeRole::User
        } else {
            NodeRole::Assistant
        };
        let n = storage.append_node(
            thread.id.clone(),
            parent,
            role,
            format!("Turn {i}: {}", "detail ".repeat(24)),
            None,
        )?;
        parent = Some(n.id);
    }
    let summary = CompactionService::compact(
        &storage,
        CompactionRequest {
            thread_id: &thread.id,
            leaf_id: parent.as_deref(),
            budget: CompactionBudget::RecentTurns(2),
            custom_summary_text: Some("Folded turns 0..5"),
            extra_ledgers: None,
            events_tx: None,
        },
    )?;

    let fold_nodes =
        storage.list_dag_nodes(&thread.id, Some(bistre_protocol::NodeKind::BranchFold))?;
    assert_eq!(fold_nodes.len(), 1);
    let fold_node = fold_nodes.first().ok_or("missing fold node")?;
    let meta = crate::compaction::parse_meta_json(summary.provider_meta_json.as_deref())
        .ok_or("missing summary meta")?;
    assert_eq!(
        meta.get("dag_fold_node_id")
            .and_then(serde_json::Value::as_str),
        Some(fold_node.id.as_str())
    );
    let folded_ref = storage
        .get_dag_ref(&thread.id, "folded")?
        .ok_or("missing folded dag ref")?;
    let dag = storage.load_thread_dag(&thread.id)?;
    let unfolded = bistre_protocol::dag::unfold_branch(&dag, &folded_ref.head_node_id)?;
    assert_eq!(unfolded.len(), 8);

    let projected =
        crate::turn_context::project_turn_history(&storage, &thread.id, &summary.id, true)?;
    assert!(
        projected
            .iter()
            .any(|n| n.content.contains("Folded turns 0..5"))
    );
    assert!(projected.iter().any(|n| n.content.contains("Turn 7:")));

    undo_compaction(&storage, &thread.id, &summary.id)?;
    assert!(storage.get_dag_ref(&thread.id, "folded")?.is_none());
    assert_eq!(
        storage
            .list_dag_nodes(&thread.id, Some(bistre_protocol::NodeKind::BranchFold))?
            .len(),
        1
    );
    Ok(())
}

#[test]
fn legacy_prefold_thread_assembles_folds_cleanly() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("legacy_fold.sqlite"))?;
    let thread = storage.create_thread(None, "Legacy", ThreadMode::Act, None, None)?;
    let mut parent = None;
    for i in 0..6_usize {
        let role = if i % 2 == 0 {
            NodeRole::User
        } else {
            NodeRole::Assistant
        };
        let n = storage.append_node(
            thread.id.clone(),
            parent,
            role,
            format!("Legacy turn {i}"),
            None,
        )?;
        parent = Some(n.id);
    }
    let leaf = parent.ok_or("leaf")?;
    storage.set_kv_meta(
        format!("{COMPACTION_FRONTIER_KV_PREFIX}{}", thread.id),
        "{\"stale\":true}".to_owned(),
    )?;
    storage.delete_dag_ref(&thread.id, "folded")?;

    let pre = crate::turn_context::project_turn_history(&storage, &thread.id, &leaf, true)?;
    assert_eq!(pre.len(), 6);

    let summary = CompactionService::compact(
        &storage,
        CompactionRequest {
            thread_id: &thread.id,
            leaf_id: Some(&leaf),
            budget: CompactionBudget::RecentTurns(2),
            custom_summary_text: Some("Legacy folded cleanly"),
            extra_ledgers: None,
            events_tx: None,
        },
    )?;
    assert!(storage.get_dag_ref(&thread.id, "folded")?.is_some());
    assert!(CompactionFrontier::load_checkpoint(&storage, &thread.id).is_none());
    let post = crate::turn_context::project_turn_history(&storage, &thread.id, &summary.id, true)?;
    assert!(
        post.iter()
            .any(|n| n.content.contains("Legacy folded cleanly"))
    );
    Ok(())
}
