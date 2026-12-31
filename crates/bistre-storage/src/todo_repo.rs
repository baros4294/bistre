//! Repository API for the DAG-anchored Shared Todo Ledger (`todo_items`).
//!
//! Each todo item optionally anchors its creation (`created_at_node_id`) and completion
//! (`completed_at_node_id`) to canonical `nodes(id)` rows, enabling branch/rewind-aware
//! resolution without duplicating todo rows across branches.

use std::collections::HashSet;

use bistre_protocol::{
    BistreError, BistreResult, CreateTodoInput, DiagnosticKey, TodoItemRecord, TodoProofLink,
    TodoStatus, UpdateTodoPatch, resolve_branch_todos,
};
use rusqlite::{Connection, params};
use uuid::Uuid;

use crate::durability::err_detail;
use crate::thread_repo::exec_cached;
use crate::{StorageHandle, now_unix_ms, query_all, query_opt};

macro_rules! todo_select_sql {
    ($suffix:literal) => {
        concat!(
            "SELECT id, thread_id, title, details, status, priority, position, created_at_node_id, completed_at_node_id, proof_links_json, created_at_ms, updated_at_ms FROM todo_items",
            $suffix
        )
    };
}

const LIST_TODOS_SQL: &str =
    todo_select_sql!(" WHERE thread_id = ?1 ORDER BY position ASC, created_at_ms ASC, id ASC");
const TODO_BY_ID_SQL: &str = todo_select_sql!(" WHERE id = ?1");
const TODO_BY_ID_AND_THREAD_SQL: &str = todo_select_sql!(" WHERE id = ?1 AND thread_id = ?2");

fn map_todo_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<TodoItemRecord> {
    let status_raw: String = row.get(4)?;
    let priority_raw: i64 = row.get(5)?;
    let proof_raw: String = row.get(9)?;
    let proof_links: Vec<TodoProofLink> = serde_json::from_str(&proof_raw).map_err(|err| {
        rusqlite::Error::FromSqlConversionFailure(9, rusqlite::types::Type::Text, Box::new(err))
    })?;
    Ok(TodoItemRecord {
        id: row.get(0)?,
        thread_id: row.get(1)?,
        title: row.get(2)?,
        details: row.get(3)?,
        status: TodoStatus::parse(&status_raw),
        priority: u8::try_from(priority_raw.clamp(0, i64::from(u8::MAX))).unwrap_or(0),
        position: row.get(6)?,
        created_at_node_id: row.get(7)?,
        completed_at_node_id: row.get(8)?,
        proof_links,
        created_at_ms: row.get(10)?,
        updated_at_ms: row.get(11)?,
    })
}

fn encode_proof_links(links: &[TodoProofLink]) -> BistreResult<String> {
    serde_json::to_string(links)
        .map_err(|_| err_detail(DiagnosticKey::InternalError, "serialize_todo_proof_links"))
}

fn verify_anchor_in_thread(
    conn: &Connection,
    thread_id: &str,
    node_id: Option<&str>,
) -> BistreResult<()> {
    let Some(nid) = node_id else {
        return Ok(());
    };
    let exists = query_opt(
        conn,
        "SELECT 1 FROM nodes WHERE thread_id = ?1 AND id = ?2",
        params![thread_id, nid],
        |_| Ok(()),
    )?
    .is_some();
    if !exists {
        return Err(BistreError::new(DiagnosticKey::StorageParentThreadMismatch));
    }
    Ok(())
}

fn list_todos_on(conn: &Connection, thread_id: &str) -> BistreResult<Vec<TodoItemRecord>> {
    query_all(conn, LIST_TODOS_SQL, [thread_id], map_todo_row)
}

impl StorageHandle {
    /// Creates a new DAG-anchored todo item for `input.thread_id`.
    pub fn create_todo(&self, input: CreateTodoInput) -> BistreResult<TodoItemRecord> {
        let title = input.title.trim().to_owned();
        if title.is_empty() {
            return Err(err_detail(DiagnosticKey::InvalidInput, "empty_todo_title"));
        }
        let now = now_unix_ms();
        let id = Uuid::now_v7().to_string();
        let proof_json = encode_proof_links(&input.proof_links)?;
        self.write_tx(move |tx| {
            verify_anchor_in_thread(tx, &input.thread_id, input.created_at_node_id.as_deref())?;
            verify_anchor_in_thread(tx, &input.thread_id, input.completed_at_node_id.as_deref())?;
            let position = match input.position {
                Some(pos) => pos,
                None => crate::query_one(
                    tx,
                    "SELECT COALESCE(MAX(position) + 1, 0) FROM todo_items WHERE thread_id = ?1",
                    [&input.thread_id],
                    |r| r.get::<_, i64>(0),
                )?,
            };
            exec_cached(
                tx,
                "INSERT INTO todo_items (id, thread_id, title, details, status, priority, position, created_at_node_id, completed_at_node_id, proof_links_json, created_at_ms, updated_at_ms) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?11)",
                params![
                    &id,
                    &input.thread_id,
                    &title,
                    &input.details,
                    input.status.as_str(),
                    i64::from(input.priority),
                    position,
                    &input.created_at_node_id,
                    &input.completed_at_node_id,
                    &proof_json,
                    now
                ],
            )?;
            Ok(TodoItemRecord {
                id,
                thread_id: input.thread_id,
                title,
                details: input.details,
                status: input.status,
                priority: input.priority,
                position,
                created_at_node_id: input.created_at_node_id,
                completed_at_node_id: input.completed_at_node_id,
                proof_links: input.proof_links,
                created_at_ms: now,
                updated_at_ms: now,
            })
        })
    }

