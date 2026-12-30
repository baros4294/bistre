//! Executable DAG mutation proof tests for fold-aware single-node deletion,
//! nested `folded_count` recomputation, empty-span splicing, and direct fold deletion.

use bistre_protocol::dag::fold::{FoldBudget, default_dag_node_tokens, plan_branch_fold};
use bistre_protocol::dag::{project_folded_context, unfold_branch};
use bistre_protocol::{DagNode, InMemoryDag, NodeId, NodeKind, NodePayload, NodeRole, ThreadMode};
use bistre_storage::StorageHandle;
use rusqlite::Connection;
use tempfile::tempdir;

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn msg_payload(role: NodeRole, text: &str) -> NodePayload {
    NodePayload::Message {
        role,
        content: text.to_owned(),
        provider_meta_json: None,
        sub_run_id: None,
        legacy_node_id: None,
    }
}

fn unfolded_texts(
    dag: &InMemoryDag,
    thread_id: &str,
) -> Result<Vec<String>, Box<dyn std::error::Error>> {
    let head = dag
        .get_ref(thread_id, "main")
        .ok_or("missing main ref")?
        .head_node_id;
    let unfolded = unfold_branch(dag, &head)?;
    Ok(unfolded
        .into_iter()
        .filter_map(|n| match n.payload.as_ref() {
            NodePayload::Message { content, .. } => Some(content.clone()),
            _ => None,
        })
        .collect())
}

fn assert_all_messages_single_parent(storage: &StorageHandle, thread_id: &str) -> TestResult {
    for node in storage.list_dag_nodes(thread_id, Some(NodeKind::Message))? {
        assert!(
            node.parents.len() <= 1,
            "message node {} has {} parents",
            node.id,
            node.parents.len()
        );
    }
    Ok(())
}

#[test]
fn delete_inside_simple_root_fold_updates_count_and_nested_plan() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("simple_root_fold.sqlite"))?;
    let t = storage.create_thread(None, "SimpleRootFold", ThreadMode::Act, None, None)?;
    let m1 = storage.append_node(t.id.clone(), None, NodeRole::User, "m1".into(), None)?;
    let m2 = storage.append_node(
        t.id.clone(),
        Some(m1.id.clone()),
        NodeRole::Assistant,
        "m2".into(),
        None,
    )?;
    let m3 = storage.append_node(
        t.id.clone(),
        Some(m2.id.clone()),
        NodeRole::User,
        "m3".into(),
        None,
    )?;
    let m3_id = NodeId::parse(&m3.id)?;

    let fold = DagNode::new(
        t.id.clone(),
        vec![m3_id],
        NodePayload::BranchFold {
            summary: "[Folded 3 nodes]".into(),
            folded_branch_head: m3_id,
            folded_count: 3,
        },
        100,
    )?;
    let tail1 = DagNode::new(
        t.id.clone(),
        vec![fold.id],
        msg_payload(NodeRole::Assistant, "tail1"),
        110,
    )?;
    let head = storage.persist_branch_fold(&m3_id, &fold, &[tail1], &[])?;
    let _tail2 = storage.append_node(
        t.id.clone(),
        Some(head.to_string()),
        NodeRole::User,
        "tail2".into(),
        None,
    )?;

    // Delete middle node inside folded span.
    storage.delete_node(t.id.clone(), m2.id)?;
    let dag = storage.load_thread_dag(&t.id)?;
    assert_all_messages_single_parent(&storage, &t.id)?;
    assert_eq!(
        unfolded_texts(&dag, &t.id)?,
        vec!["m1", "m3", "tail1", "tail2"]
    );

    let folds = storage.list_dag_nodes(&t.id, Some(NodeKind::BranchFold))?;
    assert_eq!(folds.len(), 1);
    let fold_node = folds.first().ok_or("missing fold")?;
    let (rewritten_head, rewritten_count) = match fold_node.payload.as_ref() {
        NodePayload::BranchFold {
            folded_branch_head,
            folded_count,
            ..
        } => (*folded_branch_head, *folded_count),
        other => return Err(format!("expected BranchFold, got {other:?}").into()),
    };
    assert_eq!(rewritten_count, 2);

    // Subsequent nested fold planning must observe exact cumulative count: 2 + 1 = 3.
    let main_head = dag
        .get_ref(&t.id, "main")
        .ok_or("missing main")?
        .head_node_id;
    let active = project_folded_context(&dag, &main_head)?;
    let plan = plan_branch_fold(
        &active,
        &FoldBudget::with_recent(1, 1, 1),
        None,
        default_dag_node_tokens,
    )
    .ok_or("expected nested fold plan")?;
    assert_eq!(plan.folded_count, 3);

    // Delete folded_branch_head itself; span shrinks from 2 to 1 and head moves to m1.
    storage.delete_node(t.id.clone(), rewritten_head.to_string())?;
    let dag2 = storage.load_thread_dag(&t.id)?;
    assert_all_messages_single_parent(&storage, &t.id)?;
    assert_eq!(unfolded_texts(&dag2, &t.id)?, vec!["m1", "tail1", "tail2"]);
    let folds2 = storage.list_dag_nodes(&t.id, Some(NodeKind::BranchFold))?;
    assert_eq!(folds2.len(), 1);
    let remaining_fold = folds2.first().ok_or("missing remaining fold")?;
    match remaining_fold.payload.as_ref() {
        NodePayload::BranchFold {
            folded_branch_head,
            folded_count,
            ..
        } => {
            assert_eq!(*folded_count, 1);
            assert_eq!(folded_branch_head.to_string(), m1.id);
        }
        other => return Err(format!("expected BranchFold, got {other:?}").into()),
    }
    Ok(())
}

