//! Side-table and `kv_meta` node-ID remapping and branch-fold lineage verification.

use std::collections::{HashMap, HashSet};

use bistre_protocol::{BistreResult, DiagnosticKey, NodeId};
use rusqlite::Transaction;

use super::temp_tables::{populate_temp_ids, populate_temp_remap};
use crate::durability::err_detail;
use crate::query_one;
use crate::thread_repo::exec_cached;

const KV_NODE_ID_LIST_PREFIXES: [&str; 3] = [
    "thread_excluded:",
    "thread_masked_tools:",
    "thread_pinned_nodes:",
];

fn remap_kv_id_list_in_tx(
    tx: &Transaction<'_>,
    key: &str,
    removed_ids: &HashSet<&str>,
    id_map: &HashMap<String, NodeId>,
    keep_original: bool,
) -> BistreResult<()> {
    let Some(raw) = crate::boot_snapshot::get_kv_meta_on(tx, key)? else {
        return Ok(());
    };
    let parsed: Vec<String> = match serde_json::from_str(&raw) {
        Ok(ids) => ids,
        Err(err) => {
            tracing::warn!(error = %err, key = key, "malformed kv_meta node id list ignored");
            return Ok(());
        }
    };
    let mut updated = Vec::with_capacity(parsed.len());
    let mut seen = HashSet::with_capacity(parsed.len());
    for id in &parsed {
        if removed_ids.contains(id.as_str()) {
            continue;
        }
        if let Some(new_id) = id_map.get(id.as_str()) {
            if keep_original && seen.insert(id.clone()) {
                updated.push(id.clone());
            }
            let new_str = new_id.to_hex().as_str().to_owned();
            if seen.insert(new_str.clone()) {
                updated.push(new_str);
            }
        } else if seen.insert(id.clone()) {
            updated.push(id.clone());
        }
    }
    if updated != parsed {
        if updated.is_empty() {
            exec_cached(tx, "DELETE FROM kv_meta WHERE key = ?1", [key])?;
        } else {
            let encoded = serde_json::to_string(&updated)
                .map_err(|_| err_detail(DiagnosticKey::InternalError, "kv_remap_encode"))?;
            crate::boot_snapshot::set_kv_meta_on(tx, key, &encoded)?;
        }
    }
    Ok(())
}

fn remap_kv_context_start_in_tx(
    tx: &Transaction<'_>,
    thread_id: &str,
    removed_ids: &HashSet<&str>,
    id_map: &HashMap<String, NodeId>,
) -> BistreResult<()> {
    let key = format!("thread_context_start:{thread_id}");
    let Some(raw) = crate::boot_snapshot::get_kv_meta_on(tx, &key)? else {
        return Ok(());
    };
    let trimmed = raw.trim();
    if removed_ids.contains(trimmed) {
        exec_cached(tx, "DELETE FROM kv_meta WHERE key = ?1", [&key])?;
    } else if let Some(new_id) = id_map.get(trimmed) {
        crate::boot_snapshot::set_kv_meta_on(tx, &key, new_id.to_hex().as_str())?;
    }
    Ok(())
}

/// Prunes and remaps `thread_excluded`, `thread_masked_tools`, `thread_pinned_nodes`, and
/// `thread_context_start` entries in `kv_meta` for `thread_id`.
pub(super) fn remap_kv_refs_in_tx(
    tx: &Transaction<'_>,
    thread_id: &str,
    removed_ids: &HashSet<&str>,
    id_map: &HashMap<String, NodeId>,
) -> BistreResult<()> {
    for prefix in KV_NODE_ID_LIST_PREFIXES {
        remap_kv_id_list_in_tx(
            tx,
            &format!("{prefix}{thread_id}"),
            removed_ids,
            id_map,
            false,
        )?;
    }
    remap_kv_context_start_in_tx(tx, thread_id, removed_ids, id_map)
}

/// Deletes all node-reference `kv_meta` entries (`thread_excluded`, `thread_masked_tools`,
/// `thread_pinned_nodes`, and `thread_context_start`) for `thread_id`.
pub(super) fn clear_thread_kv_refs_in_tx(
    tx: &Transaction<'_>,
    thread_id: &str,
) -> BistreResult<()> {
    for prefix in KV_NODE_ID_LIST_PREFIXES {
        exec_cached(
            tx,
            "DELETE FROM kv_meta WHERE key = ?1",
            [format!("{prefix}{thread_id}")],
        )?;
    }
    exec_cached(
        tx,
        "DELETE FROM kv_meta WHERE key = ?1",
        [format!("thread_context_start:{thread_id}")],
    )?;
    Ok(())
}

