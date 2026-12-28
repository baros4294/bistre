//! DAG-anchored Shared Todo Ledger agent tool (`todo`).
//!
//! Connects the agent loop directly to `bistre_protocol::todo` and `bistre_storage::StorageHandle`
//! so agents and users share one branch/rewind-aware todo ledger with structured proof links.

use std::sync::LazyLock;

use bistre_protocol::{
    BistreError, BistreResult, CreateTodoInput, DiagnosticKey, TodoItemRecord, TodoProofKind,
    TodoProofLink, TodoStatus, ToolRiskTier, UpdateTodoPatch,
};
use bistre_storage::StorageHandle;
use serde::Serialize;
use serde_json::Value;

use crate::agent_tools::WireFunctionDef;
use crate::tools::ToolExecutionOutput;

static TODO_TOOL_SCHEMA: LazyLock<WireFunctionDef> = LazyLock::new(|| {
    crate::tools::parse_tool_def(
        "todo",
        "Manage the branch-aware shared todo ledger for this thread. Actions: list, create, update, complete, delete.",
        r#"{"type":"object","properties":{"action":{"type":"string","enum":["list","create","update","complete","delete"],"description":"Operation to perform on the shared todo ledger."},"id":{"type":"string","description":"Todo item ID (required for update, complete, delete)."},"title":{"type":"string","description":"Short task title (required for create)."},"details":{"type":"string","description":"Optional task details or acceptance notes."},"status":{"type":"string","enum":["pending","in_progress","completed","cancelled"],"description":"Task lifecycle status."},"priority":{"type":"integer","description":"Priority 0..255 (higher is more urgent)."},"proof_links":{"type":"array","items":{"type":"object","properties":{"kind":{"type":"string","enum":["node","file","command","url","note"]},"target":{"type":"string"},"label":{"type":"string"}},"required":["kind","target"]},"description":"Structured proof-of-done links attached to the todo."}},"required":["action"]}"#,
    )
});

#[derive(Debug, Default, bistre_protocol::MapDeserialize)]
struct TodoToolArgs {
    action: Option<String>,
    id: Option<String>,
    title: Option<String>,
    details: Option<String>,
    status: Option<String>,
    priority: Option<u64>,
    proof_links: Option<Vec<TodoProofLinkArg>>,
}

#[derive(Debug, Default, bistre_protocol::MapDeserialize)]
struct TodoProofLinkArg {
    kind: Option<String>,
    target: Option<String>,
    label: Option<String>,
}

#[derive(Debug, Serialize)]
struct DeletedTodoPayload<'a> {
    id: &'a str,
    deleted: bool,
}

/// Canonical tool definition for the unified `todo` ledger tool.
#[must_use]
pub(crate) fn todo_tool_schema() -> WireFunctionDef {
    TODO_TOOL_SCHEMA.clone()
}

/// Executes a `todo` tool call against the thread's DAG-anchored todo ledger.
pub(crate) fn execute_todo_tool(
    storage: &StorageHandle,
    thread_id: &str,
    anchor_node_id: Option<&str>,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let parsed: TodoToolArgs = bistre_protocol::from_json_value(args)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_todo_args"))?;
    let action = parsed.action.as_deref().map_or("list", str::trim);

    match action {
        "list" => {
            let items = storage.list_todos_for_branch(thread_id, anchor_node_id)?;
            let summary = format!("{} todo item(s) on active branch", items.len());
            let body = format_todo_list(&items);
            Ok(ToolExecutionOutput::readonly("todo", summary, body))
        }
        "create" => create_todo_from_args(storage, thread_id, anchor_node_id, parsed),
        "update" | "complete" => update_todo_from_args(
            storage,
            thread_id,
            anchor_node_id,
            action == "complete",
            parsed,
        ),
        "delete" => delete_todo_from_args(storage, thread_id, parsed),
        _ => Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "unknown_todo_action",
        )),
    }
}

fn create_todo_from_args(
    storage: &StorageHandle,
    thread_id: &str,
    anchor_node_id: Option<&str>,
    parsed: TodoToolArgs,
) -> BistreResult<ToolExecutionOutput> {
    let title = required_field(parsed.title, "title")?;
    let details = trim_opt(parsed.details).unwrap_or_default();
    let status = trim_opt(parsed.status)
        .map(|s| parse_status(&s))
        .transpose()?
        .unwrap_or(TodoStatus::Pending);
    let priority = clamp_priority(parsed.priority).unwrap_or(0);
    let proof_links = convert_proof_links(parsed.proof_links.unwrap_or_default());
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
    let encoded = serde_json::to_string(&created)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "todo_encode"))?;
    Ok(mutating_ok(format!("Created todo {}", created.id), encoded))
}