#[test]
fn delete_inside_pinned_fold_updates_count_and_preserves_ancestor() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("pinned_fold.sqlite"))?;
    let t = storage.create_thread(None, "PinnedFold", ThreadMode::Act, None, None)?;
    let p1 = storage.append_node(t.id.clone(), None, NodeRole::User, "p1".into(), None)?;
    let m1 = storage.append_node(
        t.id.clone(),
        Some(p1.id.clone()),
        NodeRole::Assistant,
        "m1".into(),
        None,
    )?;
    let m2 = storage.append_node(
        t.id.clone(),
        Some(m1.id.clone()),
        NodeRole::User,
        "m2".into(),
        None,
    )?;
    let p1_id = NodeId::parse(&p1.id)?;
    let m2_id = NodeId::parse(&m2.id)?;

    let fold = DagNode::new(
        t.id.clone(),
        vec![p1_id, m2_id],
        NodePayload::BranchFold {
            summary: "[Pinned fold 2]".into(),
            folded_branch_head: m2_id,
            folded_count: 2,
        },
        100,
    )?;
    storage.persist_branch_fold(&m2_id, &fold, &[], &[])?;
    let _tail = storage.append_node(
        t.id.clone(),
        Some(fold.id.to_string()),
        NodeRole::Assistant,
        "tail".into(),
        None,
    )?;

    storage.delete_node(t.id.clone(), m1.id)?;
    let dag = storage.load_thread_dag(&t.id)?;
    assert_all_messages_single_parent(&storage, &t.id)?;
    assert_eq!(unfolded_texts(&dag, &t.id)?, vec!["p1", "m2", "tail"]);

    let folds = storage.list_dag_nodes(&t.id, Some(NodeKind::BranchFold))?;
    assert_eq!(folds.len(), 1);
    let fold_node = folds.first().ok_or("missing pinned fold")?;
    assert_eq!(fold_node.parents.len(), 2);
    assert_eq!(fold_node.parents.first(), Some(&p1_id));
    match fold_node.payload.as_ref() {
        NodePayload::BranchFold {
            folded_branch_head,
            folded_count,
            ..
        } => {
            assert_eq!(*folded_count, 1);
            assert_eq!(fold_node.parents.get(1), Some(folded_branch_head));
        }
        other => return Err(format!("expected BranchFold, got {other:?}").into()),
    }
    Ok(())
}

