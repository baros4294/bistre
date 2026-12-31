use std::sync::Arc;
use std::sync::atomic::Ordering;

use bistre_protocol::{
    BistreResult, DagBranchRelation, DagNode, HybridSourceKind, MemoryScopeKind, NodeId,
    NodePayload, NodeRole, ThreadMode, ToolOutcomeSignal,
};
use serde_json::json;

use crate::{HybridSearchQuery, StorageHandle};

fn open_temp_store(name: &str) -> BistreResult<(tempfile::TempDir, Arc<StorageHandle>)> {
    let dir = tempfile::tempdir().map_err(|_| {
        bistre_protocol::BistreError::new(bistre_protocol::DiagnosticKey::StorageIoError)
    })?;
    let store = StorageHandle::open_test_ephemeral(dir.path().join(name))?;
    Ok((dir, store))
}

#[test]
fn hybrid_search_unifies_dag_nodes_memories() -> BistreResult<()> {
    let (_dir, store) = open_temp_store("hybrid_unified.db")?;
    let t = store.create_thread(Some("ws-u".into()), "Main", ThreadMode::Act, None, None)?;
    let n = store.append_node(
        t.id.clone(),
        None,
        NodeRole::Assistant,
        "zephyr_token verified architecture note".to_owned(),
        None,
    )?;
    let m = store.upsert_memory_entry(
        None,
        MemoryScopeKind::Thread,
        t.id.clone(),
        "zephyr_rule".to_owned(),
        "zephyr_token persistent rule".to_owned(),
        Some(t.id.clone()),
        true,
    )?;

    let mut q = HybridSearchQuery::new("zephyr_token", &t.id);
    q.reference_time_ms = Some(n.created_at_ms.max(m.updated_at_ms) + 1_000);
    let hits = store.hybrid_search(&q)?;
    assert_eq!(hits.len(), 2);
    assert!(
        hits.iter()
            .any(|h| h.source_kind == HybridSourceKind::DagNode && h.id == n.id)
    );
    assert!(hits.iter().any(|h| {
        h.source_kind == HybridSourceKind::MemoryEntry
            && h.id == m.id
            && h.memory_scope == Some(MemoryScopeKind::Thread)
            && h.is_pinned
    }));
    Ok(())
}

#[test]
fn hybrid_search_ranks_active_branch_above_sibling_above_cross() -> BistreResult<()> {
    let (_dir, store) = open_temp_store("hybrid_ancestry.db")?;
    let t1 = store.create_thread(Some("ws-dag".into()), "T1", ThreadMode::Act, None, None)?;
    let t2 = store.create_thread(Some("ws-dag".into()), "T2", ThreadMode::Act, None, None)?;

    let root = store.append_node(t1.id.clone(), None, NodeRole::User, "root".to_owned(), None)?;
    let sibling = store.append_node(
        t1.id.clone(),
        Some(root.id.clone()),
        NodeRole::Assistant,
        "cobalt_lattice shared token".to_owned(),
        None,
    )?;
    let active = store.append_node(
        t1.id.clone(),
        Some(root.id.clone()),
        NodeRole::Assistant,
        "cobalt_lattice shared token".to_owned(),
        None,
    )?;
    let cross = store.append_node(
        t2.id.clone(),
        None,
        NodeRole::Assistant,
        "cobalt_lattice shared token".to_owned(),
        None,
    )?;

    let ref_ms = active.created_at_ms.max(cross.created_at_ms) + 1_000;
    let mut q = HybridSearchQuery::new("cobalt_lattice", &t1.id);
    q.allow_cross_thread = true;
    q.include_memories = false;
    q.active_head_override = Some(&active.id);
    q.reference_time_ms = Some(ref_ms);
    let hits = store.hybrid_search(&q)?;
    let ids: Vec<&str> = hits.iter().map(|h| h.id.as_str()).collect();
    assert_eq!(
        ids,
        vec![active.id.as_str(), sibling.id.as_str(), cross.id.as_str()]
    );
    assert_eq!(
        hits.first().map(|h| h.branch_relation),
        Some(DagBranchRelation::ActiveBranchAncestor)
    );
    assert_eq!(
        hits.get(1).map(|h| h.branch_relation),
        Some(DagBranchRelation::SiblingBranch)
    );
    assert_eq!(
        hits.get(2).map(|h| h.branch_relation),
        Some(DagBranchRelation::SameWorkspaceThread)
    );
    Ok(())
}

