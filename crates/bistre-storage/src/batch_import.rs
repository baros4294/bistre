//! Single-transaction batch importers for chat archives and v2 settings bundles (`D3-05`).

use std::collections::HashMap;

use bistre_protocol::{
    AppSettings, BistreError, BistreResult, CronJobRecord, DagNode, DagRef, DiagnosticKey,
    MemoryEntryRecord, NodeId, NodePayload,
};
pub use bistre_protocol::{
    ImportedNodeInput, ImportedThreadInput, SettingsBundleTxInput, toposort_imported_nodes,
};
use rusqlite::{Transaction, params};
use uuid::Uuid;

use crate::catalog_repo::{normalize_topic, upsert_assistant_on};
use crate::harness::{MemorySourceThreadConflict, upsert_cron_job_on, upsert_memory_entry_on};
use crate::thread_repo::exec_cached;
use crate::{
    DEFAULT_ASSISTANT_ID, DEFAULT_WORKSPACE_ID, KV_APP_SETTINGS_KEY, StorageHandle, clamp_settings,
    now_unix_ms, upsert_kv_meta_on,
};

impl StorageHandle {
    /// Imports all prepared threads and their message DAGs inside a single `BEGIN IMMEDIATE`
    /// transaction so a failure mid-import rolls back every thread cleanly (`D3-05`).
    pub fn import_threads_atomic(&self, threads: Vec<ImportedThreadInput>) -> BistreResult<u32> {
        let now = now_unix_ms();
        let shared = std::sync::Arc::clone(&self.shared);
        self.write_node_change_tx(move |tx| {
            let fts_active = shared.fts_active();
            let mut imported_count = 0_u32;
            for bundle in &threads {
                insert_imported_thread(tx, bundle, now, fts_active)?;
                imported_count = imported_count.saturating_add(1);
            }
            Ok(imported_count)
        })
    }

    /// Applies an entire v2 settings bundle (core settings, `kv_meta`, assistants, projects,
    /// memories, and schedules) inside a single `BEGIN IMMEDIATE` transaction (`D3-05`).
    pub fn import_settings_bundle_atomic(
        &self,
        mut input: SettingsBundleTxInput,
    ) -> BistreResult<AppSettings> {
        clamp_settings(&mut input.settings);
        let encoded_settings = serde_json::to_string(&input.settings).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InternalError, "serialize_settings")
        })?;
        let now = now_unix_ms();
        let shared = std::sync::Arc::clone(&self.shared);
        self.write_node_change_tx(move |tx| {
            upsert_kv_meta_on(tx, KV_APP_SETTINGS_KEY, &encoded_settings)?;
            apply_kv_mutations(tx, &input.kv_sets, &input.kv_deletes)?;
            for asst in &input.assistants {
                upsert_assistant_on(tx, asst, now)?;
            }
            apply_memories(tx, &input.memories, now, shared.fts_active())?;
            apply_cron_jobs(tx, &input.cron_jobs)?;
            Ok(input.settings.clone())
        })
    }
}