#[test]
fn delete_inside_nested_fold_updates_inner_and_outer_counts() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("nested_fold_del.sqlite"))?;
    let t = storage.create_thread(None, "NestedFoldDel", ThreadMode::Act, None, None)?;
    let p1 = storage.append_node(t.id.clone(), None, NodeRole::User, "p1".into(), None)?;
    let m1 = storage.append_node(
        t.id.clone(),
        Some(p1.id.clone()),
        NodeRole::Assistant,
        "m1".into(),
        None,
    )?;
    let m2 = storage.append_node(
        t.id.clone(),
        Some(m1.id.clone()),
        NodeRole::User,
        "m2".into(),
        None,
    )?;
    let p1_id = NodeId::parse(&p1.id)?;
    let m2_id = NodeId::parse(&m2.id)?;

    let inner_fold = DagNode::new(
        t.id.clone(),
        vec![p1_id, m2_id],
        NodePayload::BranchFold {
            summary: "[Inner fold]".into(),
            folded_branch_head: m2_id,
            folded_count: 2,
        },
        100,
    )?;
    storage.persist_branch_fold(&m2_id, &inner_fold, &[], &[])?;
    let m3 = storage.append_node(
        t.id.clone(),
        Some(inner_fold.id.to_string()),
        NodeRole::Assistant,
        "m3".into(),
        None,
    )?;
    let m3_id = NodeId::parse(&m3.id)?;

    let outer_fold = DagNode::new(
        t.id.clone(),
        vec![p1_id, m3_id],
        NodePayload::BranchFold {
            summary: "[Outer fold]".into(),
            folded_branch_head: m3_id,
            folded_count: 3,
        },
        200,
    )?;
    storage.persist_branch_fold(&m3_id, &outer_fold, &[], &[])?;
    let tail1 = storage.append_node(
        t.id.clone(),
        Some(outer_fold.id.to_string()),
        NodeRole::User,
        "tail1".into(),
        None,
    )?;
    let _tail2 = storage.append_node(
        t.id.clone(),
        Some(tail1.id),
        NodeRole::Assistant,
        "tail2".into(),
        None,
    )?;

    storage.delete_node(t.id.clone(), m1.id)?;
    let dag = storage.load_thread_dag(&t.id)?;
    assert_all_messages_single_parent(&storage, &t.id)?;
    assert_eq!(
        unfolded_texts(&dag, &t.id)?,
        vec!["p1", "m2", "m3", "tail1", "tail2"]
    );

    let folds = storage.list_dag_nodes(&t.id, Some(NodeKind::BranchFold))?;
    assert_eq!(folds.len(), 2);
    let mut counts: Vec<(&str, u32)> = folds
        .iter()
        .filter_map(|n| match n.payload.as_ref() {
            NodePayload::BranchFold {
                summary,
                folded_count,
                ..
            } => Some((summary.as_str(), *folded_count)),
            _ => None,
        })
        .collect();
    counts.sort_by_key(|(s, _)| *s);
    assert_eq!(counts, vec![("[Inner fold]", 1), ("[Outer fold]", 2)]);

    let main_head = dag
        .get_ref(&t.id, "main")
        .ok_or("missing main")?
        .head_node_id;
    let active = project_folded_context(&dag, &main_head)?;
    let plan = plan_branch_fold(
        &active,
        &FoldBudget::with_recent(1, 1, 1),
        Some(&p1_id),
        default_dag_node_tokens,
    )
    .ok_or("expected third-level fold plan")?;
    assert_eq!(plan.folded_count, 3);
    Ok(())
}

