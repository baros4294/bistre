//! Single-transaction assistant turn commit and manual-continue WAL-clear helpers (`PM-P0-8`, `PM-P1-10`).
//!
//! Guarantees that committing an assistant reply (or updating/branching an interrupted turn on
//! manual Continue) and clearing its staged `agent_run_chunks` rows happen atomically inside ONE
//! `BEGIN IMMEDIATE` transaction so a crash can never duplicate committed text with stale WAL chunks.

use bistre_protocol::{
    AgentRunRecord, BistreError, BistreResult, DiagnosticKey, EngineEvent, MoneyMicros, NodeRecord,
    NodeRole, RunStatus, SpendPurpose,
};
use rusqlite::{Transaction, params};
use uuid::Uuid;

use crate::StorageHandle;
use crate::durability::map_sqlite_err;
use crate::harness::{AGENT_RUN_SELECT, AgentRunUpdate, map_agent_run_row};
use crate::harness_recovery::{apply_agent_run_patch, write_agent_run_update};
use crate::thread_repo::exec_cached;
use crate::tool_commit::{append_event_log_on, publish_cursor_event, serialize_stripped_event};
use crate::wallet_repo::{record_wallet_entry_on_conn, settle_wallet_reservation_on_tx};

pub(crate) fn verify_parent_belongs_to_thread(
    tx: &Transaction<'_>,
    thread_id: &str,
    parent_id: Option<&str>,
) -> BistreResult<()> {
    let Some(pid) = parent_id else {
        return Ok(());
    };
    let parent_thread: Option<String> = crate::query_opt(
        tx,
        "SELECT thread_id FROM nodes WHERE id = ?1",
        [pid],
        |r| r.get(0),
    )?;
    if parent_thread.as_deref() != Some(thread_id) {
        return Err(BistreError::new(DiagnosticKey::StorageParentThreadMismatch));
    }
    Ok(())
}

pub(crate) fn insert_node_and_advance_head(
    tx: &Transaction<'_>,
    node: &NodeRecord,
) -> BistreResult<()> {
    verify_parent_belongs_to_thread(tx, &node.thread_id, node.parent_id.as_deref())?;
    tx.execute(
        "INSERT INTO nodes (id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
        params![
            &node.id,
            &node.thread_id,
            &node.parent_id,
            node.role.as_str(),
            &node.content,
            &node.provider_meta_json,
            node.created_at_ms,
        ],
    )
    .map_err(map_sqlite_err)?;
    crate::schema_v22::sync_node_cjk_insert(tx, tx.last_insert_rowid(), &node.content)?;
    let updated = tx
        .execute(
            "UPDATE threads SET active_head_node_id = ?1, updated_at_ms = ?2 WHERE id = ?3",
            params![&node.id, node.created_at_ms, &node.thread_id],
        )
        .map_err(map_sqlite_err)?;
    if updated == 0 {
        return Err(BistreError::new(DiagnosticKey::StorageNotFound));
    }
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
    exec_cached(
        tx,
        "UPDATE nodes SET content = ?1, provider_meta_json = ?2 WHERE id = ?3 AND thread_id = ?4",
        params![content, provider_meta_json, id, thread_id],
    )?;
    crate::schema_v22::sync_node_cjk_update_by_id(tx, thread_id, id, content)?;
    exec_cached(
        tx,
        "UPDATE threads SET updated_at_ms = ?1 WHERE id = ?2",
        params![updated_at_ms, thread_id],
    )?;
    Ok(())
}

fn load_manual_continue_source(
    tx: &Transaction<'_>,
    source_node_id: &str,
    thread_id: &str,
) -> BistreResult<(Option<String>, i64, bool)> {
    let source_row: (Option<String>, String, i64) = crate::query_opt(
        tx,
        "SELECT parent_id, role, created_at_ms FROM nodes WHERE id = ?1 AND thread_id = ?2",
        params![source_node_id, thread_id],
        |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
    )?
    .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
    if NodeRole::parse(&source_row.1) != NodeRole::Assistant {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "not_an_assistant_node",
        ));
    }
    let has_children = crate::durability::query_exists(
        tx,
        "SELECT EXISTS(SELECT 1 FROM nodes WHERE parent_id = ?1 LIMIT 1)",
        source_node_id,
    )?;
    Ok((source_row.0, source_row.2, has_children))
}