fn insert_imported_thread(
    tx: &Transaction<'_>,
    bundle: &ImportedThreadInput,
    now: i64,
    fts_active: bool,
) -> BistreResult<()> {
    let title = if bundle.title.trim().is_empty() {
        "Imported chat"
    } else {
        bundle.title.trim()
    };
    let topic = normalize_topic(if bundle.topic.trim().is_empty() {
        None
    } else {
        Some(bundle.topic.as_str())
    });
    let thread_id = Uuid::now_v7().to_string();
    exec_cached(
        tx,
        "INSERT INTO threads (id, workspace_id, title, mode, topic, assistant_id, is_pinned, active_head_node_id, created_at_ms, updated_at_ms) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, NULL, ?8, ?8)",
        params![
            &thread_id,
            DEFAULT_WORKSPACE_ID,
            title,
            bundle.mode.as_str(),
            topic,
            DEFAULT_ASSISTANT_ID,
            i64::from(bundle.is_pinned),
            now
        ],
    )?;

    let ordered_indices = toposort_imported_nodes(&bundle.nodes)?;
    let mut id_map: HashMap<&str, NodeId> = HashMap::with_capacity(bundle.nodes.len());
    let mut prepared = Vec::with_capacity(ordered_indices.len());
    let mut last_inserted_id: Option<NodeId> = None;
    for idx in ordered_indices {
        let Some(node) = bundle.nodes.get(idx) else {
            continue;
        };
        let mapped_parent: Vec<NodeId> = node
            .parent_old_id
            .as_deref()
            .and_then(|old| id_map.get(old))
            .copied()
            .into_iter()
            .collect();
        let payload = NodePayload::Message {
            role: node.role,
            content: node.content.clone(),
            provider_meta_json: node.provider_meta_json.clone(),
            sub_run_id: None,
            legacy_node_id: Some(Uuid::now_v7().to_string()),
        };
        let (dag_node, payload_json) =
            DagNode::new_with_payload_json(thread_id.clone(), mapped_parent, payload, now)?;
        if !node.old_id.is_empty() {
            id_map.insert(node.old_id.as_str(), dag_node.id);
        }
        last_inserted_id = Some(dag_node.id);
        prepared.push((dag_node, payload_json));
    }
    crate::dag::insert_verified_dag_nodes_batch_in_tx(tx, &prepared, fts_active)?;
    let head_id = bundle
        .active_head_old_id
        .as_deref()
        .and_then(|old| id_map.get(old).copied())
        .or(last_inserted_id);
    if let Some(head) = head_id {
        crate::dag::upsert_dag_ref_in_tx(
            tx,
            &DagRef {
                thread_id: thread_id.clone(),
                ref_name: "main".to_owned(),
                head_node_id: head,
                updated_at_ms: now,
            },
        )?;
        exec_cached(
            tx,
            "UPDATE threads SET active_head_node_id = ?1, updated_at_ms = ?2 WHERE id = ?3",
            params![head.to_hex().as_str(), now, &thread_id],
        )?;
    }
    Ok(())
}

fn apply_kv_mutations(
    tx: &Transaction<'_>,
    sets: &[(String, String)],
    deletes: &[String],
) -> BistreResult<()> {
    for key in deletes {
        exec_cached(tx, "DELETE FROM kv_meta WHERE key = ?1", [key])?;
    }
    for (key, value) in sets {
        if key.trim().is_empty() {
            return Err(BistreError::new(DiagnosticKey::InvalidInput));
        }
        upsert_kv_meta_on(tx, key, value)?;
    }
    Ok(())
}

fn id_or_v7(raw: &str) -> String {
    match raw.trim() {
        "" => Uuid::now_v7().to_string(),
        trimmed => trimmed.to_owned(),
    }
}

fn apply_memories(
    tx: &Transaction<'_>,
    memories: &[MemoryEntryRecord],
    now: i64,
    fts_active: bool,
) -> BistreResult<()> {
    for m in memories.iter().filter(|m| !m.key.trim().is_empty()) {
        let rec = MemoryEntryRecord {
            id: id_or_v7(&m.id),
            scope: m.scope.trim().to_owned(),
            scope_id: m.scope_id.trim().to_owned(),
            key: m.key.trim().to_owned(),
            content: m.content.clone(),
            source_thread_id: None,
            pinned: m.pinned,
            updated_at_ms: now,
        };
        upsert_memory_entry_on(
            tx,
            &rec,
            MemorySourceThreadConflict::PreserveSourceThread,
            fts_active,
        )?;
    }
    Ok(())
}

fn apply_cron_jobs(tx: &Transaction<'_>, jobs: &[CronJobRecord]) -> BistreResult<()> {
    for job in jobs.iter().filter(|j| !j.name.trim().is_empty()) {
        let mut normalized = job.clone();
        normalized.id = id_or_v7(&job.id);
        job.name.trim().clone_into(&mut normalized.name);
        upsert_cron_job_on(tx, &normalized)?;
    }
    Ok(())
}
