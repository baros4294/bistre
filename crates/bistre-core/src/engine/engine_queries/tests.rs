//! Non-mocked unit and integration tests for `engine_queries`.

use std::sync::Arc;
use std::sync::atomic::Ordering;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, NodeRecord, NodeRole, SearchNodesFilter, ThreadMode,
};
use bistre_storage::StorageHandle;

use super::boot::{RECLAIM_CALL_COUNT_FOR_TEST, run_background_integrity_with_reclaim};
use super::{
    TreeOutlineNode, find_assistant, load_thread_context, validate_outline_projection,
    validate_window_projection,
};
use crate::InProcessEngine;

fn open_test_engine() -> BistreResult<(tempfile::TempDir, Arc<InProcessEngine>)> {
    let dir = tempfile::tempdir().map_err(|_| BistreError::new(DiagnosticKey::StorageIoError))?;
    let engine = InProcessEngine::open(dir.path(), None)?;
    Ok((dir, engine))
}

#[test]
fn background_integrity_reclaims_memory_on_success_error() -> BistreResult<()> {
    let dir = tempfile::tempdir().map_err(|_| BistreError::new(DiagnosticKey::StorageIoError))?;
    let db_path = dir.path().join("reclaim_check.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        let before_ok = RECLAIM_CALL_COUNT_FOR_TEST.load(Ordering::SeqCst);
        let outcome = run_background_integrity_with_reclaim(&storage)?;
        assert_eq!(
            outcome,
            bistre_storage::BackgroundIntegrityOutcome::Verified
        );
        assert!(RECLAIM_CALL_COUNT_FOR_TEST.load(Ordering::SeqCst) > before_ok);
        storage.shutdown()?;
    }

    // Inject a latent foreign-key violation while keeping the clean-shutdown sentinel
    // synchronized so reopening succeeds and background integrity hits the error path on all OSes.
    bistre_storage::durability::inject_orphan_node_for_test(&db_path)?;
    let corrupt_storage = StorageHandle::open(&db_path)?;
    assert!(corrupt_storage.boot_integrity_skipped());
    let before_err = RECLAIM_CALL_COUNT_FOR_TEST.load(Ordering::SeqCst);
    let err_outcome = run_background_integrity_with_reclaim(&corrupt_storage);
    assert!(err_outcome.is_err());
    assert!(RECLAIM_CALL_COUNT_FOR_TEST.load(Ordering::SeqCst) > before_err);

    corrupt_storage.shutdown()?;
    Ok(())
}

