//! Single-transaction assistant turn commit and manual-continue WAL-clear helpers (`PM-P0-8`, `PM-P1-10`).
//!
//! Guarantees that committing an assistant reply (or updating/branching an interrupted turn on
//! manual Continue) and clearing its staged `agent_run_chunks` rows happen atomically inside ONE
//! `BEGIN IMMEDIATE` transaction so a crash can never duplicate committed text with stale WAL chunks.

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, NodeRecord, NodeRole};
use rusqlite::{OptionalExtension, Transaction, TransactionBehavior, params};
use uuid::Uuid;

use crate::StorageHandle;
use crate::durability::map_sqlite_err;

fn verify_parent_belongs_to_thread(
    tx: &Transaction<'_>,
    thread_id: &str,
    parent_id: Option<&str>,
) -> BistreResult<()> {
    let Some(pid) = parent_id else {
        return Ok(());
    };
    let parent_thread: Option<String> = tx
        .query_row("SELECT thread_id FROM nodes WHERE id = ?1", [pid], |row| {
            row.get(0)
        })
        .optional()
        .map_err(map_sqlite_err)?;
    if parent_thread.as_deref() != Some(thread_id) {
        return Err(BistreError::new(DiagnosticKey::StorageParentThreadMismatch));
    }
    Ok(())
}

struct AssistantInsert<'a> {
    id: &'a str,
    thread_id: &'a str,
    parent_id: Option<&'a str>,
    content: &'a str,
    provider_meta_json: Option<&'a str>,
    created_at_ms: i64,
}

fn insert_assistant_node_and_advance_head(
    tx: &Transaction<'_>,
    spec: &AssistantInsert<'_>,
) -> BistreResult<()> {
    verify_parent_belongs_to_thread(tx, spec.thread_id, spec.parent_id)?;
    tx.execute(
        "INSERT INTO nodes (id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
        params![
            spec.id,
            spec.thread_id,
            spec.parent_id,
            NodeRole::Assistant.as_str(),
            spec.content,
            spec.provider_meta_json,
            spec.created_at_ms,
        ],
    )
    .map_err(map_sqlite_err)?;
    let updated = tx
        .execute(
            "UPDATE threads SET active_head_node_id = ?1, updated_at_ms = ?2 WHERE id = ?3",
            params![spec.id, spec.created_at_ms, spec.thread_id],
        )
        .map_err(map_sqlite_err)?;
    if updated == 0 {
        return Err(BistreError::new(DiagnosticKey::StorageNotFound));
    }
    Ok(())
}

fn clear_run_stream_chunks(tx: &Transaction<'_>, run_id: &str) -> BistreResult<()> {
    tx.execute("DELETE FROM agent_run_chunks WHERE run_id = ?1", [run_id])
        .map_err(map_sqlite_err)?;
    Ok(())
}

fn update_assistant_node_in_place(
    tx: &Transaction<'_>,
    id: &str,
    thread_id: &str,
    content: &str,
    provider_meta_json: Option<&str>,
    updated_at_ms: i64,
) -> BistreResult<()> {
    tx.execute(
        "UPDATE nodes SET content = ?1, provider_meta_json = ?2 WHERE id = ?3 AND thread_id = ?4",
        params![content, provider_meta_json, id, thread_id],
    )
    .map_err(map_sqlite_err)?;
    tx.execute(
        "UPDATE threads SET updated_at_ms = ?1 WHERE id = ?2",
        params![updated_at_ms, thread_id],
    )
    .map_err(map_sqlite_err)?;
    Ok(())
}

fn load_manual_continue_source(
    tx: &Transaction<'_>,
    source_node_id: &str,
    thread_id: &str,
) -> BistreResult<(Option<String>, i64, bool)> {
    let source_row: (Option<String>, String, i64) = tx
        .query_row(
            "SELECT parent_id, role, created_at_ms FROM nodes WHERE id = ?1 AND thread_id = ?2",
            params![source_node_id, thread_id],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )
        .optional()
        .map_err(map_sqlite_err)?
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
    if NodeRole::parse(&source_row.1) != NodeRole::Assistant {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "not_an_assistant_node",
        ));
    }
    let has_children: bool = tx
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM nodes WHERE parent_id = ?1 LIMIT 1)",
            [source_node_id],
            |row| row.get(0),
        )
        .map_err(map_sqlite_err)?;
    Ok((source_row.0, source_row.2, has_children))
}

