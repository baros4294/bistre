//! Unit and regression tests for `tools::todo_tools`.

use super::*;
use bistre_protocol::{NodeRole, ThreadMode, TodoItemRecord};
use serde_json::json;

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn todo_tool_crud_and_branch_resolution() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("todo_tool.sqlite"))?;
    let thread = storage.create_thread(None, "todos", ThreadMode::Act, None, None)?;
    let n1 = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "start".into(),
        None,
    )?;

    let created = execute_todo_tool(
        &storage,
        &thread.id,
        Some(&n1.id),
        &json!({"action": "create", "title": "Ship Wave 3", "priority": 2}),
    )?;
    assert!(created.ok);
    let parsed: TodoItemRecord = serde_json::from_str(&created.output_text)?;

    let done = execute_todo_tool(
        &storage,
        &thread.id,
        Some(&n1.id),
        &json!({
            "action": "complete",
            "id": parsed.id,
            "proof_links": [{"kind": "file", "target": "crates/bistre-core/src/tools/todo_tools.rs"}]
        }),
    )?;
    assert!(done.ok);
    assert!(done.output_text.contains("completed"));

    let listed = execute_todo_tool(
        &storage,
        &thread.id,
        Some(&n1.id),
        &json!({"action": "list"}),
    )?;
    assert!(listed.output_text.contains("[x] Ship Wave 3"));
    Ok(())
}

#[test]
fn todo_tool_blocks_cross_thread_mutations() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("todo_tool_iso.sqlite"))?;
    let t_a = storage.create_thread(None, "Thread A", ThreadMode::Act, None, None)?;
    let t_b = storage.create_thread(None, "Thread B", ThreadMode::Act, None, None)?;
    let n_a = storage.append_node(t_a.id.clone(), None, NodeRole::User, "a".into(), None)?;
    let n_b = storage.append_node(t_b.id.clone(), None, NodeRole::User, "b".into(), None)?;

    let created = execute_todo_tool(
        &storage,
        &t_a.id,
        Some(&n_a.id),
        &json!({"action": "create", "title": "Thread A task"}),
    )?;
    let item: TodoItemRecord = serde_json::from_str(&created.output_text)?;

    let upd = execute_todo_tool(
        &storage,
        &t_b.id,
        Some(&n_b.id),
        &json!({"action": "update", "id": item.id, "title": "Hijacked"}),
    );
    assert_eq!(
        upd.err().map(|e| e.key),
        Some(DiagnosticKey::StorageNotFound)
    );

    let comp = execute_todo_tool(
        &storage,
        &t_b.id,
        Some(&n_b.id),
        &json!({"action": "complete", "id": item.id}),
    );
    assert_eq!(
        comp.err().map(|e| e.key),
        Some(DiagnosticKey::StorageNotFound)
    );

    let del_foreign = execute_todo_tool(
        &storage,
        &t_b.id,
        Some(&n_b.id),
        &json!({"action": "delete", "id": item.id}),
    );
    let del_missing = execute_todo_tool(
        &storage,
        &t_b.id,
        Some(&n_b.id),
        &json!({"action": "delete", "id": "nonexistent-todo-id"}),
    );
    assert_eq!(
        del_foreign.err().map(|e| e.key),
        Some(DiagnosticKey::StorageNotFound)
    );
    assert_eq!(
        del_missing.err().map(|e| e.key),
        Some(DiagnosticKey::StorageNotFound)
    );

    let intact = storage
        .get_todo(&item.id)?
        .ok_or("thread A todo must remain intact")?;
    assert_eq!(intact.title, "Thread A task");
    assert_eq!(intact.status, TodoStatus::Pending);
    assert!(intact.completed_at_node_id.is_none());

    let same_upd = execute_todo_tool(
        &storage,
        &t_a.id,
        Some(&n_a.id),
        &json!({"action": "update", "id": item.id, "title": "Updated in A"}),
    )?;
    assert!(same_upd.ok);
    let same_del = execute_todo_tool(
        &storage,
        &t_a.id,
        Some(&n_a.id),
        &json!({"action": "delete", "id": item.id}),
    )?;
    assert!(same_del.ok);
    assert!(storage.get_todo(&item.id)?.is_none());
    Ok(())
}