/// Batch-remaps `attachments`, `todo_items`, and `workspace_checkpoints` node-ID references
/// according to `id_map`.
pub(super) fn remap_node_side_table_rows(
    tx: &Transaction<'_>,
    thread_id: &str,
    id_map: &HashMap<String, NodeId>,
) -> BistreResult<()> {
    if id_map.is_empty() {
        return Ok(());
    }
    let pairs: Vec<(&str, String)> = id_map
        .iter()
        .map(|(old_id, new_id)| (old_id.as_str(), new_id.to_hex().as_str().to_owned()))
        .collect();
    populate_temp_remap(tx, &pairs)?;
    for sql in [
        "UPDATE attachments SET node_id = r.new_id FROM remap_node_ids r WHERE attachments.thread_id = ?1 AND attachments.node_id = r.old_id",
        "UPDATE todo_items SET created_at_node_id = r.new_id FROM remap_node_ids r WHERE todo_items.thread_id = ?1 AND todo_items.created_at_node_id = r.old_id",
        "UPDATE todo_items SET completed_at_node_id = r.new_id FROM remap_node_ids r WHERE todo_items.thread_id = ?1 AND todo_items.completed_at_node_id = r.old_id",
        "UPDATE workspace_checkpoints SET node_id = r.new_id FROM remap_node_ids r WHERE workspace_checkpoints.thread_id = ?1 AND workspace_checkpoints.node_id = r.old_id",
        "UPDATE agent_runs SET root_node_id = r.new_id FROM remap_node_ids r WHERE agent_runs.thread_id = ?1 AND agent_runs.root_node_id = r.old_id",
    ] {
        exec_cached(tx, sql, [thread_id])?;
    }
    exec_cached(tx, "DELETE FROM remap_node_ids", [])?;
    Ok(())
}

fn remap_folded_run_roots_in_tx(
    tx: &Transaction<'_>,
    thread_id: &str,
    fold_node_id: NodeId,
    folded_span_ids: &[String],
) -> BistreResult<()> {
    if folded_span_ids.is_empty() {
        return Ok(());
    }
    let fold_hex = fold_node_id.to_hex().as_str().to_owned();
    let pairs: Vec<(&str, String)> = folded_span_ids
        .iter()
        .map(|old_id| (old_id.as_str(), fold_hex.clone()))
        .collect();
    populate_temp_remap(tx, &pairs)?;
    exec_cached(
        tx,
        "UPDATE agent_runs SET root_node_id = r.new_id FROM remap_node_ids r WHERE agent_runs.thread_id = ?1 AND agent_runs.root_node_id = r.old_id",
        [thread_id],
    )?;
    exec_cached(tx, "DELETE FROM remap_node_ids", [])?;
    Ok(())
}

pub(crate) fn remap_fold_tail_side_tables_in_tx(
    tx: &Transaction<'_>,
    thread_id: &str,
    fold_node_id: NodeId,
    folded_span_ids: &[String],
    tail_id_map: &[(NodeId, NodeId)],
) -> BistreResult<()> {
    remap_folded_run_roots_in_tx(tx, thread_id, fold_node_id, folded_span_ids)?;
    if tail_id_map.is_empty() {
        return Ok(());
    }
    let id_map: HashMap<String, NodeId> = tail_id_map
        .iter()
        .map(|(old_id, new_id)| (old_id.to_hex().as_str().to_owned(), *new_id))
        .collect();
    remap_node_side_table_rows(tx, thread_id, &id_map)?;
    let empty_removed = HashSet::new();
    for (prefix, keep_original) in [
        ("thread_pinned_nodes:", false),
        ("thread_excluded:", true),
        ("thread_masked_tools:", true),
    ] {
        remap_kv_id_list_in_tx(
            tx,
            &format!("{prefix}{thread_id}"),
            &empty_removed,
            &id_map,
            keep_original,
        )?;
    }
    remap_kv_context_start_in_tx(tx, thread_id, &empty_removed, &id_map)
}

