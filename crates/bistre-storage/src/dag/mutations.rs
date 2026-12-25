//! Atomic DAG-preserving deletion, subtree truncation, and thread clear operations.
//!
//! All mutations run inside a caller-owned `BEGIN IMMEDIATE` transaction so `nodes`,
//! `dag_edges`, `dag_refs`, and `threads.active_head_node_id` remain mutually consistent
//! and every surviving node continues to pass `DagNode::verify_id()`.

use std::collections::{HashMap, HashSet, VecDeque};

use bistre_protocol::{BistreResult, DagNode, DagRef, DiagnosticKey, NodeId, NodePayload};
use rusqlite::{Transaction, params};

use super::{
    SELECT_DAG_NODE, decode_dag_node_with_parents, insert_dag_node_in_tx, list_dag_refs_on,
    load_thread_edges_map, map_raw_node_row, upsert_dag_ref_in_tx,
};
use crate::durability::{err_detail, exec_batch, not_found, query_exists};
use crate::thread_repo::exec_cached;
use crate::{MAX_BRANCH_DEPTH, query_all, query_opt};

fn fetch_node_parents_in_tx(
    tx: &Transaction<'_>,
    thread_id: &str,
    node_id: &str,
) -> BistreResult<Vec<NodeId>> {
    let parent_col: Option<String> = query_opt(
        tx,
        "SELECT parent_id FROM nodes WHERE thread_id = ?1 AND id = ?2",
        params![thread_id, node_id],
        |r| r.get(0),
    )?
    .ok_or_else(not_found)?;
    let edge_parents = query_all(
        tx,
        "SELECT parent_id FROM dag_edges WHERE thread_id = ?1 AND child_id = ?2 ORDER BY ord ASC",
        params![thread_id, node_id],
        |r| r.get::<_, String>(0),
    )?;
    if !edge_parents.is_empty() {
        return edge_parents.iter().map(|s| NodeId::parse(s)).collect();
    }
    match parent_col {
        Some(pid) => Ok(vec![NodeId::parse(&pid)?]),
        None => Ok(Vec::new()),
    }
}

fn collect_descendant_ids(
    tx: &Transaction<'_>,
    thread_id: &str,
    root_id: &str,
) -> BistreResult<Vec<String>> {
    let sql = "WITH RECURSIVE sub(id, depth) AS (
        SELECT id, 0 FROM nodes WHERE id = ?1 AND thread_id = ?2
        UNION
        SELECT e.child_id, s.depth + 1 FROM dag_edges e
        JOIN sub s ON e.parent_id = s.id
        WHERE e.thread_id = ?2 AND s.depth < ?3
        UNION
        SELECT n.id, s.depth + 1 FROM nodes n
        JOIN sub s ON n.parent_id = s.id
        WHERE n.thread_id = ?2 AND s.depth < ?3
    )
    SELECT id FROM sub WHERE depth > 0";
    query_all(
        tx,
        sql,
        params![root_id, thread_id, MAX_BRANCH_DEPTH],
        |r| r.get(0),
    )
}

fn load_toposorted_descendants(
    tx: &Transaction<'_>,
    thread_id: &str,
    descendant_ids: &[String],
) -> BistreResult<Vec<DagNode>> {
    let mut edges = load_thread_edges_map(tx, thread_id)?;
    let desc_set: HashSet<&str> = descendant_ids.iter().map(String::as_str).collect();
    let mut nodes_by_id: HashMap<String, DagNode> = HashMap::with_capacity(descendant_ids.len());
    let select_sql = format!("{SELECT_DAG_NODE} WHERE thread_id = ?1 AND id = ?2");
    for id in descendant_ids {
        if let Some(row) = query_opt(tx, &select_sql, params![thread_id, id], map_raw_node_row)? {
            let parents = edges.remove(id).unwrap_or_default();
            let node = decode_dag_node_with_parents(row, parents)?;
            nodes_by_id.insert(id.clone(), node);
        }
    }
    toposort_subset(nodes_by_id, &desc_set)
}

