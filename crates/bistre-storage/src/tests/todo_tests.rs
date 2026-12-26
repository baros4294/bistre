use bistre_protocol::{
    CreateTodoInput, DiagnosticKey, NodeRole, ThreadMode, TodoProofKind, TodoProofLink, TodoStatus,
    UpdateTodoPatch,
};
use tempfile::tempdir;

use crate::StorageHandle;

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn todo_crud_and_branch_rewind_resolution() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("todo_crud.sqlite"))?;
    let thread = storage.create_thread(None, "Todo Ledger Thread", ThreadMode::Act, None, None)?;

    let n1 = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "root prompt".to_owned(),
        None,
    )?;
    let n2 = storage.append_node(
        thread.id.clone(),
        Some(n1.id.clone()),
        NodeRole::Assistant,
        "branch A".to_owned(),
        None,
    )?;
    let n3 = storage.append_node(
        thread.id.clone(),
        Some(n2.id.clone()),
        NodeRole::User,
        "branch A step 2".to_owned(),
        None,
    )?;
    let n2_alt = storage.append_node(
        thread.id.clone(),
        Some(n1.id),
        NodeRole::Assistant,
        "branch B".to_owned(),
        None,
    )?;

    let global = storage.create_todo(CreateTodoInput {
        thread_id: thread.id.clone(),
        title: "Thread-wide item".into(),
        details: "Visible on every branch".into(),
        priority: 1,
        ..Default::default()
    })?;

    let anchored_a = storage.create_todo(CreateTodoInput {
        thread_id: thread.id.clone(),
        title: "Branch A task".into(),
        details: "Created at n2, completed at n3".into(),
        priority: 2,
        created_at_node_id: Some(n2.id.clone()),
        proof_links: vec![TodoProofLink {
            kind: TodoProofKind::Node,
            target: n2.id.clone(),
            label: Some("origin".into()),
        }],
        ..Default::default()
    })?;

    let completed_a = storage.update_todo(
        anchored_a.id.clone(),
        UpdateTodoPatch {
            status: Some(TodoStatus::Completed),
            completed_at_node_id: Some(Some(n3.id.clone())),
            proof_links: Some(vec![TodoProofLink {
                kind: TodoProofKind::Command,
                target: "cargo test -p bistre-storage".into(),
                label: Some("verified".into()),
            }]),
            ..Default::default()
        },
    )?;
    assert_eq!(completed_a.status, TodoStatus::Completed);
    assert_eq!(
        completed_a.completed_at_node_id.as_deref(),
        Some(n3.id.as_str())
    );
    assert_eq!(completed_a.proof_links.len(), 1);

    // At n3 (branch A tip): both todos visible, anchored_a is Completed.
    let at_n3 = storage.list_todos_for_branch(&thread.id, Some(&n3.id))?;
    assert_eq!(at_n3.len(), 2);
    assert_eq!(
        at_n3.first().map(|t| t.id.as_str()),
        Some(global.id.as_str())
    );
    assert_eq!(
        at_n3.get(1).map(|t| (t.id.as_str(), t.status)),
        Some((anchored_a.id.as_str(), TodoStatus::Completed))
    );

    // Rewound to n2: anchored_a is visible, but completion at n3 is reverted to Pending.
    let at_n2 = storage.list_todos_for_branch(&thread.id, Some(&n2.id))?;
    assert_eq!(at_n2.len(), 2);
    assert_eq!(
        at_n2
            .get(1)
            .map(|t| (t.id.as_str(), t.status, t.completed_at_node_id.as_deref())),
        Some((anchored_a.id.as_str(), TodoStatus::Pending, None))
    );

    // On sibling branch n2_alt: anchored_a (created at n2) is hidden; only global remains.
    let at_alt = storage.list_todos_for_branch(&thread.id, Some(&n2_alt.id))?;
    assert_eq!(at_alt.len(), 1);
    assert_eq!(
        at_alt.first().map(|t| t.id.as_str()),
        Some(global.id.as_str())
    );

    // Deleting a todo removes it cleanly.
    assert!(storage.delete_todo(global.id.clone())?);
    assert!(storage.get_todo(&global.id)?.is_none());
    Ok(())
}

