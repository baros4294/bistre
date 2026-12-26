//! Thread fork plan preparation inside a transaction snapshot and batched row insertion
//! (`insert_fork_plan_rows`) preserving attachment and metadata bindings.

use std::collections::{HashMap, HashSet};

use bistre_protocol::{
    BistreResult, DagNode, DagRef, IdRefRewriter, NodeId, NodePayload, NodeRecord,
};
use rusqlite::{Connection, params};
use uuid::Uuid;

use crate::node_lookup::SnapshotConn;
use crate::thread_repo::exec_cached;

/// Attachment row prepared for batch insertion during `fork_thread`.
pub(crate) struct ForkAttachmentRow {
    pub(crate) id: String,
    pub(crate) node_id: String,
    pub(crate) kind: String,
    pub(crate) filename: String,
    pub(crate) mime_type: String,
    pub(crate) byte_len: i64,
    pub(crate) sha256: String,
    pub(crate) storage_rel_path: String,
    pub(crate) extracted_text: String,
    pub(crate) created_at_ms: i64,
}

/// Full fork payload prepared inside the SQLite write transaction snapshot.
pub(crate) struct PreparedForkPlan {
    pub(crate) new_thread_id: String,
    pub(crate) head_id: Option<NodeId>,
    pub(crate) dag_nodes: Vec<(DagNode, String)>,
    pub(crate) attachments: Vec<ForkAttachmentRow>,
    pub(crate) carried_kv: Vec<(String, String)>,
}

/// Precomputes a fork plan for `leaf_id`, preserving full DAG `kind`, `payload_json`, and folded
/// branch subgraphs for DAG-backed threads while falling back to linear `NodeRecord` copying for
/// legacy non-DAG rows (`payload_json IS NULL`).
pub(crate) fn prepare_fork_plan_for_leaf(
    snap: SnapshotConn<'_>,
    thread_id: &str,
    leaf_id: &str,
    carried_kv: &[&str],
) -> BistreResult<PreparedForkPlan> {
    let has_payload: Option<bool> = crate::query_opt(
        &snap,
        "SELECT payload_json IS NOT NULL FROM nodes WHERE thread_id = ?1 AND id = ?2",
        params![thread_id, leaf_id],
        |r| r.get(0),
    )?;
    let Some(is_dag) = has_payload else {
        return Err(crate::durability::not_found());
    };
    if is_dag {
        return prepare_dag_fork_plan_on(snap, thread_id, leaf_id, carried_kv);
    }
    let branch = crate::thread_queries::list_branch_on(&snap, thread_id, leaf_id)?;
    if branch.last().map(|n| n.id.as_str()) != Some(leaf_id) {
        return Err(crate::durability::not_found());
    }
    prepare_fork_plan_on(snap, thread_id, branch, carried_kv)
}

fn collect_reachable_dag_subgraph(
    snap: SnapshotConn<'_>,
    thread_id: &str,
    leaf_id: &str,
) -> BistreResult<(NodeId, Vec<DagNode>)> {
    let leaf_node_id = NodeId::parse(leaf_id).map_err(|_| crate::durability::not_found())?;
    let all_vec = crate::dag::list_dag_nodes_on(snap, thread_id, None)?;
    let mut index_by_id: HashMap<NodeId, usize> = HashMap::with_capacity(all_vec.len());
    for (idx, node) in all_vec.iter().enumerate() {
        index_by_id.insert(node.id, idx);
    }
    let Some(&leaf_idx) = index_by_id.get(&leaf_node_id) else {
        return Err(crate::durability::not_found());
    };
    let mut visited = vec![false; all_vec.len()];
    let mut stack = vec![leaf_idx];
    let mut reachable_count = 0_usize;
    while let Some(idx) = stack.pop() {
        let Some(slot) = visited.get_mut(idx) else {
            continue;
        };
        if *slot {
            continue;
        }
        *slot = true;
        reachable_count += 1;
        let Some(node) = all_vec.get(idx) else {
            continue;
        };
        for p in &node.parents {
            if let Some(&p_idx) = index_by_id.get(p) {
                stack.push(p_idx);
            }
        }
        if let NodePayload::BranchFold {
            folded_branch_head, ..
        } = node.payload
            && let Some(&f_idx) = index_by_id.get(&folded_branch_head)
        {
            stack.push(f_idx);
        }
    }
    let mut ordered = Vec::with_capacity(reachable_count);
    for (keep, node) in visited.into_iter().zip(all_vec) {
        if keep {
            ordered.push(node);
        }
    }
    Ok((leaf_node_id, toposort_reachable_nodes(ordered)?))
}

