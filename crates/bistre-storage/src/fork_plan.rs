//! Precomputed thread fork plan (`prepare_fork_plan_on` outside `BEGIN IMMEDIATE`) and batched
//! row insertion (`insert_fork_plan_rows`) preserving attachment & metadata bindings (`A-123`).

use std::collections::HashMap;

use bistre_protocol::{BistreResult, IdRefRewriter, NodeRecord};
use rusqlite::{Connection, OptionalExtension, params};
use uuid::Uuid;

use crate::durability::map_sqlite_err;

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

/// Precomputed node row prepared outside `BEGIN IMMEDIATE` for `fork_thread`.
pub(crate) struct ForkNodeRow {
    pub(crate) id: String,
    pub(crate) parent_id: Option<String>,
    pub(crate) role: &'static str,
    pub(crate) content: String,
    pub(crate) provider_meta_json: Option<String>,
    pub(crate) created_at_ms: i64,
}

/// Full fork payload precomputed outside the SQLite write transaction (`A-123`).
pub(crate) struct PreparedForkPlan {
    pub(crate) new_thread_id: String,
    pub(crate) head_id: Option<String>,
    pub(crate) nodes: Vec<ForkNodeRow>,
    pub(crate) attachments: Vec<ForkAttachmentRow>,
    pub(crate) carried_kv: Vec<(String, String)>,
}

/// Precomputes node IDs, attachment IDs, rewritten metadata, and carried `kv_meta` rows on one
/// pooled reader outside `BEGIN IMMEDIATE` so `fork_thread` holds the write lock only for inserts.
pub(crate) fn prepare_fork_plan_on(
    conn: &Connection,
    thread_id: &str,
    branch: Vec<NodeRecord>,
    carried_kv: &[&str],
) -> BistreResult<PreparedForkPlan> {
    let new_thread_id = Uuid::now_v7().to_string();
    let new_node_ids: Vec<String> = (0..branch.len())
        .map(|_| Uuid::now_v7().to_string())
        .collect();
    let node_id_map: HashMap<&str, &str> = branch
        .iter()
        .zip(&new_node_ids)
        .map(|(old, new)| (old.id.as_str(), new.as_str()))
        .collect();

    let (attachments, att_replacements) =
        load_and_remap_fork_attachments(conn, thread_id, &node_id_map)?;

    let mut replacements: Vec<(String, String)> =
        Vec::with_capacity(branch.len() + att_replacements.len() + 1);
    replacements.push((thread_id.to_owned(), new_thread_id.clone()));
    for (old, new) in branch.iter().zip(&new_node_ids) {
        replacements.push((old.id.clone(), new.clone()));
    }
    replacements.extend(att_replacements);
    let rewriter = IdRefRewriter::new(&replacements);

    let head_id = new_node_ids.last().cloned();
    let mut nodes = Vec::with_capacity(branch.len());
    let mut prev_id: Option<String> = None;
    for (node, new_id) in branch.into_iter().zip(new_node_ids) {
        let provider_meta_json = node.provider_meta_json.map(|meta| rewriter.rewrite(meta));
        let next_prev = Some(new_id.clone());
        nodes.push(ForkNodeRow {
            id: new_id,
            parent_id: prev_id,
            role: node.role.as_str(),
            content: node.content,
            provider_meta_json,
            created_at_ms: node.created_at_ms,
        });
        prev_id = next_prev;
    }

    let carried =
        load_and_remap_carried_kv(conn, thread_id, &new_thread_id, carried_kv, &rewriter)?;
    Ok(PreparedForkPlan {
        new_thread_id,
        head_id,
        nodes,
        attachments,
        carried_kv: carried,
    })
}

type RemappedAttachments = (Vec<ForkAttachmentRow>, Vec<(String, String)>);

fn load_and_remap_fork_attachments(
    conn: &Connection,
    source_thread_id: &str,
    node_id_map: &HashMap<&str, &str>,
) -> BistreResult<RemappedAttachments> {
    let mut stmt = conn
        .prepare_cached(
            "SELECT id, node_id, kind, filename, mime_type, byte_len, sha256,
                    storage_rel_path, extracted_text, created_at_ms
             FROM attachments WHERE thread_id = ?1 AND node_id IS NOT NULL",
        )
        .map_err(map_sqlite_err)?;
    let rows = stmt
        .query_map([source_thread_id], |row| {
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
        })
        .map_err(map_sqlite_err)?;

    let mut out = Vec::new();
    let mut att_replacements = Vec::new();
    for row in rows {
        let mut att = row.map_err(map_sqlite_err)?;
        let Some(&new_node_id) = node_id_map.get(att.node_id.as_str()) else {
            continue;
        };
        let new_att_id = Uuid::now_v7().to_string();
        att_replacements.push((att.id, new_att_id.clone()));
        att.id = new_att_id;
        new_node_id.clone_into(&mut att.node_id);
        out.push(att);
    }
    Ok((out, att_replacements))
}

fn load_and_remap_carried_kv(
    conn: &Connection,
    source_thread_id: &str,
    new_thread_id: &str,
    carried_kv: &[&str],
    rewriter: &IdRefRewriter<'_>,
) -> BistreResult<Vec<(String, String)>> {
    if carried_kv.is_empty() {
        return Ok(Vec::new());
    }
    let mut stmt = conn
        .prepare_cached("SELECT value FROM kv_meta WHERE key = ?1")
        .map_err(map_sqlite_err)?;
    let mut out = Vec::new();
    for prefix in carried_kv {
        let src_key = format!("{prefix}{source_thread_id}");
        let raw: Option<String> = stmt
            .query_row([&src_key], |row| row.get(0))
            .optional()
            .map_err(map_sqlite_err)?;
        if let Some(val) = raw {
            out.push((format!("{prefix}{new_thread_id}"), rewriter.rewrite(val)));
        }
    }
    Ok(out)
}

/// Inserts precomputed forked nodes, attachments, and carried `kv_meta` rows inside `tx`.
pub(crate) fn insert_fork_plan_rows(
    tx: &rusqlite::Transaction<'_>,
    plan: &PreparedForkPlan,
) -> BistreResult<()> {
    if !plan.nodes.is_empty() {
        let mut ins_node = tx
            .prepare_cached(
                "INSERT INTO nodes (id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            )
            .map_err(map_sqlite_err)?;
        for node in &plan.nodes {
            ins_node
                .execute(params![
                    &node.id,
                    &plan.new_thread_id,
                    &node.parent_id,
                    node.role,
                    &node.content,
                    &node.provider_meta_json,
                    node.created_at_ms
                ])
                .map_err(map_sqlite_err)?;
        }
    }
    if !plan.attachments.is_empty() {
        let mut ins_att = tx
            .prepare_cached(
                "INSERT INTO attachments (id, thread_id, node_id, kind, filename, mime_type,
                     byte_len, sha256, storage_rel_path, extracted_text, created_at_ms)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
            )
            .map_err(map_sqlite_err)?;
        for att in &plan.attachments {
            ins_att
                .execute(params![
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
                ])
                .map_err(map_sqlite_err)?;
        }
    }
    if !plan.carried_kv.is_empty() {
        let mut ins_kv = tx
            .prepare_cached("INSERT OR REPLACE INTO kv_meta (key, value) VALUES (?1, ?2)")
            .map_err(map_sqlite_err)?;
        for (key, value) in &plan.carried_kv {
            ins_kv
                .execute(params![key, value])
                .map_err(map_sqlite_err)?;
        }
    }
    Ok(())
}
