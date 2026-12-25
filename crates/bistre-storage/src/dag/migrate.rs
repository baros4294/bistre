//! Idempotent transactional `v24 -> v25` migration consolidating legacy storage silos
//! into the unified Content-Addressed Node DAG (`dag_nodes`, `dag_edges`, `dag_refs`).

use bistre_protocol::dag::migrate::{
    LegacyArtifactRow, LegacyDiffRow, LegacyMessageRow, LegacySiloSnapshot, LegacySubagentRow,
    LegacyToolStepRow, convert_legacy_silos,
};
use bistre_protocol::{BistreResult, DagMigrationReport, NodeKind, NodePayload};
use rusqlite::Transaction;

use crate::durability::exec_batch;
use crate::query_all;

use super::{insert_dag_node_in_tx, upsert_dag_ref_in_tx};

const SCHEMA_V25_DAG_SQL: &str = "CREATE TABLE IF NOT EXISTS dag_nodes (thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE, id TEXT NOT NULL, kind TEXT NOT NULL, payload_json TEXT NOT NULL, legacy_id TEXT, created_at_ms INTEGER NOT NULL, PRIMARY KEY (thread_id, id)); CREATE INDEX IF NOT EXISTS idx_dag_nodes_thread_kind ON dag_nodes (thread_id, kind, created_at_ms ASC); CREATE INDEX IF NOT EXISTS idx_dag_nodes_legacy ON dag_nodes (thread_id, legacy_id) WHERE legacy_id IS NOT NULL; CREATE TABLE IF NOT EXISTS dag_edges (thread_id TEXT NOT NULL, child_id TEXT NOT NULL, parent_id TEXT NOT NULL, ord INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (thread_id, child_id, ord), CHECK (child_id != parent_id), FOREIGN KEY (thread_id, child_id) REFERENCES dag_nodes(thread_id, id) ON DELETE CASCADE, FOREIGN KEY (thread_id, parent_id) REFERENCES dag_nodes(thread_id, id) ON DELETE CASCADE); CREATE INDEX IF NOT EXISTS idx_dag_edges_parent ON dag_edges (thread_id, parent_id); CREATE TABLE IF NOT EXISTS dag_refs (thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE, ref_name TEXT NOT NULL, head_node_id TEXT NOT NULL, updated_at_ms INTEGER NOT NULL, PRIMARY KEY (thread_id, ref_name), FOREIGN KEY (thread_id, head_node_id) REFERENCES dag_nodes(thread_id, id) ON DELETE CASCADE);";

/// Applies the additive, idempotent `v24 -> v25` Node DAG migration inside `tx`.
pub(crate) fn apply_v24_to_v25_tx(tx: &Transaction<'_>) -> BistreResult<()> {
    exec_batch(tx, SCHEMA_V25_DAG_SQL)?;
    migrate_legacy_silos_in_tx(tx).map(|_| ())
}

fn load_legacy_chat_rows(
    tx: &Transaction<'_>,
) -> BistreResult<(Vec<LegacyMessageRow>, Vec<LegacySubagentRow>)> {
    let messages = query_all(
        tx,
        "SELECT id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms FROM nodes WHERE thread_id IN (SELECT id FROM threads) ORDER BY rowid ASC",
        [],
        |r| {
            Ok(LegacyMessageRow {
                id: r.get(0)?,
                thread_id: r.get(1)?,
                parent_id: r.get(2)?,
                role: r.get(3)?,
                content: r.get(4)?,
                provider_meta_json: r.get(5)?,
                created_at_ms: r.get(6)?,
            })
        },
    )?;
    let subagent_nodes = query_all(
        tx,
        "SELECT id, sub_run_id, thread_id, role, content, provider_meta_json, created_at_ms FROM subagent_transcript_nodes WHERE thread_id IN (SELECT id FROM threads) ORDER BY rowid ASC",
        [],
        |r| {
            Ok(LegacySubagentRow {
                id: r.get(0)?,
                sub_run_id: r.get(1)?,
                thread_id: r.get(2)?,
                role: r.get(3)?,
                content: r.get(4)?,
                provider_meta_json: r.get(5)?,
                created_at_ms: r.get(6)?,
            })
        },
    )?;
    Ok((messages, subagent_nodes))
}

