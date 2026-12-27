//! Single-node deletion, subtree truncation, and thread clear mutations.

use std::collections::{HashMap, HashSet};

use bistre_protocol::{BistreResult, DagRef, NodeId};
use rusqlite::{Transaction, params};

use super::super::{insert_dag_node_in_tx, list_dag_refs_on, upsert_dag_ref_in_tx};
use super::remap::{clear_thread_kv_refs_in_tx, remap_kv_refs_in_tx, remap_node_side_table_rows};
use super::rewrite::{
    RewriteOutcome, collect_descendant_ids, fetch_node_parents_in_tx, load_toposorted_descendants,
    rewrite_descendants,
};
use super::temp_tables::{
    populate_doomed_subtree_in_tx, populate_doomed_thread_in_tx, populate_temp_ids,
    purge_doomed_graph_in_tx, purge_doomed_nodes_in_tx, purge_doomed_side_tables_in_tx,
};
use crate::durability::{not_found, query_exists};
use crate::thread_repo::exec_cached;
use crate::{query_all, query_opt};

fn plan_dag_ref_updates(
    tx: &Transaction<'_>,
    thread_id: &str,
    deleted_id: &str,
    primary_parent: Option<&NodeId>,
    outcome: &RewriteOutcome,
    now: i64,
) -> BistreResult<(Vec<DagRef>, bool)> {
    let mut refs_to_restore = Vec::new();
    let mut main_ref_removed = false;
    for dag_ref in list_dag_refs_on(tx, thread_id)? {
        let head_hex = dag_ref.head_node_id.to_hex();
        let head = head_hex.as_str();
        let fallback_parent = if head == deleted_id {
            Some(primary_parent)
        } else {
            outcome.spliced_parents.get(head).map(Option::as_ref)
        };
        if let Some(&new_head) = outcome.id_map.get(head) {
            refs_to_restore.push(DagRef {
                thread_id: thread_id.to_owned(),
                ref_name: dag_ref.ref_name,
                head_node_id: new_head,
                updated_at_ms: now,
            });
        } else if let Some(parent_opt) = fallback_parent {
            if let Some(&parent) = parent_opt {
                refs_to_restore.push(DagRef {
                    thread_id: thread_id.to_owned(),
                    ref_name: dag_ref.ref_name,
                    head_node_id: parent,
                    updated_at_ms: now,
                });
            } else if dag_ref.ref_name == "main" {
                main_ref_removed = true;
            }
        }
    }
    Ok((refs_to_restore, main_ref_removed))
}

fn resolve_next_active_head(
    tx: &Transaction<'_>,
    thread_id: &str,
    node_id: &str,
    primary_parent: Option<&NodeId>,
    current_head: Option<String>,
    outcome: &RewriteOutcome,
) -> BistreResult<Option<String>> {
    match current_head.as_deref() {
        Some(head) if outcome.id_map.contains_key(head) => Ok(outcome
            .id_map
            .get(head)
            .map(|id| id.to_hex().as_str().to_owned())),
        Some(head) if head == node_id || outcome.spliced_parents.contains_key(head) => {
            let fallback = if head == node_id {
                primary_parent
            } else {
                outcome.spliced_parents.get(head).and_then(Option::as_ref)
            };
            match fallback {
                Some(parent) => Ok(Some(parent.to_hex().as_str().to_owned())),
                None => query_opt(
                    tx,
                    "SELECT id FROM nodes WHERE thread_id = ?1 ORDER BY rowid DESC LIMIT 1",
                    [thread_id],
                    |row| row.get(0),
                ),
            }
        }
        _ => Ok(current_head),
    }
}

fn compute_delete_rewrite(
    tx: &Transaction<'_>,
    thread_id: &str,
    node_id: &str,
    primary_parent: Option<NodeId>,
) -> BistreResult<(Vec<String>, RewriteOutcome)> {
    let desc_ids = collect_descendant_ids(tx, thread_id, node_id)?;
    if desc_ids.is_empty() {
        return Ok((
            Vec::new(),
            RewriteOutcome {
                rewritten: Vec::new(),
                id_map: HashMap::new(),
                spliced_parents: HashMap::new(),
            },
        ));
    }
    let ordered = load_toposorted_descendants(tx, thread_id, &desc_ids)?;
    let old_ids: Vec<String> = ordered
        .iter()
        .map(|n| n.id.to_hex().as_str().to_owned())
        .collect();
    let outcome = rewrite_descendants(tx, thread_id, node_id, primary_parent, ordered)?;
    Ok((old_ids, outcome))
}