fn update_todo_from_args(
    storage: &StorageHandle,
    thread_id: &str,
    anchor_node_id: Option<&str>,
    force_complete: bool,
    parsed: TodoToolArgs,
) -> BistreResult<ToolExecutionOutput> {
    let id = required_field(parsed.id, "id")?;
    let status = if force_complete {
        Some(TodoStatus::Completed)
    } else {
        trim_opt(parsed.status)
            .map(|s| parse_status(&s))
            .transpose()?
    };
    let completed_at_node_id = match status {
        Some(TodoStatus::Completed) => Some(anchor_node_id.map(str::to_owned)),
        Some(_) => Some(None),
        None => None,
    };
    let proof_links = parsed.proof_links.map(convert_proof_links);
    let updated = storage.update_todo_for_thread(
        thread_id,
        id,
        UpdateTodoPatch {
            title: trim_opt(parsed.title),
            details: trim_opt(parsed.details),
            status,
            priority: clamp_priority(parsed.priority),
            position: None,
            completed_at_node_id,
            proof_links,
        },
    )?;
    let encoded = serde_json::to_string(&updated)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "todo_encode"))?;
    Ok(mutating_ok(
        format!("Updated todo {} ({})", updated.id, updated.status.as_str()),
        encoded,
    ))
}

fn delete_todo_from_args(
    storage: &StorageHandle,
    thread_id: &str,
    parsed: TodoToolArgs,
) -> BistreResult<ToolExecutionOutput> {
    let id = required_field(parsed.id, "id")?;
    if !storage.delete_todo_for_thread(thread_id, id.clone())? {
        return Err(BistreError::new(DiagnosticKey::StorageNotFound));
    }
    let payload = DeletedTodoPayload {
        id: &id,
        deleted: true,
    };
    let encoded = serde_json::to_string(&payload).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::InternalError, "todo_delete_encode")
    })?;
    Ok(mutating_ok(format!("Deleted todo {id}"), encoded))
}

fn mutating_ok(summary: String, output_text: String) -> ToolExecutionOutput {
    ToolExecutionOutput::simple(
        "todo",
        ToolRiskTier::Tier1ReversibleEdit,
        true,
        summary,
        output_text,
    )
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

fn trim_opt(raw: Option<String>) -> Option<String> {
    raw.map(|s| s.trim().to_owned())
}

fn required_field(raw: Option<String>, key: &str) -> BistreResult<String> {
    trim_opt(raw).filter(|s| !s.is_empty()).ok_or_else(|| {
        BistreError::with_detail(DiagnosticKey::InvalidInput, format!("missing_{key}"))
    })
}

fn clamp_priority(raw: Option<u64>) -> Option<u8> {
    raw.map(|n| u8::try_from(n.min(u64::from(u8::MAX))).unwrap_or(u8::MAX))
}

fn convert_proof_links(items: Vec<TodoProofLinkArg>) -> Vec<TodoProofLink> {
    let mut out = Vec::with_capacity(items.len());
    for entry in items {
        let Some(target) = trim_opt(entry.target).filter(|s| !s.is_empty()) else {
            continue;
        };
        let kind = match entry.kind.as_deref().map_or("note", str::trim) {
            "node" => TodoProofKind::Node,
            "file" => TodoProofKind::File,
            "command" => TodoProofKind::Command,
            "url" => TodoProofKind::Url,
            _ => TodoProofKind::Note,
        };
        let label = trim_opt(entry.label).filter(|s| !s.is_empty());
        out.push(TodoProofLink {
            kind,
            target,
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
            let kind = match link.kind {
                TodoProofKind::Node => "Node",
                TodoProofKind::File => "File",
                TodoProofKind::Command => "Command",
                TodoProofKind::Url => "Url",
                TodoProofKind::Note => "Note",
                TodoProofKind::Unknown => "Unknown",
            };
            lines.push(format!("    proof({kind}): {}", link.target));
        }
    }
    lines.join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;
    use bistre_protocol::{NodeRole, ThreadMode};
    use serde_json::json;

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

    #[test]
    fn todo_tool_rejects_malformed_args_and_exposes_schema()
    -> Result<(), Box<dyn std::error::Error>> {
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
}
