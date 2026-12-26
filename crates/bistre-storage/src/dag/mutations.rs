//! Atomic DAG-preserving deletion, subtree truncation, and thread clear operations.
//!
//! All mutations run inside a caller-owned `BEGIN IMMEDIATE` transaction so `nodes`,
//! `dag_edges`, `dag_refs`, and `threads.active_head_node_id` remain mutually consistent
//! and every surviving node continues to pass `DagNode::verify_id()`.

use std::collections::{HashMap, HashSet, VecDeque};

use bistre_protocol::{BistreResult, DagNode, DagRef, DiagnosticKey, NodeId, NodePayload};
use rusqlite::{Transaction, params};

use super::{
    SELECT_DAG_NODE, build_multi_values_sql, decode_dag_node_with_parents, insert_dag_node_in_tx,
    list_dag_refs_on, load_thread_edges_map, map_raw_node_row, upsert_dag_ref_in_tx,
};
use crate::durability::{err_detail, exec_batch, map_sqlite_err, not_found, query_exists};
use crate::thread_repo::exec_cached;
use crate::{MAX_BRANCH_DEPTH, query_all, query_one, query_opt};

const TEMP_ID_CHUNK: usize = 256;
const TEMP_REMAP_CHUNK: usize = 128;

fn populate_temp_ids<'a>(
    tx: &Transaction<'_>,
    table: &str,
    ids: impl IntoIterator<Item = &'a str>,
) -> BistreResult<()> {
    exec_batch(
        tx,
        &format!(
            "CREATE TEMP TABLE IF NOT EXISTS {table} (id TEXT PRIMARY KEY); DELETE FROM {table};"
        ),
    )?;
    let items: Vec<&str> = ids.into_iter().collect();
    let prefix = format!("INSERT OR IGNORE INTO {table} (id) VALUES ");
    for chunk in items.chunks(TEMP_ID_CHUNK) {
        let sql = build_multi_values_sql(&prefix, 1, chunk.len(), "");
        let mut stmt = tx.prepare_cached(&sql).map_err(map_sqlite_err)?;
        for (i, id) in chunk.iter().enumerate() {
            stmt.raw_bind_parameter(i + 1, *id)
                .map_err(map_sqlite_err)?;
        }
        stmt.raw_execute().map_err(map_sqlite_err)?;
    }
    Ok(())
}

fn populate_temp_remap(tx: &Transaction<'_>, pairs: &[(&str, String)]) -> BistreResult<()> {
    exec_batch(
        tx,
        "CREATE TEMP TABLE IF NOT EXISTS remap_node_ids (old_id TEXT PRIMARY KEY, new_id TEXT NOT NULL); DELETE FROM remap_node_ids;",
    )?;
    for chunk in pairs.chunks(TEMP_REMAP_CHUNK) {
        let sql = build_multi_values_sql(
            "INSERT OR REPLACE INTO remap_node_ids (old_id, new_id) VALUES ",
            2,
            chunk.len(),
            "",
        );
        let mut stmt = tx.prepare_cached(&sql).map_err(map_sqlite_err)?;
        for (i, (old_id, new_id)) in chunk.iter().enumerate() {
            let base = i * 2 + 1;
            stmt.raw_bind_parameter(base, *old_id)
                .map_err(map_sqlite_err)?;
            stmt.raw_bind_parameter(base + 1, new_id.as_str())
                .map_err(map_sqlite_err)?;
        }
        stmt.raw_execute().map_err(map_sqlite_err)?;
    }
    Ok(())
}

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
    let mut edges =
        load_thread_edges_map(crate::node_lookup::SnapshotConn::from_tx(tx), thread_id)?;
    let desc_set: HashSet<&str> = descendant_ids.iter().map(String::as_str).collect();
    populate_temp_ids(
        tx,
        "desc_node_ids",
        descendant_ids.iter().map(String::as_str),
    )?;
    let select_sql =
        format!("{SELECT_DAG_NODE} WHERE thread_id = ?1 AND id IN (SELECT id FROM desc_node_ids)");
    let rows = query_all(tx, &select_sql, [thread_id], map_raw_node_row)?;
    exec_cached(tx, "DELETE FROM desc_node_ids", [])?;
    let mut nodes_by_id: HashMap<String, DagNode> = HashMap::with_capacity(rows.len());
    for row in rows {
        let id = row.1.clone();
        let parents = edges.remove(&id).unwrap_or_default();
        let node = decode_dag_node_with_parents(row, parents)?;
        nodes_by_id.insert(id, node);
    }
    toposort_subset(nodes_by_id, &desc_set)
}

