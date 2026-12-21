//! Repository helpers for v19 subagent child transcripts (`subagent_transcript_nodes`) and
//! durable FIFO steering mailboxes (`subagent_mailbox`).

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, NodeRole};
use rusqlite::{OptionalExtension, params};
use uuid::Uuid;

use crate::durability::map_sqlite_err;
use crate::{StorageHandle, now_unix_ms};

/// Isolated child subagent transcript entry (never mixed into parent `nodes` or default FTS5).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SubagentTranscriptNode {
    pub id: String,
    pub sub_run_id: String,
    pub thread_id: String,
    pub role: NodeRole,
    pub content: String,
    pub provider_meta_json: Option<String>,
    pub created_at_ms: i64,
}

/// Durable FIFO steering message queued for a child subagent (`subagent_mailbox`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SubagentMailboxMessage {
    pub id: String,
    pub sub_run_id: String,
    pub seq: i64,
    pub sender: String,
    pub delivery_mode: String,
    pub content: String,
    pub created_at: i64,
    pub consumed_at: Option<i64>,
    pub consumed_by_step: Option<i64>,
}

fn map_transcript_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<SubagentTranscriptNode> {
    let role_raw: String = row.get(3)?;
    Ok(SubagentTranscriptNode {
        id: row.get(0)?,
        sub_run_id: row.get(1)?,
        thread_id: row.get(2)?,
        role: NodeRole::parse(&role_raw),
        content: row.get(4)?,
        provider_meta_json: row.get(5)?,
        created_at_ms: row.get(6)?,
    })
}

fn map_mailbox_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<SubagentMailboxMessage> {
    Ok(SubagentMailboxMessage {
        id: row.get(0)?,
        sub_run_id: row.get(1)?,
        seq: row.get(2)?,
        sender: row.get(3)?,
        delivery_mode: row.get(4)?,
        content: row.get(5)?,
        created_at: row.get(6)?,
        consumed_at: row.get(7)?,
        consumed_by_step: row.get(8)?,
    })
}

impl StorageHandle {
    /// Appends one child subagent message to `subagent_transcript_nodes` (isolated from `nodes`).
    pub fn append_subagent_transcript_node(
        &self,
        sub_run_id: String,
        thread_id: String,
        role: NodeRole,
        content: String,
        provider_meta_json: Option<String>,
    ) -> BistreResult<SubagentTranscriptNode> {
        let node = SubagentTranscriptNode {
            id: Uuid::now_v7().to_string(),
            sub_run_id,
            thread_id,
            role,
            content,
            provider_meta_json,
            created_at_ms: now_unix_ms(),
        };
        let insert = node.clone();
        self.write(move |conn| {
            conn.execute(
                "INSERT INTO subagent_transcript_nodes
                     (id, sub_run_id, thread_id, role, content, provider_meta_json, created_at_ms)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
                params![
                    insert.id,
                    insert.sub_run_id,
                    insert.thread_id,
                    insert.role.as_str(),
                    insert.content,
                    insert.provider_meta_json,
                    insert.created_at_ms,
                ],
            )
            .map_err(map_sqlite_err)?;
            Ok(())
        })?;
        Ok(node)
    }

    /// Lists isolated child transcript messages for `sub_run_id` in insertion order.
    pub fn list_subagent_transcript_nodes(
        &self,
        sub_run_id: &str,
    ) -> BistreResult<Vec<SubagentTranscriptNode>> {
        let conn = self.open_reader()?;
        crate::query_all(
            &conn,
            "SELECT id, sub_run_id, thread_id, role, content, provider_meta_json, created_at_ms
             FROM subagent_transcript_nodes
             WHERE sub_run_id = ?1
             ORDER BY rowid ASC",
            [sub_run_id],
            map_transcript_row,
        )
    }