fn load_legacy_runtime_rows(
    tx: &Transaction<'_>,
) -> BistreResult<(
    Vec<LegacyDiffRow>,
    Vec<LegacyToolStepRow>,
    Vec<LegacyArtifactRow>,
)> {
    let diffs = query_all(
        tx,
        "SELECT id, thread_id, run_id, node_id, file_path, before_blake3, after_blake3, pre_image_blob, created_at_ms FROM workspace_checkpoints WHERE thread_id IN (SELECT id FROM threads) ORDER BY created_at_ms ASC, rowid ASC",
        [],
        |r| {
            Ok(LegacyDiffRow {
                id: r.get(0)?,
                thread_id: r.get(1)?,
                run_id: r.get(2)?,
                node_id: r.get(3)?,
                file_path: r.get(4)?,
                before_blake3: r.get(5)?,
                after_blake3: r.get(6)?,
                pre_image_blob: r.get(7)?,
                created_at_ms: r.get(8)?,
            })
        },
    )?;
    let tool_steps = query_all(
        tx,
        "SELECT rs.id, ar.thread_id, rs.run_id, rs.step_index, rs.tool_name, rs.risk_tier, rs.idempotency_key, rs.status, rs.input_json, rs.output_json, rs.duration_ms, rs.created_at_ms, rs.completed_at_ms FROM run_steps rs JOIN agent_runs ar ON ar.id = rs.run_id WHERE ar.thread_id IN (SELECT id FROM threads) ORDER BY rs.created_at_ms ASC, rs.rowid ASC",
        [],
        |r| {
            Ok(LegacyToolStepRow {
                id: r.get(0)?,
                thread_id: r.get(1)?,
                run_id: r.get(2)?,
                step_index: r.get(3)?,
                tool_name: r.get(4)?,
                risk_tier: r.get(5)?,
                idempotency_key: r.get(6)?,
                status: r.get(7)?,
                input_json: r.get(8)?,
                output_json: r.get(9)?,
                duration_ms: r.get(10)?,
                created_at_ms: r.get(11)?,
                completed_at_ms: r.get(12)?,
            })
        },
    )?;
    let artifacts = query_all(
        tx,
        "SELECT id, thread_id, node_id, kind, filename, mime_type, byte_len, sha256, storage_rel_path, extracted_text, created_at_ms FROM attachments WHERE thread_id IN (SELECT id FROM threads) ORDER BY created_at_ms ASC, rowid ASC",
        [],
        |r| {
            Ok(LegacyArtifactRow {
                id: r.get(0)?,
                thread_id: r.get(1)?,
                node_id: r.get(2)?,
                kind: r.get(3)?,
                filename: r.get(4)?,
                mime_type: r.get(5)?,
                byte_len: r.get(6)?,
                sha256: r.get(7)?,
                storage_rel_path: r.get(8)?,
                extracted_text: r.get(9)?,
                created_at_ms: r.get(10)?,
            })
        },
    )?;
    Ok((diffs, tool_steps, artifacts))
}

fn load_legacy_snapshot_tx(tx: &Transaction<'_>) -> BistreResult<LegacySiloSnapshot> {
    let (messages, subagent_nodes) = load_legacy_chat_rows(tx)?;
    let (diffs, tool_steps, artifacts) = load_legacy_runtime_rows(tx)?;
    let thread_heads = query_all(
        tx,
        "SELECT id, active_head_node_id, updated_at_ms FROM threads WHERE active_head_node_id IS NOT NULL",
        [],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
    )?;
    let thread_timestamps = query_all(tx, "SELECT id, updated_at_ms FROM threads", [], |r| {
        Ok((r.get(0)?, r.get(1)?))
    })?
    .into_iter()
    .collect();
    let kv_entries = query_all(tx, "SELECT key, value FROM kv_meta", [], |r| {
        Ok((r.get(0)?, r.get(1)?))
    })?;
    let drafts = query_all(
        tx,
        "SELECT thread_id, text, updated_at_ms FROM drafts WHERE thread_id IN (SELECT id FROM threads)",
        [],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
    )?;
    Ok(LegacySiloSnapshot {
        messages,
        thread_heads,
        thread_timestamps,
        subagent_nodes,
        diffs,
        tool_steps,
        artifacts,
        kv_entries,
        drafts,
    })
}

/// Converts all pre-DAG legacy silo rows into `dag_nodes`, `dag_edges`, and `dag_refs`.
/// Re-running on an already-migrated database is idempotent with zero duplicates.
pub(crate) fn migrate_legacy_silos_in_tx(tx: &Transaction<'_>) -> BistreResult<DagMigrationReport> {
    let batch = convert_legacy_silos(load_legacy_snapshot_tx(tx)?)?;
    let mut report = DagMigrationReport::default();
    for (node, legacy_id) in &batch.nodes {
        if insert_dag_node_in_tx(tx, node, legacy_id.as_deref())? {
            match (&node.kind, &node.payload) {
                (
                    NodeKind::Message,
                    NodePayload::Message {
                        sub_run_id: Some(_),
                        ..
                    },
                ) => {
                    report.subagent_messages_migrated += 1;
                }
                (NodeKind::Message, _) => report.messages_migrated += 1,
                (NodeKind::Plan, _) => report.plans_migrated += 1,
                (NodeKind::Diff, _) => report.diffs_migrated += 1,
                (NodeKind::ToolCall, _) => report.tool_calls_migrated += 1,
                (NodeKind::Artifact, _) => report.artifacts_migrated += 1,
                (NodeKind::SessionMeta, _) => report.session_meta_migrated += 1,
                (NodeKind::BranchFold | NodeKind::Unknown, _) => {}
            }
        }
    }
    for dag_ref in &batch.refs {
        upsert_dag_ref_in_tx(tx, dag_ref)?;
        report.refs_updated += 1;
    }
    Ok(report)
}