#[test]
fn hybrid_search_weights_tool_outcomes_explicitly() -> BistreResult<()> {
    let (_dir, store) = open_temp_store("hybrid_tools.db")?;
    let t = store.create_thread(Some("ws-tool".into()), "Tools", ThreadMode::Act, None, None)?;
    let err_n = store.append_node(
        t.id.clone(),
        None,
        NodeRole::Tool,
        "quartz_build output line".to_owned(),
        Some(json!({"tool_result": {"name": "shell", "is_error": true}}).to_string()),
    )?;
    let masked_n = store.append_node(
        t.id.clone(),
        Some(err_n.id.clone()),
        NodeRole::Tool,
        "quartz_build output line".to_owned(),
        Some(json!({"tool_result": {"name": "read", "is_error": false}}).to_string()),
    )?;
    let ok_n = store.append_node(
        t.id.clone(),
        Some(masked_n.id.clone()),
        NodeRole::Tool,
        "quartz_build output line".to_owned(),
        Some(json!({"tool_result": {"name": "shell", "is_error": false}}).to_string()),
    )?;
    store.set_kv_meta(
        format!("thread_masked_tools:{}", t.id),
        json!([masked_n.id]).to_string(),
    )?;

    let mut q = HybridSearchQuery::new("quartz_build", &t.id);
    q.include_memories = false;
    q.reference_time_ms = Some(ok_n.created_at_ms + 1_000);
    let hits = store.hybrid_search(&q)?;
    let ids: Vec<&str> = hits.iter().map(|h| h.id.as_str()).collect();
    assert_eq!(
        ids,
        vec![ok_n.id.as_str(), masked_n.id.as_str(), err_n.id.as_str()]
    );
    assert_eq!(
        hits.first().map(|h| h.tool_outcome),
        Some(ToolOutcomeSignal::Success)
    );
    assert_eq!(
        hits.get(1).map(|h| h.tool_outcome),
        Some(ToolOutcomeSignal::Masked)
    );
    assert_eq!(
        hits.get(2).map(|h| h.tool_outcome),
        Some(ToolOutcomeSignal::Error)
    );
    Ok(())
}

#[test]
fn hybrid_search_cjk_nodes_memories_with_corrupt_rebuild() -> BistreResult<()> {
    let dir = tempfile::tempdir().map_err(|_| {
        bistre_protocol::BistreError::new(bistre_protocol::DiagnosticKey::StorageIoError)
    })?;
    let db_path = dir.path().join("hybrid_cjk.db");
    let store = StorageHandle::open(&db_path)?;
    let t = store.create_thread(Some("ws-cjk".into()), "CJK", ThreadMode::Act, None, None)?;
    let n = store.append_node(
        t.id.clone(),
        None,
        NodeRole::User,
        "新しいAPI設計ガイドを確認".to_owned(),
        None,
    )?;
    let m = store.upsert_memory_entry(
        None,
        MemoryScopeKind::Thread,
        t.id.clone(),
        "設計メモ".to_owned(),
        "日本語設計レビューの要点".to_owned(),
        Some(t.id.clone()),
        false,
    )?;

    let q = HybridSearchQuery::new("設計", &t.id);
    let hits = store.hybrid_search(&q)?;
    assert_eq!(hits.len(), 2);
    assert!(
        hits.iter()
            .any(|h| h.source_kind == HybridSourceKind::DagNode && h.id == n.id)
    );
    assert!(
        hits.iter()
            .any(|h| h.source_kind == HybridSourceKind::MemoryEntry && h.id == m.id)
    );

    // Also verify scan fallback + FTS rebuild preserves CJK memory recall.
    store.shared.fts_stale.store(true, Ordering::Release);
    let scan_hits = store.hybrid_search(&q)?;
    assert_eq!(scan_hits.len(), 2);
    store.set_kv_meta("search.fts_stale".to_owned(), "1".to_owned())?;
    drop(store);

    let reopened = StorageHandle::open(&db_path)?;
    let rebuilt_hits = reopened.hybrid_search(&q)?;
    assert_eq!(rebuilt_hits.len(), 2);
    Ok(())
}