/// Terminal `agent_runs` state update executed inside the atomic turn-commit transaction.
#[derive(Debug, Clone)]
pub struct AtomicRunCompletion {
    pub status: RunStatus,
    pub step_index: u32,
    pub cost_micros: MoneyMicros,
    pub error_key: Option<String>,
}

/// Wallet spend settlement executed inside the atomic turn-commit transaction.
#[derive(Debug, Clone)]
pub enum AtomicWalletSettlement {
    /// Settles an existing `reserved` row with exact usage and request-id deduplication.
    SettleReservation {
        reservation_id: String,
        request_id: Option<String>,
        cost: MoneyMicros,
        input_tokens: u64,
        output_tokens: u64,
        status: String,
    },
    /// Records a direct ledger entry when no reservation was held (e.g., loopback/free models).
    RecordEntry {
        thread_id: Option<String>,
        provider_id: String,
        model_id: String,
        cost: MoneyMicros,
        input_tokens: u64,
        output_tokens: u64,
        status: String,
        purpose: SpendPurpose,
    },
}

/// Optional run-completion, wallet-settlement, and event-log work folded into the turn commit TX.
#[derive(Debug, Clone, Default)]
pub struct AtomicTurnFinalization {
    pub run_completion: Option<AtomicRunCompletion>,
    pub wallet_settlement: Option<AtomicWalletSettlement>,
    pub log_events: bool,
}

/// Result of a unified atomic assistant turn commit.
#[derive(Debug, Clone)]
pub struct AtomicCommitResult {
    pub node: NodeRecord,
    pub run: Option<AgentRunRecord>,
}

/// Owned payload for [`StorageHandle::commit_assistant_turn_atomic`].
/// When `source_node_id` is `Some`, executes manual-continue in-place update or sibling branch.
#[derive(Debug, Clone)]
pub struct AtomicAssistantCommit {
    pub run_id: String,
    pub thread_id: String,
    pub parent_id: Option<String>,
    pub source_node_id: Option<String>,
    pub content: String,
    pub provider_meta_json: Option<String>,
    pub created_at_ms: i64,
    pub finalization: AtomicTurnFinalization,
}

fn apply_run_completion_tx(
    tx: &Transaction<'_>,
    run_id: &str,
    rc: &AtomicRunCompletion,
    now_ms: i64,
) -> BistreResult<Option<AgentRunRecord>> {
    let Some(existing) = crate::query_opt(
        tx,
        &format!("{AGENT_RUN_SELECT} WHERE id = ?1"),
        [run_id],
        map_agent_run_row,
    )?
    else {
        return Ok(None);
    };
    let patch = AgentRunUpdate {
        status: Some(rc.status),
        step_index: Some(rc.step_index),
        partial_text_buffer: Some(String::new()),
        cost_micros: Some(rc.cost_micros),
        error_key: Some(rc.error_key.clone()),
        ..AgentRunUpdate::default()
    };
    let updated = apply_agent_run_patch(existing, patch, now_ms);
    write_agent_run_update(tx, &updated, true, false)?;
    Ok(Some(updated))
}

fn apply_wallet_settlement_tx(
    tx: &Transaction<'_>,
    settlement: &AtomicWalletSettlement,
    now_ms: i64,
) -> BistreResult<()> {
    match settlement {
        AtomicWalletSettlement::SettleReservation {
            reservation_id,
            request_id,
            cost,
            input_tokens,
            output_tokens,
            status,
        } => settle_wallet_reservation_on_tx(
            tx,
            reservation_id,
            request_id.as_deref(),
            *cost,
            *input_tokens,
            *output_tokens,
            status,
        ),
        AtomicWalletSettlement::RecordEntry {
            thread_id,
            provider_id,
            model_id,
            cost,
            input_tokens,
            output_tokens,
            status,
            purpose,
        } => record_wallet_entry_on_conn(
            tx,
            thread_id.as_deref(),
            provider_id,
            model_id,
            *cost,
            *input_tokens,
            *output_tokens,
            status,
            *purpose,
            now_ms,
        ),
    }
}

type FinalizeTxOutcome = (Option<AgentRunRecord>, Vec<(u64, EngineEvent)>);

