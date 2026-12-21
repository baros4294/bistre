//! Single-transaction batch importers for chat archives and v2 settings bundles (`D3-05`).

use std::collections::{HashMap, VecDeque};

use bistre_protocol::{
    AppSettings, AssistantRecord, BistreError, BistreResult, CronJobRecord, DiagnosticKey,
    MemoryEntryRecord, NodeRole, ProjectRecord, ThreadMode,
};
use rusqlite::{Transaction, params};
use uuid::Uuid;

use crate::catalog_repo::{normalize_topic, upsert_assistant_on};
use crate::harness::{MemorySourceThreadConflict, upsert_cron_job_on, upsert_memory_entry_on};
use crate::project_repo::upsert_workspace_on;
use crate::{
    DEFAULT_ASSISTANT_ID, DEFAULT_WORKSPACE_ID, KV_APP_SETTINGS_KEY, StorageHandle, clamp_settings,
    map_sqlite_err, now_unix_ms, upsert_kv_meta_on,
};

/// One message node prepared for transactional archive import.
#[derive(Debug, Clone)]
pub struct ImportedNodeInput {
    pub old_id: String,
    pub parent_old_id: Option<String>,
    pub role: NodeRole,
    pub content: String,
    pub provider_meta_json: Option<String>,
}

/// One thread prepared for transactional archive import.
#[derive(Debug, Clone)]
pub struct ImportedThreadInput {
    pub title: String,
    pub mode: ThreadMode,
    pub topic: String,
    pub is_pinned: bool,
    pub active_head_old_id: Option<String>,
    pub nodes: Vec<ImportedNodeInput>,
}

/// Topologically orders imported DAG nodes by `parent_old_id` (Kahn's algorithm, `O(N)`) so
/// parents always insert before children regardless of JSON ordering, rejecting cycles cleanly.
fn toposort_imported_nodes(nodes: &[ImportedNodeInput]) -> BistreResult<Vec<usize>> {
    let mut index_by_id: HashMap<&str, usize> = HashMap::with_capacity(nodes.len());
    for (idx, node) in nodes.iter().enumerate() {
        if !node.old_id.is_empty() && index_by_id.insert(node.old_id.as_str(), idx).is_some() {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "import_duplicate_node_id",
            ));
        }
    }
    let mut children: Vec<Vec<usize>> = vec![Vec::new(); nodes.len()];
    let mut in_degree: Vec<usize> = vec![0; nodes.len()];
    for (idx, node) in nodes.iter().enumerate() {
        let Some(pid) = node.parent_old_id.as_deref().filter(|s| !s.is_empty()) else {
            continue;
        };
        if !node.old_id.is_empty() && pid == node.old_id {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "import_node_cycle",
            ));
        }
        if let Some(&parent_idx) = index_by_id.get(pid) {
            if let Some(list) = children.get_mut(parent_idx) {
                list.push(idx);
            }
            if let Some(deg) = in_degree.get_mut(idx) {
                *deg = deg.saturating_add(1);
            }
        }
    }
    let mut ready: VecDeque<usize> = in_degree
        .iter()
        .enumerate()
        .filter_map(|(idx, &deg)| (deg == 0).then_some(idx))
        .collect();
    let mut ordered = Vec::with_capacity(nodes.len());
    while let Some(u) = ready.pop_front() {
        ordered.push(u);
        if let Some(next_list) = children.get(u) {
            for &v in next_list {
                if let Some(deg) = in_degree.get_mut(v) {
                    *deg = deg.saturating_sub(1);
                    if *deg == 0 {
                        ready.push_back(v);
                    }
                }
            }
        }
    }
    if ordered.len() != nodes.len() {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "import_node_cycle",
        ));
    }
    Ok(ordered)
}

/// Complete SQLite mutation set for an atomic v2 settings bundle import (`D3-05`).
#[derive(Debug, Clone)]
pub struct SettingsBundleTxInput {
    pub settings: AppSettings,
    pub kv_sets: Vec<(String, String)>,
    pub kv_deletes: Vec<String>,
    pub assistants: Vec<AssistantRecord>,
    pub projects: Vec<ProjectRecord>,
    pub memories: Vec<MemoryEntryRecord>,
    pub cron_jobs: Vec<CronJobRecord>,
}

impl StorageHandle {
    /// Imports all prepared threads and their message DAGs inside a single `BEGIN IMMEDIATE`
    /// transaction so a failure mid-import rolls back every thread cleanly (`D3-05`).
    pub fn import_threads_atomic(&self, threads: Vec<ImportedThreadInput>) -> BistreResult<u32> {
        let now = now_unix_ms();
        self.write_node_change(move |conn| {
            let tx = conn
                .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
                .map_err(map_sqlite_err)?;
            let mut imported_count = 0_u32;
            for bundle in &threads {
                insert_imported_thread(&tx, bundle, now)?;
                imported_count = imported_count.saturating_add(1);
            }
            tx.commit().map_err(map_sqlite_err)?;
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
        self.write(move |conn| {
            let tx = conn
                .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
                .map_err(map_sqlite_err)?;
            upsert_kv_meta_on(&tx, KV_APP_SETTINGS_KEY, &encoded_settings)?;
            apply_kv_mutations(&tx, &input.kv_sets, &input.kv_deletes)?;
            apply_assistants(&tx, &input.assistants, now)?;
            apply_projects(&tx, &input.projects, now)?;
            apply_memories(&tx, &input.memories, now)?;
            apply_cron_jobs(&tx, &input.cron_jobs)?;
            tx.commit().map_err(map_sqlite_err)?;
            Ok(input.settings)
        })
    }
}

fn insert_imported_thread(
    tx: &Transaction<'_>,
    bundle: &ImportedThreadInput,
    now: i64,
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
    tx.execute(
        "INSERT INTO threads (id, workspace_id, title, mode, topic, assistant_id, is_pinned,
             active_head_node_id, created_at_ms, updated_at_ms)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, NULL, ?8, ?8)",
        params![
            &thread_id,
            DEFAULT_WORKSPACE_ID,
            title,
            bundle.mode.as_str(),
            topic,
            DEFAULT_ASSISTANT_ID,
            i64::from(bundle.is_pinned),
            now,
        ],
    )
    .map_err(map_sqlite_err)?;