#[tokio::test]
async fn empty_db_queries_return_clean_empty_results() -> BistreResult<()> {
    let (_dir, engine) = open_test_engine()?;
    let snap = engine.boot_snapshot(20).await?;
    assert_eq!(snap.threads.len(), 0);
    assert_eq!(snap.active_nodes.len(), 0);
    assert_eq!(engine.list_unread_done_summary().await?.len(), 0);
    assert!(
        engine
            .get_checkpoint_blob("cp-nonexistent".to_owned())
            .await?
            .is_none()
    );
    assert_eq!(
        engine
            .list_checkpoints_metadata("thread-missing".to_owned(), 10)
            .await?
            .len(),
        0
    );
    assert_eq!(
        engine
            .search_nodes_filtered("hello".to_owned(), None, 10, SearchNodesFilter::default())
            .await?
            .len(),
        0
    );
    engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn query_methods_reject_empty_malformed_ids() -> BistreResult<()> {
    let (_dir, engine) = open_test_engine()?;
    let oversize = "a".repeat(300);
    for bad_id in ["", "   ", " id ", "bad\0id", "line\nbreak", &oversize] {
        let s = bad_id.to_owned();
        assert_eq!(
            engine
                .list_checkpoints_metadata(s.clone(), 5)
                .await
                .err()
                .map(|e| e.key),
            Some(DiagnosticKey::InvalidInput)
        );
        assert_eq!(
            engine
                .get_checkpoint_blob(s.clone())
                .await
                .err()
                .map(|e| e.key),
            Some(DiagnosticKey::InvalidInput)
        );
        assert_eq!(
            engine
                .list_thread_summary(s.clone())
                .await
                .err()
                .map(|e| e.key),
            Some(DiagnosticKey::InvalidInput)
        );
        assert_eq!(
            engine
                .list_pinned_nodes(s.clone())
                .await
                .err()
                .map(|e| e.key),
            Some(DiagnosticKey::InvalidInput)
        );
        assert_eq!(
            engine
                .list_tree_outline(s.clone())
                .await
                .err()
                .map(|e| e.key),
            Some(DiagnosticKey::InvalidInput)
        );
        assert_eq!(
            engine
                .get_background_task_output(s.clone())
                .await
                .err()
                .map(|e| e.key),
            Some(DiagnosticKey::InvalidInput)
        );
    }
    engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn missing_conversation_anchor_fail_closed() -> BistreResult<()> {
    let (_dir, engine) = open_test_engine()?;
    assert_eq!(
        load_thread_context(&engine.storage, "missing-thread")
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::StorageNotFound)
    );
    assert_eq!(
        load_thread_context(&engine.storage, "")
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );
    assert!(find_assistant(&engine.storage, "")?.is_none());
    assert_eq!(
        find_assistant(&engine.storage, "bad\0id")
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );
    assert_eq!(
        engine
            .list_nodes_window_around("missing-thread".to_owned(), "missing-node".to_owned(), 2, 2)
            .await
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::StorageNotFound)
    );
    assert_eq!(
        engine
            .list_nodes_window_around("t1".to_owned(), String::new(), 2, 2)
            .await
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );
    engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn boundary_limits_malformed_filters_are_enforced() -> BistreResult<()> {
    let (_dir, engine) = open_test_engine()?;
    let zero_window = engine.boot_snapshot(0).await?;
    assert_eq!(zero_window.active_nodes.len(), 0);
    assert_eq!(
        engine
            .list_checkpoints_metadata("t1".to_owned(), 0)
            .await?
            .len(),
        0
    );
    assert_eq!(
        engine
            .search_nodes_filtered("query".to_owned(), None, 0, SearchNodesFilter::default())
            .await?
            .len(),
        0
    );

    let inverted_range = SearchNodesFilter {
        created_after_ms: Some(2_000),
        created_before_ms: Some(1_000),
        ..SearchNodesFilter::default()
    };
    assert_eq!(
        engine
            .search_nodes_filtered("q".to_owned(), None, 10, inverted_range)
            .await
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );

    let bad_workspace = SearchNodesFilter {
        workspace_id: Some("   ".to_owned()),
        ..SearchNodesFilter::default()
    };
    assert_eq!(
        engine
            .search_nodes_filtered("q".to_owned(), None, 10, bad_workspace)
            .await
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );

    assert_eq!(
        engine
            .search_nodes_filtered(
                "q".to_owned(),
                Some(String::new()),
                10,
                SearchNodesFilter::default(),
            )
            .await
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );
    assert_eq!(
        engine
            .export_wallet_ledger(-1, "json".to_owned())
            .await
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );
    assert_eq!(
        engine
            .export_wallet_ledger(0, "   ".to_owned())
            .await
            .err()
            .map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );
    engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn window_outline_projections_succeed_real_branch_enforce() -> BistreResult<()> {
    let (_dir, engine) = open_test_engine()?;
    let thread = engine
        .storage
        .create_thread(None, "Test", ThreadMode::Act, None, None)?;
    let n1 = engine.storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "first".to_owned(),
        None,
    )?;
    let n2 = engine.storage.append_node(
        thread.id.clone(),
        Some(n1.id),
        NodeRole::Assistant,
        "second".to_owned(),
        None,
    )?;
    let n3 = engine.storage.append_node(
        thread.id.clone(),
        Some(n2.id.clone()),
        NodeRole::User,
        "third".to_owned(),
        None,
    )?;

    let exact_zero = engine
        .list_nodes_window_around(thread.id.clone(), n2.id.clone(), 0, 0)
        .await?;
    assert_eq!(exact_zero.len(), 1);
    assert_eq!(
        exact_zero.first().map(|n| n.id.as_str()),
        Some(n2.id.as_str())
    );

    let full = engine
        .list_nodes_window_around(thread.id.clone(), n2.id.clone(), u32::MAX, u32::MAX)
        .await?;
    assert_eq!(full.len(), 3);
    assert_eq!(full.get(2).map(|n| n.id.as_str()), Some(n3.id.as_str()));

    let outline = engine.list_tree_outline(thread.id.clone()).await?;
    assert_eq!(outline.len(), 3);

    // Direct invariant checks reject cross-thread leakage, missing anchor, and self-parent cycles.
    let foreign_node = NodeRecord {
        id: "n-foreign".to_owned(),
        thread_id: "other-thread".to_owned(),
        parent_id: None,
        role: NodeRole::User,
        content: String::new(),
        provider_meta_json: Some("{}".to_owned()),
        created_at_ms: 1,
    };
    assert!(validate_window_projection(&thread.id, &n2.id, &[foreign_node]).is_err());
    assert!(validate_window_projection(&thread.id, "missing-anchor", &exact_zero).is_err());
    let cycle_outline = vec![TreeOutlineNode {
        id: "n-loop".to_owned(),
        parent_id: Some("n-loop".to_owned()),
        role: NodeRole::User,
        preview: String::new(),
        created_at_ms: 1,
    }];
    assert!(validate_outline_projection(&cycle_outline).is_err());

    engine.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn reclaim_idle_memory_clears_raw_exchange_log() -> BistreResult<()> {
    let _cap = crate::raw_exchange::lock_capture_for_test(true);
    let (_dir, engine) = open_test_engine()?;
    crate::raw_exchange::record_request_if_allowed(
        "req_idle_reclaim",
        "https://api.example.invalid/v1/responses",
        &serde_json::json!({ "model": "test-chat-model" }),
        false,
    );
    assert!(crate::raw_exchange::get("req_idle_reclaim").is_some());
    assert!(crate::raw_exchange::retained_capacity_for_test() > 0);

    engine.reclaim_idle_memory().await?;
    assert_eq!(crate::raw_exchange::get("req_idle_reclaim"), None);
    assert_eq!(crate::raw_exchange::retained_capacity_for_test(), 0);

    engine.shutdown().await?;
    Ok(())
}
