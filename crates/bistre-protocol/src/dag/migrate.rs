//! Pure, storage-independent conversion from legacy silo rows into canonical [`DagNode`]s and [`DagRef`]s.

use std::collections::HashMap;

use crate::{BistreResult, NodeRole, ToolRiskTier};

use super::{DagNode, DagRef, NodeId, NodePayload, PlanScope, encode_hex_bytes};

/// Legacy `nodes` row exported from pre-DAG SQLite storage.
#[derive(Debug, Clone)]
pub struct LegacyMessageRow {
    pub id: String,
    pub thread_id: String,
    pub parent_id: Option<String>,
    pub role: String,
    pub content: String,
    pub provider_meta_json: Option<String>,
    pub created_at_ms: i64,
}

/// Legacy `subagent_transcript_nodes` row exported from pre-DAG SQLite storage.
#[derive(Debug, Clone)]
pub struct LegacySubagentRow {
    pub id: String,
    pub sub_run_id: String,
    pub thread_id: String,
    pub role: String,
    pub content: String,
    pub provider_meta_json: Option<String>,
    pub created_at_ms: i64,
}

/// Legacy `workspace_checkpoints` row exported from pre-DAG SQLite storage.
#[derive(Debug, Clone)]
pub struct LegacyDiffRow {
    pub id: String,
    pub thread_id: String,
    pub run_id: Option<String>,
    pub node_id: Option<String>,
    pub file_path: String,
    pub before_blake3: String,
    pub after_blake3: String,
    pub pre_image_blob: Vec<u8>,
    pub created_at_ms: i64,
}

/// Legacy `run_steps` joined with `agent_runs.thread_id`.
#[derive(Debug, Clone)]
pub struct LegacyToolStepRow {
    pub id: String,
    pub thread_id: String,
    pub run_id: String,
    pub step_index: i64,
    pub tool_name: String,
    pub risk_tier: i64,
    pub idempotency_key: String,
    pub status: String,
    pub input_json: String,
    pub output_json: String,
    pub duration_ms: i64,
    pub created_at_ms: i64,
    pub completed_at_ms: Option<i64>,
}

/// Legacy `attachments` row exported from pre-DAG SQLite storage.
#[derive(Debug, Clone)]
pub struct LegacyArtifactRow {
    pub id: String,
    pub thread_id: String,
    pub node_id: Option<String>,
    pub kind: String,
    pub filename: String,
    pub mime_type: String,
    pub byte_len: i64,
    pub sha256: String,
    pub storage_rel_path: String,
    pub extracted_text: String,
    pub created_at_ms: i64,
}

/// Full pre-DAG snapshot loaded from SQLite for pure conversion into DAG nodes and refs.
#[derive(Debug, Default)]
pub struct LegacySiloSnapshot {
    pub messages: Vec<LegacyMessageRow>,
    pub thread_heads: Vec<(String, String, i64)>,
    pub thread_timestamps: HashMap<String, i64>,
    pub subagent_nodes: Vec<LegacySubagentRow>,
    pub diffs: Vec<LegacyDiffRow>,
    pub tool_steps: Vec<LegacyToolStepRow>,
    pub artifacts: Vec<LegacyArtifactRow>,
    pub kv_entries: Vec<(String, String)>,
    pub drafts: Vec<(String, String, i64)>,
}

/// Pure conversion output ready for atomic persistence into `dag_nodes`, `dag_edges`, and `dag_refs`.
#[derive(Debug, Default)]
pub struct ConvertedDagBatch {
    pub nodes: Vec<(DagNode, Option<String>)>,
    pub refs: Vec<DagRef>,
}

const PLAN_AND_META_PREFIXES: [&str; 11] = [
    "thread_todos:",
    "thread_reply_prefill:",
    "thread.last_viewed_rev:",
    "thread_pinned_nodes:",
    "thread_spend_limit:",
    "thread_context_start:",
    "thread_excluded:",
    "thread_masked_tools:",
    "thread_goal:",
    "thread_persistent:",
    "thread_compaction_frontier:",
];