fn toposort_subset(
    mut nodes_by_id: HashMap<String, DagNode>,
    desc_set: &HashSet<&str>,
) -> BistreResult<Vec<DagNode>> {
    let mut in_degree: HashMap<String, usize> = HashMap::with_capacity(nodes_by_id.len());
    let mut children: HashMap<String, Vec<String>> = HashMap::new();
    for (id, node) in &nodes_by_id {
        let mut deg = 0usize;
        for parent in &node.parents {
            if desc_set.contains(parent.as_str()) {
                deg += 1;
                children
                    .entry(parent.as_str().to_owned())
                    .or_default()
                    .push(id.clone());
            }
        }
        in_degree.insert(id.clone(), deg);
    }
    let mut queue: VecDeque<String> = in_degree
        .iter()
        .filter(|&(_, &deg)| deg == 0)
        .map(|(id, _)| id.clone())
        .collect();
    let mut ordered = Vec::with_capacity(nodes_by_id.len());
    while let Some(id) = queue.pop_front() {
        if let Some(node) = nodes_by_id.remove(&id) {
            ordered.push(node);
        }
        if let Some(kids) = children.get(&id) {
            for kid in kids {
                if let Some(deg) = in_degree.get_mut(kid) {
                    *deg = deg.saturating_sub(1);
                    if *deg == 0 {
                        queue.push_back(kid.clone());
                    }
                }
            }
        }
    }
    if !nodes_by_id.is_empty() {
        return Err(err_detail(
            DiagnosticKey::InvalidInput,
            "dag_cycle_detected",
        ));
    }
    Ok(ordered)
}

fn rewrite_descendants(
    thread_id: &str,
    deleted_id: &str,
    deleted_parents: &[NodeId],
    ordered: Vec<DagNode>,
) -> BistreResult<(Vec<DagNode>, HashMap<String, NodeId>)> {
    let mut id_map: HashMap<String, NodeId> = HashMap::with_capacity(ordered.len());
    let mut rewritten = Vec::with_capacity(ordered.len());
    for desc in ordered {
        let mut new_parents = Vec::with_capacity(desc.parents.len());
        let mut seen = HashSet::new();
        for p in &desc.parents {
            if p.as_str() == deleted_id {
                for gp in deleted_parents {
                    if seen.insert(gp.clone()) {
                        new_parents.push(gp.clone());
                    }
                }
            } else {
                let mapped = id_map.get(p.as_str()).cloned().unwrap_or_else(|| p.clone());
                if seen.insert(mapped.clone()) {
                    new_parents.push(mapped);
                }
            }
        }
        let mut payload = desc.payload;
        if let NodePayload::BranchFold {
            ref mut folded_branch_head,
            ..
        } = payload
        {
            if let Some(mapped) = id_map.get(folded_branch_head.as_str()) {
                *folded_branch_head = mapped.clone();
            } else if folded_branch_head.as_str() == deleted_id
                && let Some(gp) = deleted_parents.first()
            {
                *folded_branch_head = gp.clone();
            }
        }
        let new_node = DagNode::new(
            thread_id.to_owned(),
            new_parents,
            payload,
            desc.created_at_ms,
        )?;
        id_map.insert(desc.id.as_str().to_owned(), new_node.id.clone());
        rewritten.push(new_node);
    }
    Ok((rewritten, id_map))
}

fn remap_node_side_tables(
    tx: &Transaction<'_>,
    thread_id: &str,
    deleted_id: &str,
    id_map: &HashMap<String, NodeId>,
) -> BistreResult<()> {
    for (old_id, new_id) in id_map {
        let new_str = new_id.as_str();
        exec_cached(
            tx,
            "UPDATE attachments SET node_id = ?1 WHERE thread_id = ?2 AND node_id = ?3",
            params![new_str, thread_id, old_id],
        )?;
        exec_cached(
            tx,
            "UPDATE todo_items SET created_at_node_id = ?1 WHERE thread_id = ?2 AND created_at_node_id = ?3",
            params![new_str, thread_id, old_id],
        )?;
        exec_cached(
            tx,
            "UPDATE todo_items SET completed_at_node_id = ?1 WHERE thread_id = ?2 AND completed_at_node_id = ?3",
            params![new_str, thread_id, old_id],
        )?;
        exec_cached(
            tx,
            "UPDATE workspace_checkpoints SET node_id = ?1 WHERE thread_id = ?2 AND node_id = ?3",
            params![new_str, thread_id, old_id],
        )?;
    }
    exec_cached(
        tx,
        "DELETE FROM attachments WHERE thread_id = ?1 AND node_id = ?2",
        params![thread_id, deleted_id],
    )?;
    exec_cached(
        tx,
        "UPDATE todo_items SET created_at_node_id = NULL WHERE thread_id = ?1 AND created_at_node_id = ?2",
        params![thread_id, deleted_id],
    )?;
    exec_cached(
        tx,
        "UPDATE todo_items SET completed_at_node_id = NULL WHERE thread_id = ?1 AND completed_at_node_id = ?2",
        params![thread_id, deleted_id],
    )?;
    Ok(())
}

