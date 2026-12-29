//! DAG-anchored Shared Todo Ledger agent tool (`todo`).
//!
//! Connects the agent loop directly to `bistre_protocol::todo` and `bistre_storage::StorageHandle`
//! so agents and users share one branch/rewind-aware todo ledger with structured proof links.

mod parse;

use std::sync::LazyLock;

use bistre_protocol::{
    BistreError, BistreResult, CreateTodoInput, DiagnosticKey, TodoStatus, ToolRiskTier,
    UpdateTodoPatch,
};
use bistre_storage::StorageHandle;
use serde::Serialize;
use serde_json::Value;

use crate::agent_tools::WireFunctionDef;
use crate::tools::ToolExecutionOutput;
use parse::{
    CreateTodoCommand, TodoCommand, TodoId, UpdateTodoCommand, format_todo_list,
    parse_todo_command, sort_todos_deterministically,
};

static TODO_TOOL_SCHEMA: LazyLock<WireFunctionDef> = LazyLock::new(|| {
    crate::tools::parse_tool_def(
        "todo",
        "Manage the branch-aware shared todo ledger for this thread. Actions: list, create, update, complete, delete.",
        r#"{"type":"object","properties":{"action":{"type":"string","enum":["list","create","update","complete","delete"],"description":"Operation to perform on the shared todo ledger."},"id":{"type":"string","description":"Todo item ID (required for update, complete, delete)."},"title":{"type":"string","description":"Short task title (required for create)."},"details":{"type":"string","description":"Optional task details or acceptance notes."},"status":{"type":"string","enum":["pending","in_progress","completed","cancelled"],"description":"Task lifecycle status."},"priority":{"type":"integer","description":"Priority 0..255 (higher is more urgent)."},"proof_links":{"type":"array","items":{"type":"object","properties":{"kind":{"type":"string","enum":["node","file","command","url","note"]},"target":{"type":"string"},"label":{"type":"string"}},"required":["kind","target"]},"description":"Structured proof-of-done links attached to the todo."}},"required":["action"]}"#,
    )
});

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
    match parse_todo_command(args)? {
        TodoCommand::List => {
            let mut items = storage.list_todos_for_branch(thread_id, anchor_node_id)?;
            sort_todos_deterministically(&mut items);
            let summary = format!("{} todo item(s) on active branch", items.len());
            let body = format_todo_list(&items);
            Ok(ToolExecutionOutput::readonly("todo", summary, body))
        }
        TodoCommand::Create(cmd) => create_todo(storage, thread_id, anchor_node_id, cmd),
        TodoCommand::Update(cmd) => update_todo(storage, thread_id, anchor_node_id, cmd),
        TodoCommand::Delete(id) => delete_todo(storage, thread_id, id),
    }
}

fn create_todo(
    storage: &StorageHandle,
    thread_id: &str,
    anchor_node_id: Option<&str>,
    cmd: CreateTodoCommand,
) -> BistreResult<ToolExecutionOutput> {
    let completed_at_node_id = (cmd.status == TodoStatus::Completed)
        .then(|| anchor_node_id.map(str::to_owned))
        .flatten();
    let created = storage.create_todo(CreateTodoInput {
        thread_id: thread_id.to_owned(),
        title: cmd.title,
        details: cmd.details,
        status: cmd.status,
        priority: cmd.priority,
        position: None,
        created_at_node_id: anchor_node_id.map(str::to_owned),
        completed_at_node_id,
        proof_links: cmd.proof_links,
    })?;
    let encoded = serde_json::to_string(&created)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "todo_encode"))?;
    Ok(mutating_ok(format!("Created todo {}", created.id), encoded))
}

fn update_todo(
    storage: &StorageHandle,
    thread_id: &str,
    anchor_node_id: Option<&str>,
    cmd: UpdateTodoCommand,
) -> BistreResult<ToolExecutionOutput> {
    let completed_at_node_id = match cmd.status {
        Some(TodoStatus::Completed) => Some(anchor_node_id.map(str::to_owned)),
        Some(_) => Some(None),
        None => None,
    };
    let updated = storage.update_todo_for_thread(
        thread_id,
        cmd.id.into_inner(),
        UpdateTodoPatch {
            title: cmd.title,
            details: cmd.details,
            status: cmd.status,
            priority: cmd.priority,
            position: None,
            completed_at_node_id,
            proof_links: cmd.proof_links,
        },
    )?;
    let encoded = serde_json::to_string(&updated)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "todo_encode"))?;
    Ok(mutating_ok(
        format!("Updated todo {} ({})", updated.id, updated.status.as_str()),
        encoded,
    ))
}

fn delete_todo(
    storage: &StorageHandle,
    thread_id: &str,
    id: TodoId,
) -> BistreResult<ToolExecutionOutput> {
    let raw_id = id.into_inner();
    if !storage.delete_todo_for_thread(thread_id, raw_id.clone())? {
        return Err(BistreError::new(DiagnosticKey::StorageNotFound));
    }
    let payload = DeletedTodoPayload {
        id: &raw_id,
        deleted: true,
    };
    let encoded = serde_json::to_string(&payload).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::InternalError, "todo_delete_encode")
    })?;
    Ok(mutating_ok(format!("Deleted todo {raw_id}"), encoded))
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

#[cfg(test)]
#[path = "todo_tools_tests.rs"]
mod tests;