fn toposort_reachable_nodes(items: Vec<DagNode>) -> BistreResult<Vec<DagNode>> {
    // Fast path: rows in `created_at_ms ASC, rowid ASC` order are already topologically sorted for normal DAGs.
    let mut seen: HashSet<NodeId> = HashSet::with_capacity(items.len());
    let mut already_sorted = true;
    for node in &items {
        let deps_ready = node.parents.iter().all(|p| seen.contains(p))
            && match node.payload {
                NodePayload::BranchFold {
                    folded_branch_head, ..
                } => seen.contains(&folded_branch_head),
                _ => true,
            };
        if !deps_ready {
            already_sorted = false;
            break;
        }
        seen.insert(node.id);
    }
    if already_sorted {
        return Ok(items);
    }
    let mut by_id: HashMap<String, DagNode> = HashMap::with_capacity(items.len());
    for node in items {
        by_id.insert(node.id.to_hex().as_str().to_owned(), node);
    }
    let id_strings: Vec<String> = by_id.keys().cloned().collect();
    let id_set: HashSet<&str> = id_strings.iter().map(String::as_str).collect();
    crate::dag::mutations::toposort_subset(by_id, &id_set)
}

fn prepare_dag_fork_plan_on(
    snap: SnapshotConn<'_>,
    thread_id: &str,
    leaf_id: &str,
    carried_kv: &[&str],
) -> BistreResult<PreparedForkPlan> {
    let (leaf_node_id, ordered) = collect_reachable_dag_subgraph(snap, thread_id, leaf_id)?;
    let new_thread_id = Uuid::now_v7().to_string();
    let (mut attachments, att_replacements) =
        load_fork_attachments_for_dag(&snap, thread_id, &ordered)?;

    let needs_rewrites = !carried_kv.is_empty()
        || ordered.iter().any(|n| {
            matches!(
                &n.payload,
                NodePayload::Message {
                    provider_meta_json: Some(_),
                    ..
                }
            )
        });
    let mut replacements: Vec<(String, String)> = if needs_rewrites {
        let mut r = Vec::with_capacity(ordered.len() + att_replacements.len() + 1);
        r.push((thread_id.to_owned(), new_thread_id.clone()));
        r.extend(att_replacements);
        r
    } else {
        Vec::new()
    };

    let mut node_id_map: HashMap<NodeId, NodeId> = HashMap::with_capacity(ordered.len());
    let mut dag_nodes = Vec::with_capacity(ordered.len());
    for node in ordered {
        let new_parents: Vec<NodeId> = node
            .parents
            .iter()
            .filter_map(|p| node_id_map.get(p).copied())
            .collect();
        let new_payload = match node.payload {
            NodePayload::Message {
                role,
                content,
                provider_meta_json,
                sub_run_id,
                legacy_node_id,
            } => NodePayload::Message {
                role,
                content,
                provider_meta_json: provider_meta_json
                    .map(|meta| IdRefRewriter::new(&replacements).rewrite(meta)),
                sub_run_id,
                legacy_node_id: legacy_node_id.map(|_| Uuid::now_v7().to_string()),
            },
            NodePayload::BranchFold {
                summary,
                folded_branch_head,
                folded_count,
            } => {
                let mapped_head = node_id_map
                    .get(&folded_branch_head)
                    .copied()
                    .ok_or_else(crate::durability::not_found)?;
                NodePayload::BranchFold {
                    summary,
                    folded_branch_head: mapped_head,
                    folded_count,
                }
            }
            other => other,
        };
        let (new_node, payload_json) = DagNode::new_with_payload_json(
            new_thread_id.clone(),
            new_parents,
            new_payload,
            node.created_at_ms,
        )?;
        if needs_rewrites {
            replacements.push((
                node.id.to_hex().as_str().to_owned(),
                new_node.id.to_hex().as_str().to_owned(),
            ));
        }
        node_id_map.insert(node.id, new_node.id);
        dag_nodes.push((new_node, payload_json));
    }

    for att in &mut attachments {
        if let Ok(old_id) = NodeId::parse(att.node_id.as_str())
            && let Some(new_node_id) = node_id_map.get(&old_id)
        {
            new_node_id.to_hex().as_str().clone_into(&mut att.node_id);
        }
    }
    let carried_kv_out =
        rewrite_carried_kv(&snap, thread_id, &new_thread_id, carried_kv, &replacements)?;
    let head_id = node_id_map.get(&leaf_node_id).copied();
    Ok(PreparedForkPlan {
        new_thread_id,
        head_id,
        dag_nodes,
        attachments,
        carried_kv: carried_kv_out,
    })
}