fn update_refs_before_node_delete(
    tx: &Transaction<'_>,
    thread_id: &str,
    deleted_id: &str,
    primary_parent: Option<&NodeId>,
    id_map: &HashMap<String, NodeId>,
    now: i64,
) -> BistreResult<bool> {
    let mut main_ref_removed = false;
    for dag_ref in list_dag_refs_on(tx, thread_id)? {
        let head = dag_ref.head_node_id.as_str();
        if let Some(new_head) = id_map.get(head) {
            upsert_dag_ref_in_tx(
                tx,
                &DagRef {
                    thread_id: thread_id.to_owned(),
                    ref_name: dag_ref.ref_name,
                    head_node_id: new_head.clone(),
                    updated_at_ms: now,
                },
            )?;
        } else if head == deleted_id {
            if let Some(parent) = primary_parent {
                upsert_dag_ref_in_tx(
                    tx,
                    &DagRef {
                        thread_id: thread_id.to_owned(),
                        ref_name: dag_ref.ref_name,
                        head_node_id: parent.clone(),
                        updated_at_ms: now,
                    },
                )?;
            } else {
                if dag_ref.ref_name == "main" {
                    main_ref_removed = true;
                }
                exec_cached(
                    tx,
                    "DELETE FROM dag_refs WHERE thread_id = ?1 AND ref_name = ?2",
                    params![thread_id, &dag_ref.ref_name],
                )?;
            }
        }
    }
    Ok(main_ref_removed)
}

