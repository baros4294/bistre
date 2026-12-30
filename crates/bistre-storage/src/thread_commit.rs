//! Single-transaction assistant turn commit and manual-continue WAL-clear helpers (`PM-P0-8`, `PM-P1-10`).
//!
//! Guarantees that committing an assistant reply (or updating/branching an interrupted turn on
//! manual Continue) and clearing its staged `agent_run_chunks` rows happen atomically inside ONE
//! `BEGIN IMMEDIATE` transaction so a crash can never duplicate committed text with stale WAL chunks.

use bistre_protocol::{
    AgentRunRecord, BistreError, BistreResult, DiagnosticKey, EngineEvent, NodeRecord, NodeRole,
};
use rusqlite::{Transaction, params};
use uuid::Uuid;

use crate::StorageHandle;
use crate::harness::{AGENT_RUN_BY_ID_SQL, AgentRunUpdate, map_agent_run_row};
use crate::harness_recovery::{apply_agent_run_patch, write_agent_run_update};
use crate::thread_repo::exec_cached;
use crate::tool_commit::{append_event_log_on, publish_cursor_event, serialize_stripped_event};
use crate::wallet_repo::apply_wallet_settlement_on_conn;

pub(crate) fn verify_parent_belongs_to_thread(
    tx: &Transaction<'_>,
    thread_id: &str,
    parent_id: Option<&str>,
) -> BistreResult<()> {
    let Some(pid) = parent_id else {
        return Ok(());
    };
    let exists = crate::query_opt(
        tx,
        "SELECT 1 FROM nodes WHERE thread_id = ?1 AND id = ?2",
        params![thread_id, pid],
        |_| Ok(()),
    )?
    .is_some();
    if !exists {
        return Err(BistreError::new(DiagnosticKey::StorageParentThreadMismatch));
    }
    Ok(())
}

pub(crate) fn append_thread_node(
    tx: &Transaction<'_>,
    node: &mut NodeRecord,
    fts_active: bool,
) -> BistreResult<()> {
    verify_parent_belongs_to_thread(tx, &node.thread_id, node.parent_id.as_deref())?;
    let dag_parent = node
        .parent_id
        .as_deref()
        .map(bistre_protocol::NodeId::parse)
        .transpose()?;
    let parents: Vec<bistre_protocol::NodeId> = dag_parent.into_iter().collect();
    let payload = bistre_protocol::NodePayload::Message {
        role: node.role,
        content: node.content.clone(),
        provider_meta_json: node.provider_meta_json.clone(),
        sub_run_id: None,
        legacy_node_id: Some(node.id.clone()),
    };
    let dag_node = bistre_protocol::DagNode::new(
        node.thread_id.clone(),
        parents,
        payload,
        node.created_at_ms,
    )?;
    dag_node.id.to_hex().as_str().clone_into(&mut node.id);
    crate::dag::insert_dag_node_in_tx(tx, &dag_node, fts_active)?;
    crate::dag::upsert_dag_ref_in_tx(
        tx,
        &bistre_protocol::DagRef {
            thread_id: node.thread_id.clone(),
            ref_name: "main".to_owned(),
            head_node_id: dag_node.id,
            updated_at_ms: node.created_at_ms,
        },
    )?;
    if exec_cached(
        tx,
        "UPDATE threads SET active_head_node_id = ?1, updated_at_ms = ?2 WHERE id = ?3",
        params![&node.id, node.created_at_ms, &node.thread_id],
    )? == 0
    {
        return Err(BistreError::new(DiagnosticKey::StorageNotFound));
    }
    Ok(())
}

fn verify_manual_continue_source(
    tx: &Transaction<'_>,
    source_node_id: &str,
    thread_id: &str,
) -> BistreResult<()> {
    let role_raw: String = crate::query_opt(
        tx,
        "SELECT role FROM nodes WHERE id = ?1 AND thread_id = ?2",
        params![source_node_id, thread_id],
        |row| row.get(0),
    )?
    .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
    if NodeRole::try_parse(&role_raw) != Some(NodeRole::Assistant) {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "not_an_assistant_node",
        ));
    }
    Ok(())
}