    let ordered_indices = toposort_imported_nodes(&bundle.nodes)?;
    let mut id_map: HashMap<&str, String> = HashMap::with_capacity(bundle.nodes.len());
    let mut last_inserted_id: Option<String> = None;
    for idx in ordered_indices {
        let Some(node) = bundle.nodes.get(idx) else {
            continue;
        };
        let new_id = Uuid::now_v7().to_string();
        let mapped_parent = node
            .parent_old_id
            .as_deref()
            .and_then(|old| id_map.get(old))
            .cloned();
        tx.execute(
            "INSERT INTO nodes (id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![
                &new_id,
                &thread_id,
                mapped_parent,
                node.role.as_str(),
                &node.content,
                node.provider_meta_json.as_deref(),
                now,
            ],
        )
        .map_err(map_sqlite_err)?;
        if !node.old_id.is_empty() {
            id_map.insert(node.old_id.as_str(), new_id.clone());
        }
        last_inserted_id = Some(new_id);
    }
    let head_id = bundle
        .active_head_old_id
        .as_deref()
        .and_then(|old| id_map.get(old).cloned())
        .or(last_inserted_id);
    if let Some(head) = head_id {
        tx.execute(
            "UPDATE threads SET active_head_node_id = ?1, updated_at_ms = ?2 WHERE id = ?3",
            params![head, now, &thread_id],
        )
        .map_err(map_sqlite_err)?;
    }
    Ok(())
}

fn apply_kv_mutations(
    tx: &Transaction<'_>,
    sets: &[(String, String)],
    deletes: &[String],
) -> BistreResult<()> {
    for key in deletes {
        tx.execute("DELETE FROM kv_meta WHERE key = ?1", [key])
            .map_err(map_sqlite_err)?;
    }
    for (key, value) in sets {
        if key.trim().is_empty() {
            return Err(BistreError::new(DiagnosticKey::InvalidInput));
        }
        upsert_kv_meta_on(tx, key, value)?;
    }
    Ok(())
}

fn apply_assistants(
    tx: &Transaction<'_>,
    assistants: &[AssistantRecord],
    now: i64,
) -> BistreResult<()> {
    for asst in assistants {
        upsert_assistant_on(tx, asst, now)?;
    }
    Ok(())
}

fn apply_projects(tx: &Transaction<'_>, projects: &[ProjectRecord], now: i64) -> BistreResult<()> {
    for proj in projects {
        if proj.name.trim().is_empty() || proj.id == DEFAULT_WORKSPACE_ID {
            continue;
        }
        let id = if proj.id.trim().is_empty() {
            Uuid::now_v7().to_string()
        } else {
            proj.id.trim().to_owned()
        };
        let created = if proj.created_at_ms > 0 {
            proj.created_at_ms
        } else {
            now
        };
        upsert_workspace_on(tx, &id, proj.name.trim(), None, &proj.instructions, created)?;
    }
    Ok(())
}

fn apply_memories(
    tx: &Transaction<'_>,
    memories: &[MemoryEntryRecord],
    now: i64,
) -> BistreResult<()> {
    for mem in memories {
        if mem.key.trim().is_empty() {
            continue;
        }
        let id = if mem.id.trim().is_empty() {
            Uuid::now_v7().to_string()
        } else {
            mem.id.trim().to_owned()
        };
        let normalized = MemoryEntryRecord {
            id,
            scope: mem.scope.trim().to_owned(),
            scope_id: mem.scope_id.trim().to_owned(),
            key: mem.key.trim().to_owned(),
            content: mem.content.clone(),
            source_thread_id: None,
            pinned: mem.pinned,
            updated_at_ms: now,
        };
        upsert_memory_entry_on(
            tx,
            &normalized,
            MemorySourceThreadConflict::PreserveSourceThread,
        )?;
    }
    Ok(())
}

fn apply_cron_jobs(tx: &Transaction<'_>, jobs: &[CronJobRecord]) -> BistreResult<()> {
    for job in jobs {
        if job.name.trim().is_empty() {
            continue;
        }
        let id = if job.id.trim().is_empty() {
            Uuid::now_v7().to_string()
        } else {
            job.id.trim().to_owned()
        };
        let mut normalized = job.clone();
        normalized.id = id;
        job.name.trim().clone_into(&mut normalized.name);
        upsert_cron_job_on(tx, &normalized)?;
    }
    Ok(())
}