#[test]
fn todo_rejects_cross_thread_anchor() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("todo_anchor.sqlite"))?;
    let t1 = storage.create_thread(None, "T1", ThreadMode::Act, None, None)?;
    let t2 = storage.create_thread(None, "T2", ThreadMode::Act, None, None)?;
    let n1 = storage.append_node(t1.id, None, NodeRole::User, "hello".to_owned(), None)?;

    let Err(err) = storage.create_todo(CreateTodoInput {
        thread_id: t2.id,
        title: "Invalid anchor".into(),
        created_at_node_id: Some(n1.id),
        ..Default::default()
    }) else {
        return Err("cross-thread anchor must fail".into());
    };
    assert_eq!(err.key, DiagnosticKey::StorageParentThreadMismatch);
    Ok(())
}

#[test]
fn list_todos_for_branch_short_circuits_unanchored_and_matches_branch_ids() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("todo_short.sqlite"))?;
    let thread = storage.create_thread(None, "Short", ThreadMode::Act, None, None)?;
    let n1 = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "hi".to_owned(),
        None,
    )?;
    let n2 = storage.append_node(
        thread.id.clone(),
        Some(n1.id.clone()),
        NodeRole::Assistant,
        "reply".to_owned(),
        None,
    )?;

    // Empty todo list returns empty without error even for missing head.
    assert_eq!(
        storage.list_todos_for_branch(&thread.id, Some("nonexistent"))?,
        Vec::new()
    );

    // Unanchored todos return immediately without requiring a valid head node.
    let global = storage.create_todo(CreateTodoInput {
        thread_id: thread.id.clone(),
        title: "Global".into(),
        ..Default::default()
    })?;
    let resolved = storage.list_todos_for_branch(&thread.id, Some("nonexistent"))?;
    assert_eq!(resolved.len(), 1);
    assert_eq!(
        resolved.first().map(|t| t.id.as_str()),
        Some(global.id.as_str())
    );

    // list_branch_node_ids matches list_branch node IDs.
    let branch_ids = storage.list_branch_node_ids(&thread.id, &n2.id)?;
    assert_eq!(branch_ids.len(), 2);
    assert!(branch_ids.contains(&n1.id));
    assert!(branch_ids.contains(&n2.id));
    Ok(())
}

#[test]
fn todo_mutations_scoped_by_thread() -> TestResult {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("todo_scope.sqlite"))?;
    let t_a = storage.create_thread(None, "Thread A", ThreadMode::Act, None, None)?;
    let t_b = storage.create_thread(None, "Thread B", ThreadMode::Act, None, None)?;
    let n_a = storage.append_node(t_a.id.clone(), None, NodeRole::User, "a".into(), None)?;
    let n_b = storage.append_node(t_b.id.clone(), None, NodeRole::User, "b".into(), None)?;

    let item = storage.create_todo(CreateTodoInput {
        thread_id: t_a.id.clone(),
        title: "Thread A item".into(),
        details: "original".into(),
        created_at_node_id: Some(n_a.id.clone()),
        ..Default::default()
    })?;

    let foreign_update = storage.update_todo_for_thread(
        &t_b.id,
        item.id.clone(),
        UpdateTodoPatch {
            title: Some("Mutated from B".into()),
            status: Some(TodoStatus::Completed),
            completed_at_node_id: Some(Some(n_b.id)),
            ..Default::default()
        },
    );
    assert_eq!(
        foreign_update.err().map(|e| e.key),
        Some(DiagnosticKey::StorageNotFound)
    );
    assert!(!storage.delete_todo_for_thread(&t_b.id, item.id.clone())?);
    assert!(!storage.delete_todo_for_thread(&t_b.id, "missing-id".into())?);

    let intact = storage
        .get_todo(&item.id)?
        .ok_or("thread A todo must remain intact")?;
    assert_eq!(intact.title, "Thread A item");
    assert_eq!(intact.status, TodoStatus::Pending);
    assert!(intact.completed_at_node_id.is_none());

    let updated = storage.update_todo_for_thread(
        &t_a.id,
        item.id.clone(),
        UpdateTodoPatch {
            title: Some("Updated in A".into()),
            status: Some(TodoStatus::Completed),
            completed_at_node_id: Some(Some(n_a.id)),
            ..Default::default()
        },
    )?;
    assert_eq!(updated.title, "Updated in A");
    assert_eq!(updated.status, TodoStatus::Completed);
    assert!(storage.delete_todo_for_thread(&t_a.id, item.id.clone())?);
    assert!(storage.get_todo(&item.id)?.is_none());
    Ok(())
}