fn check_no_lingering_old_side_rows_set(
    tx: &Transaction<'_>,
    thread_id: &str,
    moved_old: &HashSet<String>,
    folded_span_ids: &[String],
) -> BistreResult<()> {
    const SQL: &str = "SELECT EXISTS(
        SELECT 1 FROM attachments a JOIN moved_old_ids m ON a.node_id = m.id WHERE a.thread_id = ?1
        UNION ALL
        SELECT 1 FROM todo_items t JOIN moved_old_ids m ON t.created_at_node_id = m.id WHERE t.thread_id = ?1
        UNION ALL
        SELECT 1 FROM todo_items t JOIN moved_old_ids m ON t.completed_at_node_id = m.id WHERE t.thread_id = ?1
        UNION ALL
        SELECT 1 FROM workspace_checkpoints w JOIN moved_old_ids m ON w.node_id = m.id WHERE w.thread_id = ?1
        UNION ALL
        SELECT 1 FROM agent_runs ar JOIN moved_old_ids m ON ar.root_node_id = m.id WHERE ar.thread_id = ?1
    )";
    const FOLDED_RUN_ROOT_SQL: &str = "SELECT EXISTS(
        SELECT 1 FROM agent_runs ar JOIN moved_old_ids m ON ar.root_node_id = m.id WHERE ar.thread_id = ?1
    )";
    if !moved_old.is_empty() {
        populate_temp_ids(tx, "moved_old_ids", moved_old.iter().map(String::as_str))?;
        let has_lingering: bool = query_one(tx, SQL, [thread_id], |r| r.get(0))?;
        exec_cached(tx, "DELETE FROM moved_old_ids", [])?;
        if has_lingering {
            return Err(err_detail(
                DiagnosticKey::InvalidInput,
                "branch_fold_remap_off_lineage",
            ));
        }
    }
    if !folded_span_ids.is_empty() {
        populate_temp_ids(
            tx,
            "moved_old_ids",
            folded_span_ids.iter().map(String::as_str),
        )?;
        let has_folded_root: bool = query_one(tx, FOLDED_RUN_ROOT_SQL, [thread_id], |r| r.get(0))?;
        exec_cached(tx, "DELETE FROM moved_old_ids", [])?;
        if has_folded_root {
            return Err(err_detail(
                DiagnosticKey::InvalidInput,
                "branch_fold_remap_off_lineage",
            ));
        }
    }
    Ok(())
}

/// Verifies inside the fold commit transaction that every remapped target in `tail_id_map`
/// resolves on the unfolded lineage of `head_hex` (`threads.active_head_node_id`) and that no
/// remapped `attachments`, `todo_items`, `workspace_checkpoints`, `agent_runs.root_node_id`,
/// `thread_pinned_nodes`, or `thread_context_start` entry was left pointing at a superseded
/// pre-fold tail or folded node.
pub(crate) fn verify_fold_remap_lineage_in_tx(
    tx: &Transaction<'_>,
    thread_id: &str,
    head_hex: &str,
    folded_span_ids: &[String],
    tail_id_map: &[(NodeId, NodeId)],
) -> BistreResult<()> {
    if tail_id_map.is_empty() && folded_span_ids.is_empty() {
        return Ok(());
    }
    let mut moved_old: HashSet<String> = HashSet::new();
    if !tail_id_map.is_empty() {
        let lineage = crate::thread_queries::list_branch_node_ids_on(tx, thread_id, head_hex)?;
        for (old_id, new_id) in tail_id_map {
            let new_hex = new_id.to_hex();
            if !lineage.contains(new_hex.as_str()) {
                return Err(err_detail(
                    DiagnosticKey::InvalidInput,
                    "branch_fold_remap_off_lineage",
                ));
            }
            if old_id != new_id {
                moved_old.insert(old_id.to_hex().as_str().to_owned());
            }
        }
    }
    if moved_old.is_empty() && folded_span_ids.is_empty() {
        return Ok(());
    }
    check_no_lingering_old_side_rows_set(tx, thread_id, &moved_old, folded_span_ids)?;
    if moved_old.is_empty() {
        return Ok(());
    }
    let pin_key = format!("thread_pinned_nodes:{thread_id}");
    if let Some(raw) = crate::boot_snapshot::get_kv_meta_on(tx, &pin_key)?
        && let Ok(ids) = serde_json::from_str::<Vec<String>>(&raw)
        && ids.iter().any(|id| moved_old.contains(id.as_str()))
    {
        return Err(err_detail(
            DiagnosticKey::InvalidInput,
            "branch_fold_remap_off_lineage",
        ));
    }
    let start_key = format!("thread_context_start:{thread_id}");
    if let Some(raw) = crate::boot_snapshot::get_kv_meta_on(tx, &start_key)?
        && moved_old.contains(raw.trim())
    {
        return Err(err_detail(
            DiagnosticKey::InvalidInput,
            "branch_fold_remap_off_lineage",
        ));
    }
    Ok(())
}
