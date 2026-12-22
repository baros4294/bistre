//! Repository helpers for v19 subagent child transcripts (`subagent_transcript_nodes`) and
//! durable FIFO steering mailboxes (`subagent_mailbox`).

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, NodeRole};
use rusqlite::{Transaction, params};
use uuid::Uuid;

use crate::schema::add_column_if_missing;
use crate::thread_repo::exec_cached;
use crate::{StorageHandle, now_unix_ms, query_all, query_one, query_opt};

/// Applies the backward-compatible `v21 -> v22` Expand migration adding nullable subagent
/// worktree and profile columns to `agent_runs`.
pub(crate) fn apply_v21_to_v22_tx(tx: &Transaction<'_>) -> BistreResult<()> {
    for (col, def) in [
        ("base_commit_sha", "TEXT"),
        ("conflict_diff", "TEXT"),
        ("profile_name", "TEXT"),
    ] {
        add_column_if_missing(tx, "agent_runs", col, def)?;
    }
    Ok(())
}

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
            exec_cached(
                conn,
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
            )?;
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
        query_all(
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
            let next_seq: i64 = query_one(
                tx,
                "SELECT COALESCE(MAX(seq), 0) + 1 FROM subagent_mailbox WHERE sub_run_id = ?1",
                [&sub_run_id],
                |r| r.get(0),
            )?;
            exec_cached(
                tx,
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
            )?;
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
            let Some(mut msg) = query_opt(
                tx,
                "SELECT id, sub_run_id, seq, sender, delivery_mode, content, created_at, consumed_at, consumed_by_step
                 FROM subagent_mailbox
                 WHERE sub_run_id = ?1 AND consumed_at IS NULL
                 ORDER BY seq ASC
                 LIMIT 1",
                [&sub_run_id],
                map_mailbox_row,
            )?
            else {
                return Ok(None);
            };
            exec_cached(
                tx,
                "UPDATE subagent_mailbox
                 SET consumed_at = ?2, consumed_by_step = ?3
                 WHERE id = ?1",
                params![msg.id, now, step_index],
            )?;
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
        query_all(&conn, sql, [sub_run_id], map_mailbox_row)
    }

    /// Updates `provider_meta_json` on the most recent transcript node for `sub_run_id`
    /// (used when stop reconciliation strips unexecuted trailing `tool_calls`).
    pub fn update_last_subagent_transcript_meta(
        &self,
        sub_run_id: String,
        provider_meta_json: Option<String>,
    ) -> BistreResult<()> {
        self.write(move |conn| {
            exec_cached(
                conn,
                "UPDATE subagent_transcript_nodes
                 SET provider_meta_json = ?2
                 WHERE rowid = (
                     SELECT rowid FROM subagent_transcript_nodes
                     WHERE sub_run_id = ?1
                     ORDER BY rowid DESC
                     LIMIT 1
                 )",
                params![sub_run_id, provider_meta_json],
            )?;
            Ok(())
        })
    }

    /// Lists all `worktree_path` values belonging to active, stopped, or conflict-preserved runs
    /// without any row cap so worktree GC never prunes protected worktrees.
    pub fn list_protected_worktree_paths(&self) -> BistreResult<Vec<String>> {
        let conn = self.open_reader()?;
        query_all(
            &conn,
            "SELECT DISTINCT worktree_path
             FROM agent_runs
             WHERE worktree_path IS NOT NULL
               AND status IN (
                   'running', 'waiting_approval', 'waiting_for_tasks',
                   'backoff_wait', 'sleep_paused', 'indeterminate_halt',
                   'stopped', 'conflict_preserved'
               )",
            [],
            |row| row.get(0),
        )
    }
}