pub(crate) fn toposort_subset(
    mut nodes_by_id: HashMap<String, DagNode>,
    desc_set: &HashSet<&str>,
) -> BistreResult<Vec<DagNode>> {
    let mut in_degree: HashMap<String, usize> = HashMap::with_capacity(nodes_by_id.len());
    let mut children: HashMap<String, Vec<String>> = HashMap::new();
    for (id, node) in &nodes_by_id {
        let mut deg = 0usize;
        for parent in &node.parents {
            let p_hex = parent.to_hex();
            if desc_set.contains(p_hex.as_str()) {
                deg += 1;
                children
                    .entry(p_hex.as_str().to_owned())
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

struct RewriteOutcome {
    rewritten: Vec<DagNode>,
    id_map: HashMap<String, NodeId>,
    spliced_parents: HashMap<String, Vec<NodeId>>,
}

fn rewrite_descendants(
    thread_id: &str,
    deleted_id: &str,
    deleted_parents: &[NodeId],
    ordered: Vec<DagNode>,
) -> BistreResult<RewriteOutcome> {
    let mut id_map: HashMap<String, NodeId> = HashMap::with_capacity(ordered.len());
    let mut spliced_parents: HashMap<String, Vec<NodeId>> = HashMap::new();
    let mut rewritten = Vec::with_capacity(ordered.len());
    for desc in ordered {
        let mut new_parents = Vec::with_capacity(desc.parents.len());
        let mut seen = HashSet::new();
        for p in &desc.parents {
            let p_hex = p.to_hex();
            if p_hex.as_str() == deleted_id {
                for &gp in deleted_parents {
                    if seen.insert(gp) {
                        new_parents.push(gp);
                    }
                }
            } else if let Some(spliced) = spliced_parents.get(p_hex.as_str()) {
                for &gp in spliced {
                    if seen.insert(gp) {
                        new_parents.push(gp);
                    }
                }
            } else {
                let mapped = id_map.get(p_hex.as_str()).copied().unwrap_or(*p);
                if seen.insert(mapped) {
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
            let mapped_anc = desc
                .parents
                .first()
                .filter(|p| *p != folded_branch_head)
                .and_then(|anc| {
                    let anc_hex = anc.to_hex();
                    if anc_hex.as_str() == deleted_id {
                        deleted_parents.first().copied()
                    } else if let Some(sp) = spliced_parents.get(anc_hex.as_str()) {
                        sp.first().copied()
                    } else {
                        Some(id_map.get(anc_hex.as_str()).copied().unwrap_or(*anc))
                    }
                });
            let head_hex = folded_branch_head.to_hex();
            let new_head = if let Some(&mapped) = id_map.get(head_hex.as_str()) {
                Some(mapped)
            } else if let Some(sp) = spliced_parents.get(head_hex.as_str()) {
                sp.first().copied()
            } else if head_hex.as_str() == deleted_id {
                deleted_parents.first().copied()
            } else {
                Some(*folded_branch_head)
            };
            let span_emptied = new_head
                .as_ref()
                .is_none_or(|head| mapped_anc.as_ref() == Some(head));
            if span_emptied {
                spliced_parents.insert(desc.id.to_hex().as_str().to_owned(), new_parents);
                continue;
            }
            if let Some(head) = new_head {
                *folded_branch_head = head;
            }
        }
        let new_node = DagNode::new(
            thread_id.to_owned(),
            new_parents,
            payload,
            desc.created_at_ms,
        )?;
        id_map.insert(desc.id.to_hex().as_str().to_owned(), new_node.id);
        rewritten.push(new_node);
    }
    Ok(RewriteOutcome {
        rewritten,
        id_map,
        spliced_parents,
    })
}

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

fn remap_node_side_table_rows(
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
    ] {
        exec_cached(tx, sql, [thread_id])?;
    }
    exec_cached(tx, "DELETE FROM remap_node_ids", [])?;
    Ok(())
}

pub(crate) fn remap_fold_tail_side_tables_in_tx(
    tx: &Transaction<'_>,
    thread_id: &str,
    tail_id_map: &[(NodeId, NodeId)],
) -> BistreResult<()> {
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
) -> BistreResult<()> {
    const SQL: &str = "SELECT EXISTS(
        SELECT 1 FROM attachments a JOIN moved_old_ids m ON a.node_id = m.id WHERE a.thread_id = ?1
        UNION ALL
        SELECT 1 FROM todo_items t JOIN moved_old_ids m ON t.created_at_node_id = m.id WHERE t.thread_id = ?1
        UNION ALL
        SELECT 1 FROM todo_items t JOIN moved_old_ids m ON t.completed_at_node_id = m.id WHERE t.thread_id = ?1
        UNION ALL
        SELECT 1 FROM workspace_checkpoints w JOIN moved_old_ids m ON w.node_id = m.id WHERE w.thread_id = ?1
    )";
    populate_temp_ids(tx, "moved_old_ids", moved_old.iter().map(String::as_str))?;
    let has_lingering: bool = query_one(tx, SQL, [thread_id], |r| r.get(0))?;
    exec_cached(tx, "DELETE FROM moved_old_ids", [])?;
    if has_lingering {
        return Err(err_detail(
            DiagnosticKey::InvalidInput,
            "branch_fold_remap_off_lineage",
        ));
    }
    Ok(())
}

/// Verifies inside the fold commit transaction that every remapped target in `tail_id_map`
/// resolves on the unfolded lineage of `head_hex` (`threads.active_head_node_id`) and that no
/// remapped `attachments`, `todo_items`, `workspace_checkpoints`, `thread_pinned_nodes`, or
/// `thread_context_start` entry was left pointing at a superseded pre-fold tail node.
pub(crate) fn verify_fold_remap_lineage_in_tx(
    tx: &Transaction<'_>,
    thread_id: &str,
    head_hex: &str,
    tail_id_map: &[(NodeId, NodeId)],
) -> BistreResult<()> {
    if tail_id_map.is_empty() {
        return Ok(());
    }
    let lineage = crate::thread_queries::list_branch_node_ids_on(tx, thread_id, head_hex)?;
    let mut moved_old: HashSet<String> = HashSet::new();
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
    if moved_old.is_empty() {
        return Ok(());
    }
    check_no_lingering_old_side_rows_set(tx, thread_id, &moved_old)?;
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

/// Prunes `thread_context_start`, `thread_pinned_nodes`, `thread_excluded`, and
/// `thread_masked_tools` in `kv_meta` and deletes matching `workspace_checkpoints` rows
/// for deleted nodes (or all thread entries when `removed_ids` is `None`).
fn cleanup_deleted_node_refs_in_tx(
    tx: &Transaction<'_>,
    thread_id: &str,
    removed_ids: Option<&HashSet<&str>>,
    id_map: &HashMap<String, NodeId>,
) -> BistreResult<()> {
    let Some(removed) = removed_ids else {
        exec_cached(
            tx,
            "DELETE FROM workspace_checkpoints WHERE thread_id = ?1",
            [thread_id],
        )?;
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
        return Ok(());
    };
    if !removed.is_empty() {
        populate_temp_ids(tx, "removed_node_ids", removed.iter().copied())?;
        exec_cached(
            tx,
            "DELETE FROM workspace_checkpoints WHERE thread_id = ?1 AND node_id IN (SELECT id FROM removed_node_ids)",
            [thread_id],
        )?;
        exec_cached(tx, "DELETE FROM removed_node_ids", [])?;
    }
    for prefix in KV_NODE_ID_LIST_PREFIXES {
        remap_kv_id_list_in_tx(tx, &format!("{prefix}{thread_id}"), removed, id_map, false)?;
    }
    remap_kv_context_start_in_tx(tx, thread_id, removed, id_map)
}

fn remap_node_side_tables(
    tx: &Transaction<'_>,
    thread_id: &str,
    removed_ids: &HashSet<&str>,
    id_map: &HashMap<String, NodeId>,
) -> BistreResult<()> {
    remap_node_side_table_rows(tx, thread_id, id_map)?;
    if !removed_ids.is_empty() {
        populate_temp_ids(tx, "removed_node_ids", removed_ids.iter().copied())?;
        for sql in [
            "DELETE FROM attachments WHERE thread_id = ?1 AND node_id IN (SELECT id FROM removed_node_ids)",
            "UPDATE todo_items SET created_at_node_id = NULL WHERE thread_id = ?1 AND created_at_node_id IN (SELECT id FROM removed_node_ids)",
            "UPDATE todo_items SET completed_at_node_id = NULL WHERE thread_id = ?1 AND completed_at_node_id IN (SELECT id FROM removed_node_ids)",
        ] {
            exec_cached(tx, sql, [thread_id])?;
        }
        exec_cached(tx, "DELETE FROM removed_node_ids", [])?;
    }
    Ok(())
}

fn update_refs_before_node_delete(
    tx: &Transaction<'_>,
    thread_id: &str,
    deleted_id: &str,
    primary_parent: Option<&NodeId>,
    outcome: &RewriteOutcome,
    now: i64,
) -> BistreResult<bool> {
    let mut main_ref_removed = false;
    for dag_ref in list_dag_refs_on(tx, thread_id)? {
        let head_hex = dag_ref.head_node_id.to_hex();
        let head = head_hex.as_str();
        let fallback_parent = if head == deleted_id {
            Some(primary_parent)
        } else {
            outcome.spliced_parents.get(head).map(|ps| ps.first())
        };
        if let Some(&new_head) = outcome.id_map.get(head) {
            upsert_dag_ref_in_tx(
                tx,
                &DagRef {
                    thread_id: thread_id.to_owned(),
                    ref_name: dag_ref.ref_name,
                    head_node_id: new_head,
                    updated_at_ms: now,
                },
            )?;
        } else if let Some(parent_opt) = fallback_parent {
            if let Some(&parent) = parent_opt {
                upsert_dag_ref_in_tx(
                    tx,
                    &DagRef {
                        thread_id: thread_id.to_owned(),
                        ref_name: dag_ref.ref_name,
                        head_node_id: parent,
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

    let desc_ids = collect_descendant_ids(tx, thread_id, node_id)?;
    let (old_ordered_ids, outcome) = if desc_ids.is_empty() {
        (
            Vec::new(),
            RewriteOutcome {
                rewritten: Vec::new(),
                id_map: HashMap::new(),
                spliced_parents: HashMap::new(),
            },
        )
    } else {
        let ordered = load_toposorted_descendants(tx, thread_id, &desc_ids)?;
        let old_ids: Vec<String> = ordered
            .iter()
            .map(|n| n.id.to_hex().as_str().to_owned())
            .collect();
        let outcome = rewrite_descendants(thread_id, node_id, &deleted_parents, ordered)?;
        for node in &outcome.rewritten {
            insert_dag_node_in_tx(tx, node)?;
        }
        (old_ids, outcome)
    };

    let mut removed_ids: HashSet<&str> =
        outcome.spliced_parents.keys().map(String::as_str).collect();
    removed_ids.insert(node_id);
    remap_node_side_tables(tx, thread_id, &removed_ids, &outcome.id_map)?;
    cleanup_deleted_node_refs_in_tx(tx, thread_id, Some(&removed_ids), &outcome.id_map)?;
    let main_ref_removed =
        update_refs_before_node_delete(tx, thread_id, node_id, primary_parent, &outcome, now)?;

    if old_ordered_ids.is_empty() {
        crate::search::delete_fts_for_single_node_in_tx(
            tx, thread_id, node_id, fts_active, cjk_active,
        )?;
        exec_cached(
            tx,
            "DELETE FROM nodes WHERE thread_id = ?1 AND id = ?2",
            params![thread_id, node_id],
        )?;
    } else {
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
            "DELETE FROM dag_edges WHERE thread_id = ?1 AND (child_id IN (SELECT id FROM doomed_nodes) OR parent_id IN (SELECT id FROM doomed_nodes))",
            [thread_id],
        )?;
        exec_cached(
            tx,
            "UPDATE nodes SET parent_id = NULL WHERE thread_id = ?1 AND id IN (SELECT id FROM doomed_nodes)",
            [thread_id],
        )?;
        crate::search::delete_fts_for_doomed_nodes_in_tx(tx, thread_id, fts_active, cjk_active)?;
        exec_cached(
            tx,
            "DELETE FROM nodes WHERE thread_id = ?1 AND id IN (SELECT id FROM doomed_nodes)",
            [thread_id],
        )?;
        exec_cached(tx, "DELETE FROM doomed_nodes", [])?;
    }

    let next_head = match current_head.as_deref() {
        Some(head) if outcome.id_map.contains_key(head) => outcome
            .id_map
            .get(head)
            .map(|id| id.to_hex().as_str().to_owned()),
        Some(head) if head == node_id || outcome.spliced_parents.contains_key(head) => {
            let fallback = if head == node_id {
                primary_parent
            } else {
                outcome.spliced_parents.get(head).and_then(|ps| ps.first())
            };
            match fallback {
                Some(parent) => Some(parent.to_hex().as_str().to_owned()),
                None => query_opt(
                    tx,
                    "SELECT id FROM nodes WHERE thread_id = ?1 ORDER BY rowid DESC LIMIT 1",
                    [thread_id],
                    |row| row.get(0),
                )?,
            }
        }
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
    let doomed_ids = query_all(tx, "SELECT id FROM doomed_nodes", [], |r| {
        r.get::<_, String>(0)
    })?;
    let doomed_set: HashSet<&str> = doomed_ids.iter().map(String::as_str).collect();
    cleanup_deleted_node_refs_in_tx(tx, thread_id, Some(&doomed_set), &HashMap::new())?;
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
    crate::search::delete_fts_for_doomed_nodes_in_tx(tx, thread_id, fts_active, cjk_active)?;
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
    fts_active: bool,
    cjk_active: bool,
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
    cleanup_deleted_node_refs_in_tx(tx, thread_id, None, &HashMap::new())?;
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
    crate::search::delete_fts_for_thread_in_tx(tx, thread_id, fts_active, cjk_active)?;
    Ok(exec_cached(tx, "DELETE FROM nodes WHERE thread_id = ?1", [thread_id])? != 0)
}