fn finalize_turn_in_tx(
    tx: &Transaction<'_>,
    run_id: &str,
    node: &NodeRecord,
    fin: &AtomicTurnFinalization,
    now_ms: i64,
) -> BistreResult<FinalizeTxOutcome> {
    exec_cached(
        tx,
        "DELETE FROM agent_run_chunks WHERE run_id = ?1",
        [run_id],
    )?;
    let updated_run = fin
        .run_completion
        .as_ref()
        .map(|rc| apply_run_completion_tx(tx, run_id, rc, now_ms))
        .transpose()?
        .flatten();
    if let Some(ws) = fin.wallet_settlement.as_ref() {
        apply_wallet_settlement_tx(tx, ws, now_ms)?;
    }
    let mut logged = Vec::new();
    if fin.log_events {
        let events = [
            Some(EngineEvent::NodeCommitted { node: node.clone() }),
            updated_run
                .clone()
                .map(|run| EngineEvent::RunStateChanged { run }),
        ];
        for ev in events.into_iter().flatten() {
            let json = serialize_stripped_event(&ev)?;
            let cursor = append_event_log_on(tx, Some(&node.thread_id), &json, now_ms)?;
            logged.push((cursor, ev));
        }
    }
    crate::fail_point_bail!("turn_commit_before_commit");
    Ok((updated_run, logged))
}

fn persist_turn_node(
    tx: &Transaction<'_>,
    commit: &AtomicAssistantCommit,
    new_id: String,
) -> BistreResult<NodeRecord> {
    let now_ms = commit.created_at_ms;
    let (id, parent_id, created_at_ms, should_insert) =
        if let Some(source_node_id) = commit.source_node_id.as_deref() {
            let (source_parent, source_created_ms, has_children) =
                load_manual_continue_source(tx, source_node_id, &commit.thread_id)?;
            if has_children {
                (new_id, commit.parent_id.clone(), now_ms, true)
            } else {
                update_assistant_node_in_place(
                    tx,
                    source_node_id,
                    &commit.thread_id,
                    &commit.content,
                    commit.provider_meta_json.as_deref(),
                    now_ms,
                )?;
                (
                    source_node_id.to_owned(),
                    source_parent,
                    source_created_ms,
                    false,
                )
            }
        } else {
            (new_id, commit.parent_id.clone(), now_ms, true)
        };
    let node = NodeRecord {
        id,
        thread_id: commit.thread_id.clone(),
        parent_id,
        role: NodeRole::Assistant,
        content: commit.content.clone(),
        provider_meta_json: commit.provider_meta_json.clone(),
        created_at_ms,
    };
    if should_insert {
        insert_node_and_advance_head(tx, &node)?;
    }
    Ok(node)
}

impl StorageHandle {
    /// Atomically commits an assistant turn (or manual `Continue` update/sibling when
    /// `source_node_id` is `Some`), clears staged `agent_run_chunks`, and optionally updates
    /// `agent_runs`, settles wallet spend, and logs events in ONE `BEGIN IMMEDIATE` transaction.
    pub fn commit_assistant_turn_atomic(
        &self,
        commit: AtomicAssistantCommit,
    ) -> BistreResult<AtomicCommitResult> {
        if commit.source_node_id.is_some()
            && commit
                .parent_id
                .as_deref()
                .is_none_or(|p| p.trim().is_empty())
        {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "empty_parent_id",
            ));
        }
        let now_ms = commit.created_at_ms;
        let thread_id = commit.thread_id.clone();
        let new_id = Uuid::now_v7().to_string();
        let (result, logged) = self.write_node_change_tx(move |tx| {
            let node = persist_turn_node(tx, &commit, new_id.clone())?;
            let (run, logged) =
                finalize_turn_in_tx(tx, &commit.run_id, &node, &commit.finalization, now_ms)?;
            Ok((AtomicCommitResult { node, run }, logged))
        })?;
        for (cursor, ev) in logged {
            publish_cursor_event(
                &self.latest_cursor,
                &self.event_ring,
                cursor,
                Some(thread_id.clone()),
                ev,
                now_ms,
            );
        }
        crate::fail_point_bail!("turn_commit_after_commit");
        Ok(result)
    }
}
