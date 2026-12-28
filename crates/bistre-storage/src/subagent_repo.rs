//! Repository helpers for v19 subagent child transcripts (`subagent_transcript_nodes`) and
//! durable FIFO steering mailboxes (`subagent_mailbox`).

use bistre_protocol::{BistreResult, NodeRole, SubagentMailboxDeliveryMode, SubagentMailboxSender};
use rusqlite::params;
use uuid::Uuid;

use crate::query_util::parse_sql_enum;
use crate::thread_repo::exec_cached;
use crate::{StorageHandle, now_unix_ms, query_all, query_one, query_opt};

pub use bistre_protocol::storage_dto::{SubagentMailboxMessage, SubagentTranscriptNode};

fn map_transcript_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<SubagentTranscriptNode> {
    let role_raw: String = row.get(3)?;
    Ok(SubagentTranscriptNode {
        id: row.get(0)?,
        sub_run_id: row.get(1)?,
        thread_id: row.get(2)?,
        role: parse_sql_enum(3, &role_raw, NodeRole::try_parse, "node_role")?,
        content: row.get(4)?,
        provider_meta_json: row.get(5)?,
        created_at_ms: row.get(6)?,
    })
}

fn map_mailbox_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<SubagentMailboxMessage> {
    let sender_raw: String = row.get(3)?;
    let mode_raw: String = row.get(4)?;
    Ok(SubagentMailboxMessage {
        id: row.get(0)?,
        sub_run_id: row.get(1)?,
        seq: row.get(2)?,
        sender: parse_sql_enum(
            3,
            &sender_raw,
            SubagentMailboxSender::try_parse,
            "mailbox_sender",
        )?,
        delivery_mode: parse_sql_enum(
            4,
            &mode_raw,
            SubagentMailboxDeliveryMode::try_parse,
            "mailbox_delivery_mode",
        )?,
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
                "INSERT INTO subagent_transcript_nodes (id, sub_run_id, thread_id, role, content, provider_meta_json, created_at_ms) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
                params![insert.id, insert.sub_run_id, insert.thread_id, insert.role.as_str(), insert.content, insert.provider_meta_json, insert.created_at_ms],
            )
            .map(|_| ())
        })?;
        Ok(node)
    }

    /// Lists isolated child transcript messages for `sub_run_id` in insertion order.
    pub fn list_subagent_transcript_nodes(
        &self,
        sub_run_id: &str,
    ) -> BistreResult<Vec<SubagentTranscriptNode>> {
        let sql = "SELECT id, sub_run_id, thread_id, role, content, provider_meta_json, created_at_ms FROM subagent_transcript_nodes WHERE sub_run_id = ?1 ORDER BY rowid ASC";
        query_all(&*self.open_reader()?, sql, [sub_run_id], map_transcript_row)
    }

    /// Enqueues a durable FIFO steering message for `sub_run_id` with monotonic `seq`.
    pub fn enqueue_subagent_mailbox(
        &self,
        sub_run_id: String,
        sender: SubagentMailboxSender,
        delivery_mode: SubagentMailboxDeliveryMode,
        content: String,
    ) -> BistreResult<SubagentMailboxMessage> {
        let (id, created_at) = (Uuid::now_v7().to_string(), now_unix_ms());
        self.write_tx(move |tx| {
            let q = "SELECT COALESCE(MAX(seq), 0) + 1 FROM subagent_mailbox WHERE sub_run_id = ?1";
            let seq: i64 = query_one(tx, q, [&sub_run_id], |r| r.get(0))?;
            let ins = "INSERT INTO subagent_mailbox (id, sub_run_id, seq, sender, delivery_mode, content, created_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)";
            exec_cached(
                tx,
                ins,
                params![
                    id,
                    sub_run_id,
                    seq,
                    sender.as_str(),
                    delivery_mode.as_str(),
                    content,
                    created_at
                ],
            )?;
            Ok(SubagentMailboxMessage {
                id,
                sub_run_id,
                seq,
                sender,
                delivery_mode,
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
            let q = "SELECT id, sub_run_id, seq, sender, delivery_mode, content, created_at, consumed_at, consumed_by_step FROM subagent_mailbox WHERE sub_run_id = ?1 AND consumed_at IS NULL ORDER BY seq ASC LIMIT 1";
            let Some(mut msg) = query_opt(tx, q, [&sub_run_id], map_mailbox_row)? else {
                return Ok(None);
            };
            let upd = "UPDATE subagent_mailbox SET consumed_at = ?2, consumed_by_step = ?3 WHERE id = ?1";
            exec_cached(tx, upd, params![msg.id, now, step_index])?;
            (msg.consumed_at, msg.consumed_by_step) = (Some(now), Some(step_index));
            Ok(Some(msg))
        })
    }

    /// Updates `provider_meta_json` on the most recent transcript node for `sub_run_id`
    /// (used when stop reconciliation strips unexecuted trailing `tool_calls`).
    pub fn update_last_subagent_transcript_meta(
        &self,
        sub_run_id: String,
        provider_meta_json: Option<String>,
    ) -> BistreResult<()> {
        let sql = "UPDATE subagent_transcript_nodes SET provider_meta_json = ?2 WHERE rowid = (SELECT rowid FROM subagent_transcript_nodes WHERE sub_run_id = ?1 ORDER BY rowid DESC LIMIT 1)";
        self.write_exec(sql, (sub_run_id, provider_meta_json))
            .map(|_| ())
    }

    /// Lists all `worktree_path` values belonging to active, stopped, or conflict-preserved runs
    /// without any row cap so worktree GC never prunes protected worktrees.
    pub fn list_protected_worktree_paths(&self) -> BistreResult<Vec<String>> {
        let sql = "SELECT DISTINCT worktree_path FROM agent_runs WHERE worktree_path IS NOT NULL AND status IN ('running', 'waiting_approval', 'waiting_for_tasks', 'backoff_wait', 'sleep_paused', 'indeterminate_halt', 'stopped', 'review_pending', 'conflict_preserved')";
        query_all(&*self.open_reader()?, sql, [], |row| row.get(0))
    }
}