#[test]
fn todo_tool_rejects_unknown_status_and_clears_completed_anchor_on_reopen() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("todo_status.sqlite"))?;
    let thread = storage.create_thread(None, "Status", ThreadMode::Act, None, None)?;
    let n1 = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "start".into(),
        None,
    )?;

    let bad_create = execute_todo_tool(
        &storage,
        &thread.id,
        Some(&n1.id),
        &json!({"action": "create", "title": "Bad", "status": "bogus"}),
    );
    assert_eq!(
        bad_create.err().map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );

    let created = execute_todo_tool(
        &storage,
        &thread.id,
        Some(&n1.id),
        &json!({"action": "create", "title": "Valid"}),
    )?;
    let item: TodoItemRecord = serde_json::from_str(&created.output_text)?;

    let bad_update = execute_todo_tool(
        &storage,
        &thread.id,
        Some(&n1.id),
        &json!({"action": "update", "id": item.id, "status": "not_a_status"}),
    );
    assert_eq!(
        bad_update.err().map(|e| e.key),
        Some(DiagnosticKey::InvalidInput)
    );

    let completed = execute_todo_tool(
        &storage,
        &thread.id,
        Some(&n1.id),
        &json!({"action": "complete", "id": item.id}),
    )?;
    let completed_rec: TodoItemRecord = serde_json::from_str(&completed.output_text)?;
    assert_eq!(
        completed_rec.completed_at_node_id.as_deref(),
        Some(n1.id.as_str())
    );

    let reopened = execute_todo_tool(
        &storage,
        &thread.id,
        Some(&n1.id),
        &json!({"action": "update", "id": item.id, "status": "in_progress"}),
    )?;
    let reopened_rec: TodoItemRecord = serde_json::from_str(&reopened.output_text)?;
    assert_eq!(reopened_rec.status, TodoStatus::InProgress);
    assert!(reopened_rec.completed_at_node_id.is_none());
    let stored = storage
        .get_todo(&item.id)?
        .ok_or("reopened todo must exist")?;
    assert!(stored.completed_at_node_id.is_none());
    Ok(())
}

#[test]
fn todo_tool_rejects_malformed_args_and_exposes_schema() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("todo_malformed.sqlite"))?;
    let thread = storage.create_thread(None, "Malformed", ThreadMode::Act, None, None)?;

    let bad = execute_todo_tool(
        &storage,
        &thread.id,
        None,
        &json!({"action": "create", "title": "Oops", "priority": "high"}),
    );
    assert_eq!(bad.err().map(|e| e.key), Some(DiagnosticKey::InvalidInput));

    let schema = todo_tool_schema();
    assert_eq!(schema.name.as_ref(), "todo");
    Ok(())
}

#[test]
fn todo_tool_rejects_invalid_ids_priorities_proof_links_and_silent_coercions() -> TestResult {
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("todo_strict.sqlite"))?;
    let thread = storage.create_thread(None, "Strict", ThreadMode::Act, None, None)?;
    let created = execute_todo_tool(
        &storage,
        &thread.id,
        None,
        &json!({"action": "create", "title": "Keep"}),
    )?;
    let item: TodoItemRecord = serde_json::from_str(&created.output_text)?;

    let oversized_id = "x".repeat(129);
    let invalid_calls = [
        (json!({}), "missing_action"),
        (
            json!({"action": "create", "title": "Hi", "priority": 256}),
            "invalid_todo_priority",
        ),
        (
            json!({"action": "create", "title": "Hi", "proof_links": [{"kind": "bogus", "target": "a"}]}),
            "invalid_proof_link_kind",
        ),
        (
            json!({"action": "create", "title": "Hi", "proof_links": [{"kind": "file", "target": "   "}]}),
            "invalid_proof_link_target",
        ),
        (
            json!({"action": "delete", "id": "bad\nid"}),
            "invalid_todo_id",
        ),
        (
            json!({"action": "delete", "id": oversized_id}),
            "invalid_todo_id",
        ),
        (
            json!({"action": "update", "id": item.id}),
            "empty_todo_update",
        ),
        (
            json!({"action": "update", "id": item.id, "title": "   "}),
            "empty_todo_title",
        ),
        (
            json!({"action": "complete", "id": item.id, "status": "pending"}),
            "conflicting_todo_status",
        ),
    ];

    for (payload, expected_detail) in invalid_calls {
        let Err(err) = execute_todo_tool(&storage, &thread.id, None, &payload) else {
            return Err(format!("expected {expected_detail} for {payload}").into());
        };
        assert_eq!(err.key, DiagnosticKey::InvalidInput, "{payload}");
        assert_eq!(
            err.detail_code.as_deref(),
            Some(expected_detail),
            "{payload}"
        );
    }
    Ok(())
}

#[test]
fn sort_todos_deterministically_orders_by_position_created_at_and_id() {
    let make = |id: &str, position: i64, created_at_ms: i64| TodoItemRecord {
        id: id.to_owned(),
        thread_id: "t".to_owned(),
        title: id.to_owned(),
        details: String::new(),
        status: TodoStatus::Pending,
        priority: 0,
        position,
        created_at_node_id: None,
        completed_at_node_id: None,
        proof_links: Vec::new(),
        created_at_ms,
        updated_at_ms: created_at_ms,
    };
    let mut items = vec![
        make("id-b", 1, 100),
        make("id-a", 1, 100),
        make("id-early", 1, 50),
        make("id-first", 0, 999),
    ];
    sort_todos_deterministically(&mut items);
    let ids: Vec<&str> = items.iter().map(|i| i.id.as_str()).collect();
    assert_eq!(ids, vec!["id-first", "id-early", "id-a", "id-b"]);
}