#[test]
fn delete_emptying_nested_and_pinned_folds_splices_cleanly() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("empty_fold_span.sqlite"))?;
    let t = storage.create_thread(None, "EmptyFoldSpan", ThreadMode::Act, None, None)?;
    let p1 = storage.append_node(t.id.clone(), None, NodeRole::User, "p1".into(), None)?;
    let m1 = storage.append_node(
        t.id.clone(),
        Some(p1.id.clone()),
        NodeRole::Assistant,
        "m1".into(),
        None,
    )?;
    let p1_id = NodeId::parse(&p1.id)?;
    let m1_id = NodeId::parse(&m1.id)?;

    let inner_fold = DagNode::new(
        t.id.clone(),
        vec![p1_id, m1_id],
        NodePayload::BranchFold {
            summary: "[Inner 1]".into(),
            folded_branch_head: m1_id,
            folded_count: 1,
        },
        100,
    )?;
    storage.persist_branch_fold(&m1_id, &inner_fold, &[], &[])?;
    let m2 = storage.append_node(
        t.id.clone(),
        Some(inner_fold.id.to_string()),
        NodeRole::User,
        "m2".into(),
        None,
    )?;
    let m2_id = NodeId::parse(&m2.id)?;

    let outer_fold = DagNode::new(
        t.id.clone(),
        vec![p1_id, m2_id],
        NodePayload::BranchFold {
            summary: "[Outer 2]".into(),
            folded_branch_head: m2_id,
            folded_count: 2,
        },
        200,
    )?;
    storage.persist_branch_fold(&m2_id, &outer_fold, &[], &[])?;
    let _tail = storage.append_node(
        t.id.clone(),
        Some(outer_fold.id.to_string()),
        NodeRole::Assistant,
        "tail".into(),
        None,
    )?;

    // Deleting m1 empties inner_fold and shrinks outer_fold to 1 (covering m2').
    storage.delete_node(t.id.clone(), m1.id)?;
    let dag1 = storage.load_thread_dag(&t.id)?;
    assert_all_messages_single_parent(&storage, &t.id)?;
    assert_eq!(unfolded_texts(&dag1, &t.id)?, vec!["p1", "m2", "tail"]);
    let folds1 = storage.list_dag_nodes(&t.id, Some(NodeKind::BranchFold))?;
    assert_eq!(folds1.len(), 1);
    let surviving_outer = folds1.first().ok_or("missing outer fold")?;
    let m2_rewritten_id = match surviving_outer.payload.as_ref() {
        NodePayload::BranchFold {
            folded_branch_head,
            folded_count,
            ..
        } => {
            assert_eq!(*folded_count, 1);
            *folded_branch_head
        }
        other => return Err(format!("expected BranchFold, got {other:?}").into()),
    };

    // Deleting m2' empties outer_fold too; tail splices cleanly to p1.
    storage.delete_node(t.id.clone(), m2_rewritten_id.to_string())?;
    let dag2 = storage.load_thread_dag(&t.id)?;
    assert_all_messages_single_parent(&storage, &t.id)?;
    assert_eq!(unfolded_texts(&dag2, &t.id)?, vec!["p1", "tail"]);
    assert_eq!(
        storage
            .list_dag_nodes(&t.id, Some(NodeKind::BranchFold))?
            .len(),
        0
    );
    Ok(())
}