    /// Enqueues a durable FIFO steering message for `sub_run_id` with monotonic `seq`.
    pub fn enqueue_subagent_mailbox(
        &self,
        sub_run_id: String,
        sender: &str,
        delivery_mode: &str,
        content: String,
    ) -> BistreResult<SubagentMailboxMessage> {
        if !matches!(sender, "user" | "parent") {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "invalid_mailbox_sender",
            ));
        }
        if !matches!(delivery_mode, "next_step" | "interrupt" | "continue") {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "invalid_mailbox_delivery_mode",
            ));
        }
        let sender_owned = sender.to_owned();
        let mode_owned = delivery_mode.to_owned();
        let id = Uuid::now_v7().to_string();
        let created_at = now_unix_ms();
        self.write_tx(move |tx| {
            let next_seq: i64 = tx
                .query_row(
                    "SELECT COALESCE(MAX(seq), 0) + 1 FROM subagent_mailbox WHERE sub_run_id = ?1",
                    [&sub_run_id],
                    |r| r.get(0),
                )
                .map_err(map_sqlite_err)?;
            tx.execute(
                "INSERT INTO subagent_mailbox
                     (id, sub_run_id, seq, sender, delivery_mode, content, created_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
                params![
                    id,
                    sub_run_id,
                    next_seq,
                    sender_owned,
                    mode_owned,
                    content,
                    created_at
                ],
            )
            .map_err(map_sqlite_err)?;
            Ok(SubagentMailboxMessage {
                id,
                sub_run_id,
                seq: next_seq,
                sender: sender_owned,
                delivery_mode: mode_owned,
                content,
                created_at,
                consumed_at: None,
                consumed_by_step: None,
            })
        })
    }

    /// Atomically pops (marks consumed) the oldest unconsumed FIFO mailbox message for `sub_run_id`.
    pub fn consume_next_subagent_mailbox(
        &self,
        sub_run_id: String,
        step_index: i64,
    ) -> BistreResult<Option<SubagentMailboxMessage>> {
        let now = now_unix_ms();
        self.write_tx(move |tx| {
            let next = tx
                .query_row(
                    "SELECT id, sub_run_id, seq, sender, delivery_mode, content, created_at, consumed_at, consumed_by_step
                     FROM subagent_mailbox
                     WHERE sub_run_id = ?1 AND consumed_at IS NULL
                     ORDER BY seq ASC
                     LIMIT 1",
                    [&sub_run_id],
                    map_mailbox_row,
                )
                .optional()
                .map_err(map_sqlite_err)?;
            let Some(mut msg) = next else {
                return Ok(None);
            };
            tx.execute(
                "UPDATE subagent_mailbox
                 SET consumed_at = ?2, consumed_by_step = ?3
                 WHERE id = ?1",
                params![msg.id, now, step_index],
            )
            .map_err(map_sqlite_err)?;
            msg.consumed_at = Some(now);
            msg.consumed_by_step = Some(step_index);
            Ok(Some(msg))
        })
    }

    /// Lists durable FIFO steering mailbox messages for `sub_run_id` in monotonic sequence order.
    pub fn list_subagent_mailbox(
        &self,
        sub_run_id: &str,
        only_unconsumed: bool,
    ) -> BistreResult<Vec<SubagentMailboxMessage>> {
        let conn = self.open_reader()?;
        let sql = if only_unconsumed {
            "SELECT id, sub_run_id, seq, sender, delivery_mode, content, created_at, consumed_at, consumed_by_step
             FROM subagent_mailbox
             WHERE sub_run_id = ?1 AND consumed_at IS NULL
             ORDER BY seq ASC"
        } else {
            "SELECT id, sub_run_id, seq, sender, delivery_mode, content, created_at, consumed_at, consumed_by_step
             FROM subagent_mailbox
             WHERE sub_run_id = ?1
             ORDER BY seq ASC"
        };
        crate::query_all(&conn, sql, [sub_run_id], map_mailbox_row)
    }
}
