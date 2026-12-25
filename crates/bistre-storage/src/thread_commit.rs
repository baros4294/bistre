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
use crate::harness::{AGENT_RUN_SELECT, AgentRunUpdate, map_agent_run_row};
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

pub(crate) fn append_thread_node(tx: &Transaction<'_>, node: &mut NodeRecord) -> BistreResult<()> {
    verify_parent_belongs_to_thread(tx, &node.thread_id, node.parent_id.as_deref())?;
    let dag_parent =
        node.parent_id
            .as_deref()
            .and_then(|pid| match bistre_protocol::NodeId::parse(pid) {
                Ok(id) => Some(id),
                Err(_) => None,
            });
    if node.parent_id.is_none() || dag_parent.is_some() {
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
        dag_node.id.as_str().clone_into(&mut node.id);
        crate::dag::insert_dag_node_in_tx(tx, &dag_node)?;
        crate::dag::upsert_dag_ref_in_tx(
            tx,
            &bistre_protocol::DagRef {
                thread_id: node.thread_id.clone(),
                ref_name: "main".to_owned(),
                head_node_id: dag_node.id,
                updated_at_ms: node.created_at_ms,
            },
        )?;
    } else {
        exec_cached(
            tx,
            "INSERT INTO nodes (id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![
                &node.id,
                &node.thread_id,
                &node.parent_id,
                node.role.as_str(),
                &node.content,
                &node.provider_meta_json,
                node.created_at_ms
            ],
        )?;
        crate::search::sync_node_cjk_insert(tx, tx.last_insert_rowid(), &node.content)?;
    }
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
        && let Some(existing) = crate::query_opt(
            tx,
            &format!("{AGENT_RUN_SELECT} WHERE id = ?1"),
            [run_id],
            map_agent_run_row,
        )?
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
        let (src_parent, src_created_ms, has_children) =
            load_manual_continue_source(tx, src_id, &commit.thread_id)?;
        if !has_children {
            exec_cached(
                tx,
                "UPDATE nodes SET content = ?1, provider_meta_json = ?2 WHERE id = ?3 AND thread_id = ?4",
                params![
                    &node.content,
                    node.provider_meta_json.as_deref(),
                    src_id,
                    &node.thread_id
                ],
            )?;
            crate::search::sync_node_cjk_update_by_id(tx, &node.thread_id, src_id, &node.content)?;
            exec_cached(
                tx,
                "UPDATE threads SET updated_at_ms = ?1 WHERE id = ?2",
                params![now_ms, &node.thread_id],
            )?;
            src_id.clone_into(&mut node.id);
            node.parent_id = src_parent;
            node.created_at_ms = src_created_ms;
            return Ok(node);
        }
    }
    append_thread_node(tx, &mut node)?;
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