/// Converts a [`LegacySiloSnapshot`] into content-addressed [`DagNode`]s (topologically ordered)
/// and lightweight [`DagRef`] head pointers.
pub fn convert_legacy_silos(snapshot: LegacySiloSnapshot) -> BistreResult<ConvertedDagBatch> {
    let mut batch = ConvertedDagBatch::default();
    let mut node_map: HashMap<(String, String), NodeId> = HashMap::new();

    for m in snapshot.messages {
        let parents = m
            .parent_id
            .and_then(|pid| node_map.get(&(m.thread_id.clone(), pid)).cloned())
            .into_iter()
            .collect();
        let payload = NodePayload::Message {
            role: NodeRole::parse(&m.role),
            content: m.content,
            provider_meta_json: m.provider_meta_json,
            sub_run_id: None,
            legacy_node_id: Some(m.id.clone()),
        };
        let node = DagNode::new(m.thread_id.clone(), parents, payload, m.created_at_ms)?;
        node_map.insert((m.thread_id, m.id.clone()), node.id.clone());
        batch.nodes.push((node, Some(m.id)));
    }
    for (tid, head_legacy, ts) in snapshot.thread_heads {
        if let Some(head_node_id) = node_map.get(&(tid.clone(), head_legacy)).cloned() {
            batch.refs.push(DagRef {
                thread_id: tid,
                ref_name: "main".to_owned(),
                head_node_id,
                updated_at_ms: ts,
            });
        }
    }
    convert_subagents(snapshot.subagent_nodes, &mut batch)?;
    convert_diff_artifact_rows(snapshot.diffs, snapshot.artifacts, &node_map, &mut batch)?;
    convert_tool_steps(snapshot.tool_steps, &mut batch)?;
    convert_plan_meta_rows(
        snapshot.kv_entries,
        snapshot.drafts,
        &snapshot.thread_timestamps,
        &mut batch,
    )?;
    Ok(batch)
}

fn convert_subagents(
    rows: Vec<LegacySubagentRow>,
    batch: &mut ConvertedDagBatch,
) -> BistreResult<()> {
    let mut heads: HashMap<(String, String), (NodeId, i64)> = HashMap::new();
    for r in rows {
        let key = (r.thread_id.clone(), r.sub_run_id.clone());
        let parents = heads
            .get(&key)
            .map(|(p, _)| p.clone())
            .into_iter()
            .collect();
        let payload = NodePayload::Message {
            role: NodeRole::parse(&r.role),
            content: r.content,
            provider_meta_json: r.provider_meta_json,
            sub_run_id: Some(r.sub_run_id),
            legacy_node_id: Some(r.id.clone()),
        };
        let node = DagNode::new(r.thread_id, parents, payload, r.created_at_ms)?;
        heads.insert(key, (node.id.clone(), r.created_at_ms));
        batch.nodes.push((node, Some(r.id)));
    }
    for ((thread_id, sub_run_id), (head_node_id, updated_at_ms)) in heads {
        batch.refs.push(DagRef {
            thread_id,
            ref_name: format!("subagent/{sub_run_id}"),
            head_node_id,
            updated_at_ms,
        });
    }
    Ok(())
}