    /// Loads a single todo item by primary key `id`.
    pub fn get_todo(&self, id: &str) -> BistreResult<Option<TodoItemRecord>> {
        query_opt(&*self.open_reader()?, TODO_BY_ID_SQL, [id], map_todo_row)
    }

    fn update_todo_inner(
        &self,
        thread_id: Option<&str>,
        id: String,
        patch: UpdateTodoPatch,
    ) -> BistreResult<TodoItemRecord> {
        let now = now_unix_ms();
        let thread_id = thread_id.map(str::to_owned);
        self.write_tx(move |tx| {
            let mut item = if let Some(tid) = thread_id.as_deref() {
                query_opt(
                    tx,
                    TODO_BY_ID_AND_THREAD_SQL,
                    params![&id, tid],
                    map_todo_row,
                )?
            } else {
                query_opt(tx, TODO_BY_ID_SQL, [&id], map_todo_row)?
            }
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            if let Some(title) = patch.title {
                let trimmed = title.trim().to_owned();
                if trimmed.is_empty() {
                    return Err(err_detail(DiagnosticKey::InvalidInput, "empty_todo_title"));
                }
                item.title = trimmed;
            }
            if let Some(details) = patch.details {
                item.details = details;
            }
            if let Some(status) = patch.status {
                item.status = status;
                if status != TodoStatus::Completed && patch.completed_at_node_id.is_none() {
                    item.completed_at_node_id = None;
                }
            }
            if let Some(priority) = patch.priority {
                item.priority = priority;
            }
            if let Some(position) = patch.position {
                item.position = position;
            }
            if let Some(anchor) = patch.completed_at_node_id {
                verify_anchor_in_thread(tx, &item.thread_id, anchor.as_deref())?;
                item.completed_at_node_id = anchor;
            }
            if let Some(proof_links) = patch.proof_links {
                item.proof_links = proof_links;
            }
            item.updated_at_ms = now;
            let proof_json = encode_proof_links(&item.proof_links)?;
            exec_cached(
                tx,
                "UPDATE todo_items SET title = ?2, details = ?3, status = ?4, priority = ?5, position = ?6, completed_at_node_id = ?7, proof_links_json = ?8, updated_at_ms = ?9 WHERE id = ?1 AND thread_id = ?10",
                params![
                    &item.id,
                    &item.title,
                    &item.details,
                    item.status.as_str(),
                    i64::from(item.priority),
                    item.position,
                    &item.completed_at_node_id,
                    &proof_json,
                    item.updated_at_ms,
                    &item.thread_id
                ],
            )?;
            Ok(item)
        })
    }

    /// Updates a todo item atomically, validating any new `completed_at_node_id` anchor.
    pub fn update_todo(&self, id: String, patch: UpdateTodoPatch) -> BistreResult<TodoItemRecord> {
        self.update_todo_inner(None, id, patch)
    }

    /// Updates a todo item only when owned by `thread_id`, failing closed with `StorageNotFound`.
    pub fn update_todo_for_thread(
        &self,
        thread_id: &str,
        id: String,
        patch: UpdateTodoPatch,
    ) -> BistreResult<TodoItemRecord> {
        self.update_todo_inner(Some(thread_id), id, patch)
    }

    /// Deletes a todo item by primary key `id`, returning `true` if a row was removed.
    pub fn delete_todo(&self, id: String) -> BistreResult<bool> {
        self.write_exec("DELETE FROM todo_items WHERE id = ?1", [id])
            .map(|n| n > 0)
    }

    /// Deletes a todo item only when owned by `thread_id`, returning `true` if a row was removed.
    pub fn delete_todo_for_thread(&self, thread_id: &str, id: String) -> BistreResult<bool> {
        self.write_exec(
            "DELETE FROM todo_items WHERE id = ?1 AND thread_id = ?2",
            [id, thread_id.to_owned()],
        )
        .map(|n| n > 0)
    }

    /// Lists all raw persisted todo items for `thread_id`, ordered by `(position, created_at_ms)`.
    pub fn list_todos(&self, thread_id: &str) -> BistreResult<Vec<TodoItemRecord>> {
        list_todos_on(&*self.open_reader()?, thread_id)
    }

    /// Resolves the todo ledger for a specific branch head (`head_node_id`), filtering out items
    /// created on other branches or after a rewind, and reopening items completed off-branch.
    pub fn list_todos_for_branch(
        &self,
        thread_id: &str,
        head_node_id: Option<&str>,
    ) -> BistreResult<Vec<TodoItemRecord>> {
        list_todos_for_branch_on(&*self.open_reader()?, thread_id, head_node_id)
    }
}

pub(crate) fn resolve_todos_for_branch_on(
    conn: &Connection,
    thread_id: &str,
    head_node_id: Option<&str>,
    items: Vec<TodoItemRecord>,
) -> BistreResult<Vec<TodoItemRecord>> {
    if items.is_empty()
        || !items
            .iter()
            .any(|t| t.created_at_node_id.is_some() || t.completed_at_node_id.is_some())
    {
        return Ok(items);
    }
    let Some(head) = head_node_id else {
        let empty: HashSet<String> = HashSet::new();
        return Ok(resolve_branch_todos(items, &empty));
    };
    let branch_ids = crate::thread_queries::list_branch_node_ids_on(conn, thread_id, head)?;
    Ok(resolve_branch_todos(items, &branch_ids))
}

pub(crate) fn list_todos_for_branch_on(
    conn: &Connection,
    thread_id: &str,
    head_node_id: Option<&str>,
) -> BistreResult<Vec<TodoItemRecord>> {
    let items = list_todos_on(conn, thread_id)?;
    resolve_todos_for_branch_on(conn, thread_id, head_node_id, items)
}
