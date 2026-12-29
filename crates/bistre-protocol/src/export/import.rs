//! Transactional archive and settings-bundle import inputs plus DAG topological sort.

use std::collections::{HashMap, VecDeque};

use crate::{
    AppSettings, AssistantRecord, BistreError, BistreResult, CronJobRecord, DiagnosticKey,
    MemoryEntryRecord, NodeRole, ThreadMode,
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

/// Complete SQLite mutation set for an atomic v2 settings bundle import (`D3-05`).
#[derive(Debug, Clone)]
pub struct SettingsBundleTxInput {
    pub settings: AppSettings,
    pub kv_sets: Vec<(String, String)>,
    pub kv_deletes: Vec<String>,
    pub assistants: Vec<AssistantRecord>,
    pub memories: Vec<MemoryEntryRecord>,
    pub cron_jobs: Vec<CronJobRecord>,
}

/// Topologically orders imported DAG nodes by `parent_old_id` (Kahn's algorithm, `O(N)`) so
/// parents always insert before children regardless of JSON ordering, rejecting cycles cleanly.
pub fn toposort_imported_nodes(nodes: &[ImportedNodeInput]) -> BistreResult<Vec<usize>> {
    let mut index_by_id: HashMap<&str, usize> = HashMap::with_capacity(nodes.len());
    for (idx, node) in nodes.iter().enumerate() {
        if !node.old_id.is_empty() && index_by_id.insert(node.old_id.as_str(), idx).is_some() {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "import_duplicate_node_id",
            ));
        }
    }
    let cycle = || BistreError::with_detail(DiagnosticKey::InvalidInput, "import_node_cycle");
    let mut children: Vec<Vec<usize>> = vec![Vec::new(); nodes.len()];
    let mut in_degree: Vec<usize> = vec![0; nodes.len()];
    for (idx, node) in nodes.iter().enumerate() {
        let Some(pid) = node.parent_old_id.as_deref().filter(|s| !s.is_empty()) else {
            continue;
        };
        if !node.old_id.is_empty() && pid == node.old_id {
            return Err(cycle());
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
        return Err(cycle());
    }
    Ok(ordered)
}