#[test]
fn hybrid_search_enforces_strict_workspace_isolation() -> BistreResult<()> {
    let (_dir, store) = open_temp_store("hybrid_ws_iso.db")?;
    let a1 = store.create_thread(Some("ws-a".into()), "A1", ThreadMode::Act, None, None)?;
    let a2 = store.create_thread(Some("ws-a".into()), "A2", ThreadMode::Act, None, None)?;
    let a_priv = store.create_thread(
        Some("ws-a".into()),
        "APriv",
        ThreadMode::Act,
        Some("private"),
        None,
    )?;
    let b1 = store.create_thread(Some("ws-b".into()), "B1", ThreadMode::Act, None, None)?;

    let na2 = store.append_node(
        a2.id.clone(),
        None,
        NodeRole::User,
        "prism_secret alpha".to_owned(),
        None,
    )?;
    store.append_node(
        a_priv.id.clone(),
        None,
        NodeRole::User,
        "prism_secret private".to_owned(),
        None,
    )?;
    store.append_node(
        b1.id.clone(),
        None,
        NodeRole::User,
        "prism_secret beta".to_owned(),
        None,
    )?;

    let ma_ws = store.upsert_memory_entry(
        None,
        MemoryScopeKind::Workspace,
        "ws-a".to_owned(),
        "a_ws".to_owned(),
        "prism_secret ws alpha".to_owned(),
        Some(a1.id.clone()),
        false,
    )?;
    store.upsert_memory_entry(
        None,
        MemoryScopeKind::Workspace,
        "ws-b".to_owned(),
        "b_ws".to_owned(),
        "prism_secret ws beta".to_owned(),
        Some(b1.id.clone()),
        false,
    )?;
    store.upsert_memory_entry(
        None,
        MemoryScopeKind::Global,
        "default".to_owned(),
        "b_global".to_owned(),
        "prism_secret global from beta".to_owned(),
        Some(b1.id.clone()),
        false,
    )?;

    for stale in [false, true] {
        store.shared.fts_stale.store(stale, Ordering::Release);
        let mut q = HybridSearchQuery::new("prism_secret", &a1.id);
        q.allow_cross_thread = true;
        let hits = store.hybrid_search(&q)?;
        assert_eq!(hits.len(), 2);
        assert!(hits.iter().any(|h| h.id == na2.id));
        assert!(hits.iter().any(|h| h.id == ma_ws.id));
        assert!(
            hits.iter()
                .all(|h| h.thread_id != b1.id && h.thread_id != a_priv.id)
        );
    }
    store.shared.fts_stale.store(false, Ordering::Release);
    Ok(())
}

