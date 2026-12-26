//! DAG-anchored Shared Todo Ledger agent tool (`todo`).
//!
//! Connects the agent loop directly to `bistre_protocol::todo` and `bistre_storage::StorageHandle`
//! so agents and users share one branch/rewind-aware todo ledger with structured proof links.

use bistre_protocol::{
    BistreError, BistreResult, CreateTodoInput, DiagnosticKey, TodoItemRecord, TodoProofKind,
    TodoProofLink, TodoStatus, ToolRiskTier, UpdateTodoPatch,
};
use bistre_storage::StorageHandle;
use serde_json::{Value, json};

use crate::tools::ToolExecutionOutput;

/// Canonical JSON tool schema for the unified `todo` ledger tool.
#[must_use]
pub(crate) fn todo_tool_schema() -> Value {
    json!({
        "name": "todo",
        "description": "Manage the branch-aware shared todo ledger for this thread. Actions: list, create, update, complete, delete.",
        "parameters": crate::tools::parse_schema(
            r#"{"type":"object","properties":{"action":{"type":"string","enum":["list","create","update","complete","delete"],"description":"Operation to perform on the shared todo ledger."},"id":{"type":"string","description":"Todo item ID (required for update, complete, delete)."},"title":{"type":"string","description":"Short task title (required for create)."},"details":{"type":"string","description":"Optional task details or acceptance notes."},"status":{"type":"string","enum":["pending","in_progress","completed","cancelled"],"description":"Task lifecycle status."},"priority":{"type":"integer","description":"Priority 0..255 (higher is more urgent)."},"proof_links":{"type":"array","items":{"type":"object","properties":{"kind":{"type":"string","enum":["node","file","command","url","note"]},"target":{"type":"string"},"label":{"type":"string"}},"required":["kind","target"]},"description":"Structured proof-of-done links attached to the todo."}},"required":["action"]}"#
        )
    })
}

/// Executes a `todo` tool call against the thread's DAG-anchored todo ledger.
pub(crate) fn execute_todo_tool(
    storage: &StorageHandle,
    thread_id: &str,
    anchor_node_id: Option<&str>,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let action = args
        .get("action")
        .and_then(Value::as_str)
        .map_or("list", str::trim);

    match action {
        "list" => {
            let items = storage.list_todos_for_branch(thread_id, anchor_node_id)?;
            let summary = format!("{} todo item(s) on active branch", items.len());
            let body = format_todo_list(&items);
            Ok(ToolExecutionOutput {
                tool_name: "todo".to_owned(),
                risk_tier: ToolRiskTier::Tier0ReadOnly,
                ok: true,
                summary,
                output_text: body,
                diff_text: None,
                checkpoint_id: None,
                duration_ms: 0,
                media_attachments: Vec::new(),
            })
        }
        "create" => {
            let title = required_str(args, "title")?;
            let details = opt_str(args, "details").unwrap_or_default();
            let status = opt_str(args, "status")
                .map(|s| parse_status(&s))
                .transpose()?
                .unwrap_or(TodoStatus::Pending);
            let priority = opt_u8(args, "priority").unwrap_or(0);
            let proof_links = parse_proof_links(args.get("proof_links"));
            let created = storage.create_todo(CreateTodoInput {
                thread_id: thread_id.to_owned(),
                title,
                details,
                status,
                priority,
                position: None,
                created_at_node_id: anchor_node_id.map(str::to_owned),
                completed_at_node_id: (status == TodoStatus::Completed)
                    .then(|| anchor_node_id.map(str::to_owned))
                    .flatten(),
                proof_links,
            })?;
            Ok(mutating_ok(
                format!("Created todo {}", created.id),
                serde_json::to_string_pretty(&created).unwrap_or_else(|_| created.title.clone()),
            ))
        }
        "update" | "complete" => {
            let id = required_str(args, "id")?;
            let status = if action == "complete" {
                Some(TodoStatus::Completed)
            } else {
                opt_str(args, "status")
                    .map(|s| parse_status(&s))
                    .transpose()?
            };
            let completed_at_node_id = match status {
                Some(TodoStatus::Completed) => Some(anchor_node_id.map(str::to_owned)),
                Some(_) => Some(None),
                None => None,
            };
            let proof_links = args.get("proof_links").map(|v| parse_proof_links(Some(v)));
            let updated = storage.update_todo_for_thread(
                thread_id,
                id,
                UpdateTodoPatch {
                    title: opt_str(args, "title"),
                    details: opt_str(args, "details"),
                    status,
                    priority: opt_u8(args, "priority"),
                    position: None,
                    completed_at_node_id,
                    proof_links,
                },
            )?;
            Ok(mutating_ok(
                format!("Updated todo {} ({})", updated.id, updated.status.as_str()),
                serde_json::to_string_pretty(&updated).unwrap_or_else(|_| updated.title.clone()),
            ))
        }
        "delete" => {
            let id = required_str(args, "id")?;
            if !storage.delete_todo_for_thread(thread_id, id.clone())? {
                return Err(BistreError::new(DiagnosticKey::StorageNotFound));
            }
            Ok(mutating_ok(
                format!("Deleted todo {id}"),
                json!({ "id": id, "deleted": true }).to_string(),
            ))
        }
        _ => Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "unknown_todo_action",
        )),
    }
}