#[test]
fn delete_non_root_branch_fold_preserves_single_parent_messages() -> TestResult {
    let dir = tempdir()?;
    let db = dir.path().join("del_non_root_fold.sqlite");
    let storage = StorageHandle::open(&db)?;
    let t = storage.create_thread(None, "DelNonRootFold", ThreadMode::Act, None, None)?;
    let p1 = storage.append_node(t.id.clone(), None, NodeRole::User, "p1".into(), None)?;
    let m1 = storage.append_node(
        t.id.clone(),
        Some(p1.id.clone()),
        NodeRole::Assistant,
        "m1".into(),
        None,
    )?;
    let m2 = storage.append_node(t.id.clone(), Some(m1.id), NodeRole::User, "m2".into(), None)?;
    let p1_id = NodeId::parse(&p1.id)?;
    let m2_id = NodeId::parse(&m2.id)?;

    let fold = DagNode::new(
        t.id.clone(),
        vec![p1_id, m2_id],
        NodePayload::BranchFold {
            summary: "[Pinned fold]".into(),
            folded_branch_head: m2_id,
            folded_count: 2,
        },
        100,
    )?;
    storage.persist_branch_fold(&m2_id, &fold, &[], &[])?;
    let tail1 = storage.append_node(
        t.id.clone(),
        Some(fold.id.to_string()),
        NodeRole::Assistant,
        "tail1".into(),
        None,
    )?;
    let _tail2 = storage.append_node(
        t.id.clone(),
        Some(tail1.id),
        NodeRole::User,
        "tail2".into(),
        None,
    )?;

    storage.delete_node(t.id.clone(), fold.id.to_string())?;
    let dag = storage.load_thread_dag(&t.id)?;
    assert_all_messages_single_parent(&storage, &t.id)?;
    assert_eq!(
        storage
            .list_dag_nodes(&t.id, Some(NodeKind::BranchFold))?
            .len(),
        0
    );
    assert_eq!(unfolded_texts(&dag, &t.id)?, vec!["p1", "tail1", "tail2"]);

    // Verify in SQLite that no Message node has > 1 dag_edges row or links to m2.
    let conn = Connection::open(&db)?;
    let multi_parent_msgs: i64 = conn.query_row(
        "SELECT COUNT(*) FROM (
            SELECT e.child_id FROM dag_edges e
            JOIN nodes n ON n.thread_id = e.thread_id AND n.id = e.child_id
            WHERE e.thread_id = ?1 AND n.kind = 'message'
            GROUP BY e.child_id HAVING COUNT(*) > 1
        )",
        [&t.id],
        |r| r.get(0),
    )?;
    assert_eq!(multi_parent_msgs, 0);
    let m2_children: i64 = conn.query_row(
        "SELECT COUNT(*) FROM dag_edges WHERE thread_id = ?1 AND parent_id = ?2",
        rusqlite::params![&t.id, &m2.id],
        |r| r.get(0),
    )?;
    assert_eq!(m2_children, 0);

    // Thread remains traversable and foldable.
    let main_head = dag
        .get_ref(&t.id, "main")
        .ok_or("missing main")?
        .head_node_id;
    let active = project_folded_context(&dag, &main_head)?;
    let plan = plan_branch_fold(
        &active,
        &FoldBudget::with_recent(1, 1, 1),
        None,
        default_dag_node_tokens,
    )
    .ok_or("expected foldable branch after deleting non-root fold")?;
    assert_eq!(plan.folded_count, 2);
    Ok(())
}

#[test]
fn delete_root_branch_fold_preserves_single_parent_messages() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("del_root_fold.sqlite"))?;
    let t = storage.create_thread(None, "DelRootFold", ThreadMode::Act, None, None)?;
    let m1 = storage.append_node(t.id.clone(), None, NodeRole::User, "m1".into(), None)?;
    let m2 = storage.append_node(
        t.id.clone(),
        Some(m1.id),
        NodeRole::Assistant,
        "m2".into(),
        None,
    )?;
    let m2_id = NodeId::parse(&m2.id)?;

    let fold = DagNode::new(
        t.id.clone(),
        vec![m2_id],
        NodePayload::BranchFold {
            summary: "[Root fold]".into(),
            folded_branch_head: m2_id,
            folded_count: 2,
        },
        100,
    )?;
    storage.persist_branch_fold(&m2_id, &fold, &[], &[])?;
    let tail1 = storage.append_node(
        t.id.clone(),
        Some(fold.id.to_string()),
        NodeRole::User,
        "tail1".into(),
        None,
    )?;
    let _tail2 = storage.append_node(
        t.id.clone(),
        Some(tail1.id),
        NodeRole::Assistant,
        "tail2".into(),
        None,
    )?;

    storage.delete_node(t.id.clone(), fold.id.to_string())?;
    let dag = storage.load_thread_dag(&t.id)?;
    assert_all_messages_single_parent(&storage, &t.id)?;
    assert_eq!(
        storage
            .list_dag_nodes(&t.id, Some(NodeKind::BranchFold))?
            .len(),
        0
    );
    assert_eq!(
        unfolded_texts(&dag, &t.id)?,
        vec!["m1", "m2", "tail1", "tail2"]
    );

    let main_head = dag
        .get_ref(&t.id, "main")
        .ok_or("missing main")?
        .head_node_id;
    let active = project_folded_context(&dag, &main_head)?;
    assert_eq!(active.len(), 4);
    Ok(())
}