/// Atomically deletes a single DAG node, re-hashing any descendants whose parent set changed
/// and advancing `dag_refs` and `threads.active_head_node_id` in one transaction.
pub(crate) fn delete_node_in_tx(
    tx: &Transaction<'_>,
    thread_id: &str,
    node_id: &str,
    now: i64,
    fts_active: bool,
    cjk_active: bool,
) -> BistreResult<()> {
    let deleted_parents = fetch_node_parents_in_tx(tx, thread_id, node_id)?;
    let primary_parent = deleted_parents.first();
    let current_head: Option<String> = query_opt(
        tx,
        "SELECT active_head_node_id FROM threads WHERE id = ?1",
        [thread_id],
        |row| row.get(0),
    )?
    .flatten();

    let (old_ordered_ids, outcome) =
        compute_delete_rewrite(tx, thread_id, node_id, primary_parent.copied())?;
    let mut removed_ids: HashSet<&str> =
        outcome.spliced_parents.keys().map(String::as_str).collect();
    removed_ids.insert(node_id);
    let (refs_to_restore, main_ref_removed) =
        plan_dag_ref_updates(tx, thread_id, node_id, primary_parent, &outcome, now)?;

    // Purge side-table rows for removed nodes before remapping surviving descendants so
    // colliding rewritten IDs (e.g. B -> A, C -> B) inherit only surviving side-table rows.
    populate_temp_ids(tx, "doomed_nodes", removed_ids.iter().copied())?;
    purge_doomed_side_tables_in_tx(tx, thread_id)?;
    remap_node_side_table_rows(tx, thread_id, &outcome.id_map)?;
    remap_kv_refs_in_tx(tx, thread_id, &removed_ids, &outcome.id_map)?;

    // Stage all doomed node IDs, clear FK-holding dag_refs, and purge old graph rows before
    // inserting rewritten nodes so colliding content-addressed IDs are created fresh.
    populate_temp_ids(
        tx,
        "doomed_nodes",
        old_ordered_ids
            .iter()
            .map(String::as_str)
            .chain(std::iter::once(node_id)),
    )?;
    exec_cached(
        tx,
        "DELETE FROM dag_refs WHERE thread_id = ?1 AND head_node_id IN (SELECT id FROM doomed_nodes)",
        [thread_id],
    )?;
    let _deleted = purge_doomed_graph_in_tx(tx, thread_id, fts_active, cjk_active)?;

    for node in &outcome.rewritten {
        insert_dag_node_in_tx(tx, node)?;
    }
    for dag_ref in &refs_to_restore {
        upsert_dag_ref_in_tx(tx, dag_ref)?;
    }

    let next_head = resolve_next_active_head(
        tx,
        thread_id,
        node_id,
        primary_parent,
        current_head,
        &outcome,
    )?;
    if main_ref_removed
        && let Some(ref head_str) = next_head
        && let Ok(head_id) = NodeId::parse(head_str)
    {
        upsert_dag_ref_in_tx(
            tx,
            &DagRef {
                thread_id: thread_id.to_owned(),
                ref_name: "main".to_owned(),
                head_node_id: head_id,
                updated_at_ms: now,
            },
        )?;
    }
    exec_cached(
        tx,
        "UPDATE threads SET active_head_node_id = ?1, updated_at_ms = ?2 WHERE id = ?3",
        params![next_head, now, thread_id],
    )?;
    Ok(())
}

/// Atomically truncates `node_id` and all its DAG descendants while updating `dag_refs` and
/// `threads.active_head_node_id` to `node_id`'s parent.
pub(crate) fn delete_from_node_in_tx(
    tx: &Transaction<'_>,
    thread_id: &str,
    node_id: &str,
    now: i64,
    fts_active: bool,
    cjk_active: bool,
) -> BistreResult<()> {
    let parent_id: Option<String> = query_opt(
        tx,
        "SELECT parent_id FROM nodes WHERE id = ?1 AND thread_id = ?2",
        params![node_id, thread_id],
        |r| r.get(0),
    )?
    .ok_or_else(not_found)?;

    populate_doomed_subtree_in_tx(tx, thread_id, node_id)?;
    let head_gone = query_exists(
        tx,
        "SELECT EXISTS (SELECT 1 FROM threads t JOIN doomed_nodes d ON d.id = t.active_head_node_id WHERE t.id = ?1)",
        thread_id,
    )?;

    if let Some(ref pid) = parent_id {
        exec_cached(
            tx,
            "UPDATE dag_refs SET head_node_id = ?1, updated_at_ms = ?2
             WHERE thread_id = ?3 AND head_node_id IN (SELECT id FROM doomed_nodes)",
            params![pid, now, thread_id],
        )?;
    } else {
        exec_cached(
            tx,
            "DELETE FROM dag_refs WHERE thread_id = ?1 AND head_node_id IN (SELECT id FROM doomed_nodes)",
            [thread_id],
        )?;
    }

    let doomed_ids = query_all(tx, "SELECT id FROM doomed_nodes", [], |r| {
        r.get::<_, String>(0)
    })?;
    let doomed_set: HashSet<&str> = doomed_ids.iter().map(String::as_str).collect();
    remap_kv_refs_in_tx(tx, thread_id, &doomed_set, &HashMap::new())?;
    let _deleted = purge_doomed_nodes_in_tx(tx, thread_id, fts_active, cjk_active)?;
    exec_cached(
        tx,
        "UPDATE threads SET active_head_node_id = CASE WHEN ?1 THEN ?2 ELSE active_head_node_id END, updated_at_ms = ?3 WHERE id = ?4",
        params![head_gone, &parent_id, now, thread_id],
    )?;
    Ok(())
}

/// Clears all DAG nodes, edges, refs, and node-scoped attachments for `thread_id`.
pub(crate) fn clear_thread_messages_in_tx(
    tx: &Transaction<'_>,
    thread_id: &str,
    now: i64,
    fts_active: bool,
    cjk_active: bool,
) -> BistreResult<bool> {
    let upd = "UPDATE threads SET active_head_node_id = NULL, updated_at_ms = ?1 WHERE id = ?2";
    if exec_cached(tx, upd, params![now, thread_id])? == 0 {
        return Err(not_found());
    }
    exec_cached(tx, "DELETE FROM dag_refs WHERE thread_id = ?1", [thread_id])?;
    clear_thread_kv_refs_in_tx(tx, thread_id)?;
    exec_cached(
        tx,
        "DELETE FROM workspace_checkpoints WHERE thread_id = ?1 AND node_id IS NULL",
        [thread_id],
    )?;
    populate_doomed_thread_in_tx(tx, thread_id)?;
    let deleted = purge_doomed_nodes_in_tx(tx, thread_id, fts_active, cjk_active)?;
    Ok(deleted != 0)
}