fn mutating_ok(summary: String, output_text: String) -> ToolExecutionOutput {
    ToolExecutionOutput {
        tool_name: "todo".to_owned(),
        risk_tier: ToolRiskTier::Tier1ReversibleEdit,
        ok: true,
        summary,
        output_text,
        diff_text: None,
        checkpoint_id: None,
        duration_ms: 0,
        media_attachments: Vec::new(),
    }
}

fn parse_status(raw: &str) -> BistreResult<TodoStatus> {
    match TodoStatus::parse(raw) {
        TodoStatus::Unknown => Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "invalid_todo_status",
        )),
        status => Ok(status),
    }
}

fn required_str(args: &Value, key: &str) -> BistreResult<String> {
    opt_str(args, key).filter(|s| !s.is_empty()).ok_or_else(|| {
        BistreError::with_detail(DiagnosticKey::InvalidInput, format!("missing_{key}"))
    })
}

fn opt_str(args: &Value, key: &str) -> Option<String> {
    args.get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .map(str::to_owned)
}

fn opt_u8(args: &Value, key: &str) -> Option<u8> {
    args.get(key)
        .and_then(Value::as_u64)
        .map(|n| u8::try_from(n.min(u64::from(u8::MAX))).unwrap_or(u8::MAX))
}

fn parse_proof_links(raw: Option<&Value>) -> Vec<TodoProofLink> {
    let Some(items) = raw.and_then(Value::as_array) else {
        return Vec::new();
    };
    let mut out = Vec::with_capacity(items.len());
    for entry in items {
        let Some(target) = entry
            .get("target")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        else {
            continue;
        };
        let kind = match entry
            .get("kind")
            .and_then(Value::as_str)
            .map_or("note", str::trim)
        {
            "node" => TodoProofKind::Node,
            "file" => TodoProofKind::File,
            "command" => TodoProofKind::Command,
            "url" => TodoProofKind::Url,
            _ => TodoProofKind::Note,
        };
        let label = entry
            .get("label")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned);
        out.push(TodoProofLink {
            kind,
            target: target.to_owned(),
            label,
        });
    }
    out
}

fn format_todo_list(items: &[TodoItemRecord]) -> String {
    if items.is_empty() {
        return "No todo items on this branch.".to_owned();
    }
    let mut lines = Vec::new();
    for item in items {
        let mark = match item.status {
            TodoStatus::Completed => "[x]",
            TodoStatus::InProgress => "[~]",
            TodoStatus::Cancelled => "[-]",
            TodoStatus::Pending | TodoStatus::Unknown => "[ ]",
        };
        lines.push(format!("{mark} {} (id: {})", item.title, item.id));
        if !item.details.is_empty() {
            lines.push(format!("    {}", item.details));
        }
        for link in &item.proof_links {
            lines.push(format!("    proof({:?}): {}", link.kind, link.target));
        }
    }
    lines.join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;
    use bistre_protocol::{NodeRole, ThreadMode};

    #[test]
    fn todo_tool_crud_and_branch_resolution() -> Result<(), Box<dyn std::error::Error>> {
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
    fn todo_tool_blocks_cross_thread_mutations() -> Result<(), Box<dyn std::error::Error>> {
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
    fn todo_tool_rejects_unknown_status_and_clears_completed_anchor_on_reopen()
    -> Result<(), Box<dyn std::error::Error>> {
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
}