#[test]
fn hybrid_search_recognizes_folded_branch_ancestors() -> BistreResult<()> {
    let (_dir, store) = open_temp_store("hybrid_fold.db")?;
    let t = store.create_thread(Some("ws-fold".into()), "Fold", ThreadMode::Act, None, None)?;
    let pin = store.append_node(t.id.clone(), None, NodeRole::User, "pin-0".to_owned(), None)?;
    let hidden = store.append_node(
        t.id.clone(),
        Some(pin.id.clone()),
        NodeRole::Assistant,
        "opal_folded_marker inside fold".to_owned(),
        None,
    )?;
    let pin_id = NodeId::parse(&pin.id)?;
    let hidden_id = NodeId::parse(&hidden.id)?;
    let fold = DagNode::new(
        t.id.clone(),
        vec![pin_id, hidden_id],
        NodePayload::BranchFold {
            summary: "[Folded 1 nodes]".to_owned(),
            folded_branch_head: hidden_id,
            folded_count: 1,
        },
        100,
    )?;
    let fold_head = store.persist_branch_fold(&hidden_id, &fold, &[], &[])?;
    let tail = store.append_node(
        t.id.clone(),
        Some(fold_head.to_hex().as_str().to_owned()),
        NodeRole::User,
        "after fold".to_owned(),
        None,
    )?;

    let mut q = HybridSearchQuery::new("opal_folded_marker", &t.id);
    q.include_memories = false;
    q.active_head_override = Some(&tail.id);
    let hits = store.hybrid_search(&q)?;
    assert_eq!(hits.len(), 1);
    assert_eq!(
        hits.first().map(|h| h.id.as_str()),
        Some(hidden.id.as_str())
    );
    assert_eq!(
        hits.first().map(|h| h.branch_relation),
        Some(DagBranchRelation::ActiveBranchAncestor)
    );
    Ok(())
}

#[test]
fn hybrid_search_skips_ancestry_without_active_hits() -> BistreResult<()> {
    let (_dir, store) = open_temp_store("hybrid_lazy_ancestry.db")?;
    let t1 = store.create_thread(Some("ws-lazy".into()), "T1", ThreadMode::Act, None, None)?;
    let t2 = store.create_thread(Some("ws-lazy".into()), "T2", ThreadMode::Act, None, None)?;
    store.append_node(
        t1.id.clone(),
        None,
        NodeRole::User,
        "alpha_only_in_active".to_owned(),
        None,
    )?;
    store.append_node(
        t2.id.clone(),
        None,
        NodeRole::User,
        "beta_only_in_other".to_owned(),
        None,
    )?;
    store.upsert_memory_entry(
        None,
        MemoryScopeKind::Thread,
        t1.id.clone(),
        "mem_only_key".to_owned(),
        "gamma_memory_only".to_owned(),
        Some(t1.id.clone()),
        false,
    )?;

    // Case 1: include_nodes = false must not run any ancestry CTE or full-thread walk.
    let mut mem_only = HybridSearchQuery::new("gamma_memory_only", &t1.id);
    mem_only.include_nodes = false;
    let (mem_hits, mem_qs) =
        crate::query_util::capture_sql_queries(|| store.hybrid_search(&mem_only));
    assert_eq!(mem_hits?.len(), 1);
    assert!(
        mem_qs
            .iter()
            .all(|q| !q.contains("active_branch") && !q.contains("dag_edges")),
        "include_nodes=false must skip ancestry: {mem_qs:?}"
    );

    // Case 2: cross-thread hits with zero active-thread hits must skip ancestry.
    let mut cross_only = HybridSearchQuery::new("beta_only_in_other", &t1.id);
    cross_only.allow_cross_thread = true;
    cross_only.include_memories = false;
    let (cross_hits, cross_qs) =
        crate::query_util::capture_sql_queries(|| store.hybrid_search(&cross_only));
    assert_eq!(cross_hits?.len(), 1);
    assert!(
        cross_qs
            .iter()
            .all(|q| !q.contains("active_branch") && !q.contains("dag_edges")),
        "zero active-thread hits must skip ancestry: {cross_qs:?}"
    );

    // Case 3: active-thread hit uses targeted CTE and never scans all thread nodes/edges.
    let mut active_q = HybridSearchQuery::new("alpha_only_in_active", &t1.id);
    active_q.include_memories = false;
    let (active_hits, active_qs) =
        crate::query_util::capture_sql_queries(|| store.hybrid_search(&active_q));
    assert_eq!(active_hits?.len(), 1);
    assert!(
        active_qs.iter().any(|q| q.contains("active_branch")),
        "active-thread hit should run targeted ancestry CTE: {active_qs:?}"
    );
    assert!(
        active_qs
            .iter()
            .all(|q| *q != crate::thread_queries::WALK_UNFOLDED_NODES_SQL),
        "hybrid_search must not call walk_unfolded_branch_on: {active_qs:?}"
    );
    Ok(())
}