fn convert_diff_artifact_rows(
    diffs: Vec<LegacyDiffRow>,
    artifacts: Vec<LegacyArtifactRow>,
    node_map: &HashMap<(String, String), NodeId>,
    batch: &mut ConvertedDagBatch,
) -> BistreResult<()> {
    for d in diffs {
        let parents = d
            .node_id
            .and_then(|nid| node_map.get(&(d.thread_id.clone(), nid)).cloned())
            .into_iter()
            .collect();
        let payload = NodePayload::Diff {
            file_path: d.file_path,
            before_blake3: d.before_blake3,
            after_blake3: d.after_blake3,
            pre_image_hex: encode_hex_bytes(&d.pre_image_blob),
            run_id: d.run_id,
            legacy_checkpoint_id: Some(d.id.clone()),
        };
        let node = DagNode::new(d.thread_id, parents, payload, d.created_at_ms)?;
        batch.nodes.push((node, Some(d.id)));
    }
    for a in artifacts {
        let parents = a
            .node_id
            .and_then(|nid| node_map.get(&(a.thread_id.clone(), nid)).cloned())
            .into_iter()
            .collect();
        let payload = NodePayload::Artifact {
            artifact_kind: a.kind,
            filename: a.filename,
            mime_type: a.mime_type,
            byte_len: u64::try_from(a.byte_len).unwrap_or(0),
            sha256: a.sha256,
            storage_rel_path: a.storage_rel_path,
            extracted_text: a.extracted_text,
            legacy_attachment_id: Some(a.id.clone()),
        };
        let node = DagNode::new(a.thread_id, parents, payload, a.created_at_ms)?;
        batch.nodes.push((node, Some(a.id)));
    }
    Ok(())
}

fn convert_tool_steps(
    steps: Vec<LegacyToolStepRow>,
    batch: &mut ConvertedDagBatch,
) -> BistreResult<()> {
    let mut prev_by_run: HashMap<String, NodeId> = HashMap::new();
    for s in steps {
        let parents = prev_by_run.get(&s.run_id).cloned().into_iter().collect();
        let payload = NodePayload::ToolCall {
            run_id: s.run_id.clone(),
            step_index: u32::try_from(s.step_index).unwrap_or(0),
            tool_name: s.tool_name,
            risk_tier: ToolRiskTier::from_u8(u8::try_from(s.risk_tier).unwrap_or(3)),
            idempotency_key: s.idempotency_key,
            status: s.status,
            input_json: s.input_json,
            output_json: s.output_json,
            duration_ms: s.duration_ms,
            completed_at_ms: s.completed_at_ms,
            legacy_step_id: Some(s.id.clone()),
        };
        let node = DagNode::new(s.thread_id, parents, payload, s.created_at_ms)?;
        prev_by_run.insert(s.run_id, node.id.clone());
        batch.nodes.push((node, Some(s.id)));
    }
    Ok(())
}

fn convert_plan_meta_rows(
    kvs: Vec<(String, String)>,
    drafts: Vec<(String, String, i64)>,
    thread_timestamps: &HashMap<String, i64>,
    batch: &mut ConvertedDagBatch,
) -> BistreResult<()> {
    for (k, v) in kvs {
        let Some((prefix, tid)) = PLAN_AND_META_PREFIXES
            .iter()
            .find_map(|p| k.strip_prefix(p).map(|tid| (*p, tid)))
        else {
            continue;
        };
        let Some(&ts) = thread_timestamps.get(tid) else {
            continue;
        };
        let payload = match prefix {
            "thread_goal:" => NodePayload::Plan {
                scope: PlanScope::Goal,
                title: "thread_goal".to_owned(),
                status: "migrated".to_owned(),
                body_json: v,
            },
            "thread_todos:" => NodePayload::Plan {
                scope: PlanScope::Todos,
                title: "thread_todos".to_owned(),
                status: "migrated".to_owned(),
                body_json: v,
            },
            _ => NodePayload::SessionMeta {
                key: prefix.to_owned(),
                value: v,
            },
        };
        let node = DagNode::new(tid.to_owned(), vec![], payload, ts)?;
        batch.nodes.push((node, None));
    }
    for (tid, text, ts) in drafts {
        let payload = NodePayload::SessionMeta {
            key: "draft".to_owned(),
            value: text,
        };
        let node = DagNode::new(tid, vec![], payload, ts.max(0))?;
        batch.nodes.push((node, None));
    }
    Ok(())
}