fn load_fork_attachments_for_dag(
    conn: &Connection,
    source_thread_id: &str,
    ordered: &[DagNode],
) -> BistreResult<LoadedAttachments> {
    let rows = query_thread_attachments(conn, source_thread_id)?;
    if rows.is_empty() {
        return Ok((Vec::new(), Vec::new()));
    }
    let branch_ids: HashSet<NodeId> = ordered.iter().map(|n| n.id).collect();
    let mut out = Vec::new();
    let mut att_replacements = Vec::new();
    for mut att in rows {
        let Ok(parsed) = NodeId::parse(att.node_id.as_str()) else {
            continue;
        };
        if !branch_ids.contains(&parsed) {
            continue;
        }
        let new_att_id = Uuid::now_v7().to_string();
        att_replacements.push((att.id, new_att_id.clone()));
        att.id = new_att_id;
        out.push(att);
    }
    Ok((out, att_replacements))
}

fn rewrite_carried_kv(
    conn: &Connection,
    thread_id: &str,
    new_thread_id: &str,
    carried_kv: &[&str],
    replacements: &[(String, String)],
) -> BistreResult<Vec<(String, String)>> {
    if carried_kv.is_empty() {
        return Ok(Vec::new());
    }
    let rewriter = IdRefRewriter::new(replacements);
    let mut out = Vec::new();
    for prefix in carried_kv {
        if let Some(val) =
            crate::boot_snapshot::get_kv_meta_on(conn, &format!("{prefix}{thread_id}"))?
        {
            out.push((format!("{prefix}{new_thread_id}"), rewriter.rewrite(val)));
        }
    }
    Ok(out)
}

/// Prepares content-addressed DAG nodes, attachment IDs, rewritten metadata, and carried
/// `kv_meta` rows inside a snapshot for legacy non-DAG branch forks.
pub(crate) fn prepare_fork_plan_on(
    snap: SnapshotConn<'_>,
    thread_id: &str,
    branch: Vec<NodeRecord>,
    carried_kv: &[&str],
) -> BistreResult<PreparedForkPlan> {
    let new_thread_id = Uuid::now_v7().to_string();
    let branch_ids: HashSet<&str> = branch.iter().map(|n| n.id.as_str()).collect();
    let (mut attachments, att_replacements) = load_fork_attachments(&snap, thread_id, &branch_ids)?;

    let mut replacements: Vec<(String, String)> =
        Vec::with_capacity(branch.len() + att_replacements.len() + 1);
    replacements.push((thread_id.to_owned(), new_thread_id.clone()));
    replacements.extend(att_replacements);

    let mut node_id_map: HashMap<String, String> = HashMap::with_capacity(branch.len());
    let mut dag_nodes = Vec::with_capacity(branch.len());
    let mut prev_id: Option<NodeId> = None;
    for node in branch {
        let provider_meta_json = node
            .provider_meta_json
            .map(|meta| IdRefRewriter::new(&replacements).rewrite(meta));
        let payload = NodePayload::Message {
            role: node.role,
            content: node.content,
            provider_meta_json,
            sub_run_id: None,
            legacy_node_id: Some(Uuid::now_v7().to_string()),
        };
        let parents: Vec<NodeId> = prev_id.into_iter().collect();
        let (dag_node, payload_json) = DagNode::new_with_payload_json(
            new_thread_id.clone(),
            parents,
            payload,
            node.created_at_ms,
        )?;
        let new_id_str = dag_node.id.to_hex().as_str().to_owned();
        replacements.push((node.id.clone(), new_id_str.clone()));
        node_id_map.insert(node.id, new_id_str);
        prev_id = Some(dag_node.id);
        dag_nodes.push((dag_node, payload_json));
    }

    for att in &mut attachments {
        if let Some(new_node_id) = node_id_map.get(att.node_id.as_str()) {
            new_node_id.clone_into(&mut att.node_id);
        }
    }

    let carried_kv_out =
        rewrite_carried_kv(&snap, thread_id, &new_thread_id, carried_kv, &replacements)?;
    let head_id = dag_nodes.last().map(|(n, _)| n.id);
    Ok(PreparedForkPlan {
        new_thread_id,
        head_id,
        dag_nodes,
        attachments,
        carried_kv: carried_kv_out,
    })
}