#[test]
fn persist_branch_fold_rejects_malformed_tail_fold_and_count_mismatch() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("fold_fail_closed.sqlite"))?;
    let t = storage.create_thread(None, "FoldFailClosed", ThreadMode::Act, None, None)?;
    let m1 = storage.append_node(t.id.clone(), None, NodeRole::User, "m1".into(), None)?;
    let m2 = storage.append_node(
        t.id.clone(),
        Some(m1.id.clone()),
        NodeRole::Assistant,
        "m2".into(),
        None,
    )?;
    let m3 = storage.append_node(
        t.id.clone(),
        Some(m2.id.clone()),
        NodeRole::User,
        "m3".into(),
        None,
    )?;
    let m1_id = NodeId::parse(&m1.id)?;
    let m2_id = NodeId::parse(&m2.id)?;
    let m3_id = NodeId::parse(&m3.id)?;

    // Malformed single-parent BranchFold in tail pointing to outer fold instead of folded_branch_head.
    let outer_fold = DagNode::new(
        t.id.clone(),
        vec![m1_id],
        NodePayload::BranchFold {
            summary: "[Outer 1]".into(),
            folded_branch_head: m1_id,
            folded_count: 1,
        },
        100,
    )?;
    let bad_tail_fold = DagNode::new(
        t.id.clone(),
        vec![outer_fold.id],
        NodePayload::BranchFold {
            summary: "[Corrupt tail fold]".into(),
            folded_branch_head: m2_id,
            folded_count: 1,
        },
        101,
    )?;
    let err_invalid = storage
        .persist_branch_fold(&m3_id, &outer_fold, &[bad_tail_fold], &[])
        .err()
        .ok_or("must reject malformed BranchFold in tail")?;
    assert_eq!(
        err_invalid.key,
        bistre_protocol::DiagnosticKey::InvalidInput
    );
    assert_eq!(
        err_invalid.detail_code.as_deref(),
        Some("dag_invalid_branch_fold")
    );
    assert_eq!(
        storage
            .get_thread(&t.id)?
            .and_then(|th| th.active_head_node_id)
            .as_deref(),
        Some(m3.id.as_str())
    );

    // Mismatched folded_count must also fail closed and roll back.
    let bad_count_fold = DagNode::new(
        t.id.clone(),
        vec![m2_id],
        NodePayload::BranchFold {
            summary: "[Wrong count]".into(),
            folded_branch_head: m2_id,
            folded_count: 9,
        },
        102,
    )?;
    let err_count = storage
        .persist_branch_fold(&m3_id, &bad_count_fold, &[], &[])
        .err()
        .ok_or("must reject mismatched folded_count")?;
    assert_eq!(err_count.key, bistre_protocol::DiagnosticKey::InvalidInput);
    assert_eq!(
        err_count.detail_code.as_deref(),
        Some("dag_folded_count_mismatch")
    );
    assert_eq!(
        storage
            .get_thread(&t.id)?
            .and_then(|th| th.active_head_node_id)
            .as_deref(),
        Some(m3.id.as_str())
    );
    assert_eq!(
        storage
            .list_dag_nodes(&t.id, Some(NodeKind::BranchFold))?
            .len(),
        0
    );
    Ok(())
}