pub use bistre_protocol::storage_dto::{
    AtomicAssistantCommit, AtomicCommitResult, AtomicRunCompletion, AtomicTurnFinalization,
    AtomicWalletSettlement,
};

type FinalizeOutcome = (Option<AgentRunRecord>, Vec<(u64, EngineEvent)>);

fn finalize_turn_in_tx(
    tx: &Transaction<'_>,
    run_id: &str,
    node: &NodeRecord,
    fin: &AtomicTurnFinalization,
    now_ms: i64,
) -> BistreResult<FinalizeOutcome> {
    exec_cached(
        tx,
        "DELETE FROM agent_run_chunks WHERE run_id = ?1",
        [run_id],
    )?;
    let mut updated_run = None;
    if let Some(rc) = fin.run_completion.as_ref()
        && let Some(existing) =
            crate::query_opt(tx, AGENT_RUN_BY_ID_SQL, [run_id], map_agent_run_row)?
    {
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
        updated_run = Some(updated);
    }
    if let Some(ws) = fin.wallet_settlement.as_ref() {
        apply_wallet_settlement_on_conn(tx, ws, now_ms)?;
    }
    let mut logged = Vec::new();
    if fin.log_events {
        for ev in [
            Some(EngineEvent::NodeCommitted { node: node.clone() }),
            updated_run
                .clone()
                .map(|run| EngineEvent::RunStateChanged { run }),
        ]
        .into_iter()
        .flatten()
        {
            let json = serialize_stripped_event(&ev)?;
            logged.push((
                append_event_log_on(tx, Some(&node.thread_id), &json, now_ms)?,
                ev,
            ));
        }
    }
    crate::fail_point_bail!("turn_commit_before_commit");
    Ok((updated_run, logged))
}

fn persist_turn_node(
    tx: &Transaction<'_>,
    commit: &AtomicAssistantCommit,
    new_id: String,
    fts_active: bool,
) -> BistreResult<NodeRecord> {
    let now_ms = commit.created_at_ms;
    let mut node = NodeRecord {
        id: new_id,
        thread_id: commit.thread_id.clone(),
        parent_id: commit.parent_id.clone(),
        role: NodeRole::Assistant,
        content: commit.content.clone(),
        provider_meta_json: commit.provider_meta_json.clone(),
        created_at_ms: now_ms,
    };
    if let Some(src_id) = commit.source_node_id.as_deref() {
        verify_manual_continue_source(tx, src_id, &commit.thread_id)?;
    }
    append_thread_node(tx, &mut node, fts_active)?;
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
        let missing_parent = commit
            .parent_id
            .as_deref()
            .is_none_or(|p| p.trim().is_empty());
        if commit.source_node_id.is_some() && missing_parent {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "empty_parent_id",
            ));
        }
        let (now_ms, thread_id, new_id) = (
            commit.created_at_ms,
            commit.thread_id.clone(),
            Uuid::now_v7().to_string(),
        );
        let shared = std::sync::Arc::clone(&self.shared);
        let result = self.write_node_change(move |conn| {
            let fts_active = shared.fts_active();
            let (result, logged) = crate::run_tx(conn, |tx| {
                let node = persist_turn_node(tx, &commit, new_id.clone(), fts_active)?;
                let (run, logged) =
                    finalize_turn_in_tx(tx, &commit.run_id, &node, &commit.finalization, now_ms)?;
                let node_cursor = logged.iter().find_map(|(cur, ev)| {
                    matches!(ev, EngineEvent::NodeCommitted { .. }).then_some(*cur)
                });
                let run_cursor = logged.iter().find_map(|(cur, ev)| {
                    matches!(ev, EngineEvent::RunStateChanged { .. }).then_some(*cur)
                });
                Ok((
                    AtomicCommitResult {
                        node,
                        run,
                        node_cursor,
                        run_cursor,
                    },
                    logged,
                ))
            })?;
            for (cursor, ev) in logged {
                publish_cursor_event(
                    &shared.latest_cursor,
                    &shared.event_ring,
                    cursor,
                    Some(thread_id.clone()),
                    &ev,
                    now_ms,
                );
            }
            Ok(result)
        })?;
        crate::fail_point_bail!("turn_commit_after_commit");
        Ok(result)
    }
}