type LoadedAttachments = (Vec<ForkAttachmentRow>, Vec<(String, String)>);

fn query_thread_attachments(
    conn: &Connection,
    source_thread_id: &str,
) -> BistreResult<Vec<ForkAttachmentRow>> {
    crate::query_all(
        conn,
        "SELECT id, node_id, kind, filename, mime_type, byte_len, sha256, storage_rel_path, extracted_text, created_at_ms FROM attachments WHERE thread_id = ?1 AND node_id IS NOT NULL",
        [source_thread_id],
        |row| {
            Ok(ForkAttachmentRow {
                id: row.get(0)?,
                node_id: row.get(1)?,
                kind: row.get(2)?,
                filename: row.get(3)?,
                mime_type: row.get(4)?,
                byte_len: row.get(5)?,
                sha256: row.get(6)?,
                storage_rel_path: row.get(7)?,
                extracted_text: row.get(8)?,
                created_at_ms: row.get(9)?,
            })
        },
    )
}

fn load_fork_attachments(
    conn: &Connection,
    source_thread_id: &str,
    branch_ids: &HashSet<&str>,
) -> BistreResult<LoadedAttachments> {
    let rows = query_thread_attachments(conn, source_thread_id)?;

    let mut out = Vec::new();
    let mut att_replacements = Vec::new();
    for mut att in rows {
        if !branch_ids.contains(att.node_id.as_str()) {
            continue;
        }
        let new_att_id = Uuid::now_v7().to_string();
        att_replacements.push((att.id, new_att_id.clone()));
        att.id = new_att_id;
        out.push(att);
    }
    Ok((out, att_replacements))
}

/// Inserts precomputed forked DAG nodes, edges, `main` ref, attachments, and carried `kv_meta`
/// rows inside `tx`.
pub(crate) fn insert_fork_plan_rows(
    tx: &rusqlite::Transaction<'_>,
    plan: &PreparedForkPlan,
    now: i64,
) -> BistreResult<()> {
    crate::dag::insert_verified_dag_nodes_batch_in_tx(tx, &plan.dag_nodes)?;
    if let Some(head_id) = plan.head_id {
        crate::dag::upsert_dag_ref_in_tx(
            tx,
            &DagRef {
                thread_id: plan.new_thread_id.clone(),
                ref_name: "main".to_owned(),
                head_node_id: head_id,
                updated_at_ms: now,
            },
        )?;
    }
    for att in &plan.attachments {
        exec_cached(
            tx,
            "INSERT INTO attachments (id, thread_id, node_id, kind, filename, mime_type, byte_len, sha256, storage_rel_path, extracted_text, created_at_ms) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
            params![
                &att.id,
                &plan.new_thread_id,
                &att.node_id,
                &att.kind,
                &att.filename,
                &att.mime_type,
                att.byte_len,
                &att.sha256,
                &att.storage_rel_path,
                &att.extracted_text,
                att.created_at_ms
            ],
        )?;
    }
    for (key, value) in &plan.carried_kv {
        crate::boot_snapshot::set_kv_meta_on(tx, key, value)?;
    }
    Ok(())
}