/// Owned payload for [`StorageHandle::commit_assistant_node_and_clear_wal`].
#[derive(Debug, Clone)]
pub struct AtomicAssistantCommit {
    pub run_id: String,
    pub thread_id: String,
    pub parent_id: Option<String>,
    pub content: String,
    pub provider_meta_json: Option<String>,
    pub created_at_ms: i64,
}

impl StorageHandle {
    /// Atomically inserts an assistant node, advances `threads.active_head_node_id`/`updated_at_ms`,
    /// and clears staged `agent_run_chunks` for `run_id` inside ONE `BEGIN IMMEDIATE` transaction.
    pub fn commit_assistant_node_and_clear_wal(
        &self,
        commit: AtomicAssistantCommit,
    ) -> BistreResult<NodeRecord> {
        let id = Uuid::now_v7().to_string();
        self.write_node_change(move |conn| {
            let tx = conn
                .transaction_with_behavior(TransactionBehavior::Immediate)
                .map_err(map_sqlite_err)?;
            insert_assistant_node_and_advance_head(
                &tx,
                &AssistantInsert {
                    id: &id,
                    thread_id: &commit.thread_id,
                    parent_id: commit.parent_id.as_deref(),
                    content: &commit.content,
                    provider_meta_json: commit.provider_meta_json.as_deref(),
                    created_at_ms: commit.created_at_ms,
                },
            )?;
            clear_run_stream_chunks(&tx, &commit.run_id)?;
            tx.commit().map_err(map_sqlite_err)?;
            Ok(NodeRecord {
                id: id.clone(),
                thread_id: commit.thread_id.clone(),
                parent_id: commit.parent_id.clone(),
                role: NodeRole::Assistant,
                content: commit.content.clone(),
                provider_meta_json: commit.provider_meta_json.clone(),
                created_at_ms: commit.created_at_ms,
            })
        })
    }

    /// Atomically commits a manual `Continue` turn and clears `agent_run_chunks` for `run_id`
    /// inside ONE `BEGIN IMMEDIATE` transaction:
    /// - If `source_node_id` has no children, updates `source_node_id` in place (`content`,
    ///   `provider_meta_json`) and bumps `threads.updated_at_ms`.
    /// - If `source_node_id` already has children, inserts a new sibling assistant node under
    ///   `parent_id` and advances `threads.active_head_node_id` and `updated_at_ms`.
    #[expect(
        clippy::too_many_arguments,
        reason = "Atomic manual-continue commit requires run, thread, source, parent, body, meta, and timestamp."
    )]
    pub fn commit_manual_continue_atomic(
        &self,
        run_id: String,
        thread_id: String,
        source_node_id: String,
        parent_id: String,
        content: String,
        provider_meta_json: Option<String>,
        created_at_ms: i64,
    ) -> BistreResult<NodeRecord> {
        let sibling_id = Uuid::now_v7().to_string();
        self.write_node_change(move |conn| {
            let tx = conn
                .transaction_with_behavior(TransactionBehavior::Immediate)
                .map_err(map_sqlite_err)?;
            let (source_parent, source_created_ms, has_children) =
                load_manual_continue_source(&tx, &source_node_id, &thread_id)?;

            let committed = if has_children {
                let effective_parent = (!parent_id.trim().is_empty()).then_some(parent_id.as_str());
                insert_assistant_node_and_advance_head(
                    &tx,
                    &AssistantInsert {
                        id: &sibling_id,
                        thread_id: &thread_id,
                        parent_id: effective_parent,
                        content: &content,
                        provider_meta_json: provider_meta_json.as_deref(),
                        created_at_ms,
                    },
                )?;
                NodeRecord {
                    id: sibling_id.clone(),
                    thread_id: thread_id.clone(),
                    parent_id: effective_parent.map(str::to_owned),
                    role: NodeRole::Assistant,
                    content: content.clone(),
                    provider_meta_json: provider_meta_json.clone(),
                    created_at_ms,
                }
            } else {
                update_assistant_node_in_place(
                    &tx,
                    &source_node_id,
                    &thread_id,
                    &content,
                    provider_meta_json.as_deref(),
                    created_at_ms,
                )?;
                NodeRecord {
                    id: source_node_id.clone(),
                    thread_id: thread_id.clone(),
                    parent_id: source_parent,
                    role: NodeRole::Assistant,
                    content: content.clone(),
                    provider_meta_json: provider_meta_json.clone(),
                    created_at_ms: source_created_ms,
                }
            };

            clear_run_stream_chunks(&tx, &run_id)?;
            tx.commit().map_err(map_sqlite_err)?;
            Ok(committed)
        })
    }
}