/// Atomically deletes a single DAG node, re-hashing any descendants whose parent set changed
/// and advancing `dag_refs` and `threads.active_head_node_id` in one transaction.
pub(crate) fn delete_node_in_tx(
    tx: &Transaction<'_>,
    thread_id: &str,
    node_id: &str,
    now: i64,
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

    let desc_ids = collect_descendant_ids(tx, thread_id, node_id)?;
    let (old_ordered_ids, id_map) = if desc_ids.is_empty() {
        (Vec::new(), HashMap::new())
    } else {
        let ordered = load_toposorted_descendants(tx, thread_id, &desc_ids)?;
        let old_ids: Vec<String> = ordered.iter().map(|n| n.id.as_str().to_owned()).collect();
        let (rewritten, id_map) =
            rewrite_descendants(thread_id, node_id, &deleted_parents, ordered)?;
        for node in &rewritten {
            insert_dag_node_in_tx(tx, node)?;
        }
        (old_ids, id_map)
    };

    remap_node_side_tables(tx, thread_id, node_id, &id_map)?;
    let main_ref_removed =
        update_refs_before_node_delete(tx, thread_id, node_id, primary_parent, &id_map, now)?;

    for old_id in old_ordered_ids.iter().rev() {
        exec_cached(
            tx,
            "DELETE FROM nodes WHERE thread_id = ?1 AND id = ?2",
            params![thread_id, old_id],
        )?;
    }
    exec_cached(
        tx,
        "DELETE FROM nodes WHERE thread_id = ?1 AND id = ?2",
        params![thread_id, node_id],
    )?;

    let next_head = match current_head.as_deref() {
        Some(head) if id_map.contains_key(head) => {
            id_map.get(head).map(|id| id.as_str().to_owned())
        }
        Some(head) if head == node_id => match primary_parent {
            Some(parent) => Some(parent.as_str().to_owned()),
            None => query_opt(
                tx,
                "SELECT id FROM nodes WHERE thread_id = ?1 ORDER BY rowid DESC LIMIT 1",
                [thread_id],
                |row| row.get(0),
            )?,
        },
        _ => current_head,
    };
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
) -> BistreResult<()> {
    let parent_id: Option<String> = query_opt(
        tx,
        "SELECT parent_id FROM nodes WHERE id = ?1 AND thread_id = ?2",
        params![node_id, thread_id],
        |r| r.get(0),
    )?
    .ok_or_else(not_found)?;

    exec_batch(
        tx,
        "CREATE TEMP TABLE IF NOT EXISTS doomed_nodes (id TEXT PRIMARY KEY); DELETE FROM doomed_nodes;",
    )?;
    exec_cached(
        tx,
        "WITH RECURSIVE sub(id, depth) AS (
            SELECT id, 0 FROM nodes WHERE id = ?1 AND thread_id = ?2
            UNION
            SELECT e.child_id, s.depth + 1 FROM dag_edges e
            JOIN sub s ON e.parent_id = s.id
            WHERE e.thread_id = ?2 AND s.depth < ?3
            UNION
            SELECT n.id, s.depth + 1 FROM nodes n
            JOIN sub s ON n.parent_id = s.id
            WHERE n.thread_id = ?2 AND s.depth < ?3
        )
        INSERT OR IGNORE INTO doomed_nodes (id) SELECT id FROM sub",
        params![node_id, thread_id, MAX_BRANCH_DEPTH],
    )?;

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

    exec_cached(
        tx,
        "UPDATE todo_items SET created_at_node_id = NULL WHERE thread_id = ?1 AND created_at_node_id IN (SELECT id FROM doomed_nodes)",
        [thread_id],
    )?;
    exec_cached(
        tx,
        "UPDATE todo_items SET completed_at_node_id = NULL WHERE thread_id = ?1 AND completed_at_node_id IN (SELECT id FROM doomed_nodes)",
        [thread_id],
    )?;
    exec_cached(
        tx,
        "DELETE FROM attachments WHERE thread_id = ?1 AND node_id IN (SELECT id FROM doomed_nodes)",
        [thread_id],
    )?;
    exec_cached(
        tx,
        "DELETE FROM dag_edges WHERE thread_id = ?1 AND (child_id IN (SELECT id FROM doomed_nodes) OR parent_id IN (SELECT id FROM doomed_nodes))",
        [thread_id],
    )?;
    exec_cached(
        tx,
        "UPDATE nodes SET parent_id = NULL WHERE thread_id = ?1 AND id IN (SELECT id FROM doomed_nodes)",
        [thread_id],
    )?;
    exec_cached(
        tx,
        "DELETE FROM nodes WHERE thread_id = ?1 AND id IN (SELECT id FROM doomed_nodes)",
        [thread_id],
    )?;
    exec_cached(tx, "DELETE FROM doomed_nodes", [])?;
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
) -> BistreResult<bool> {
    let upd = "UPDATE threads SET active_head_node_id = NULL, updated_at_ms = ?1 WHERE id = ?2";
    if exec_cached(tx, upd, params![now, thread_id])? == 0 {
        return Err(not_found());
    }
    exec_cached(tx, "DELETE FROM dag_refs WHERE thread_id = ?1", [thread_id])?;
    exec_cached(
        tx,
        "DELETE FROM dag_edges WHERE thread_id = ?1",
        [thread_id],
    )?;
    exec_cached(
        tx,
        "UPDATE todo_items SET created_at_node_id = NULL WHERE thread_id = ?1 AND created_at_node_id IS NOT NULL",
        [thread_id],
    )?;
    exec_cached(
        tx,
        "UPDATE todo_items SET completed_at_node_id = NULL WHERE thread_id = ?1 AND completed_at_node_id IS NOT NULL",
        [thread_id],
    )?;
    exec_cached(
        tx,
        "DELETE FROM attachments WHERE thread_id = ?1 AND node_id IS NOT NULL",
        [thread_id],
    )?;
    exec_cached(
        tx,
        "UPDATE nodes SET parent_id = NULL WHERE thread_id = ?1 AND parent_id IS NOT NULL",
        [thread_id],
    )?;
    Ok(exec_cached(tx, "DELETE FROM nodes WHERE thread_id = ?1", [thread_id])? != 0)
}
