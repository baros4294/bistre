//! Temp-table staging and unified `doomed_nodes` purge helpers for DAG mutations.

use bistre_protocol::BistreResult;
use rusqlite::{Transaction, params};

use super::super::build_multi_values_sql;
use crate::MAX_BRANCH_DEPTH;
use crate::durability::{exec_batch, map_sqlite_err};
use crate::thread_repo::exec_cached;

const TEMP_ID_CHUNK: usize = 256;
const TEMP_REMAP_CHUNK: usize = 128;

const INIT_DOOMED_NODES_SQL: &str =
    "CREATE TEMP TABLE IF NOT EXISTS doomed_nodes (id TEXT PRIMARY KEY); DELETE FROM doomed_nodes;";

/// Creates (if needed) and clears `table`, then batch-inserts `ids` into it.
pub(super) fn populate_temp_ids<'a>(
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

/// Creates (if needed) and clears `remap_node_ids`, then batch-inserts `(old_id, new_id)` pairs.
pub(super) fn populate_temp_remap(
    tx: &Transaction<'_>,
    pairs: &[(&str, String)],
) -> BistreResult<()> {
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

/// Stages `node_id` and all of its DAG descendants within `thread_id` into temp table `doomed_nodes`.
pub(super) fn populate_doomed_subtree_in_tx(
    tx: &Transaction<'_>,
    thread_id: &str,
    node_id: &str,
) -> BistreResult<()> {
    exec_batch(tx, INIT_DOOMED_NODES_SQL)?;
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
    Ok(())
}

/// Stages every node belonging to `thread_id` into temp table `doomed_nodes`.
pub(super) fn populate_doomed_thread_in_tx(
    tx: &Transaction<'_>,
    thread_id: &str,
) -> BistreResult<()> {
    exec_batch(tx, INIT_DOOMED_NODES_SQL)?;
    exec_cached(
        tx,
        "INSERT OR IGNORE INTO doomed_nodes (id) SELECT id FROM nodes WHERE thread_id = ?1",
        [thread_id],
    )?;
    Ok(())
}

/// Purges side-table rows (`attachments`, `todo_items` anchors, `workspace_checkpoints`) for
/// every ID staged in `doomed_nodes`. Does not clear `doomed_nodes`.
pub(super) fn purge_doomed_side_tables_in_tx(
    tx: &Transaction<'_>,
    thread_id: &str,
) -> BistreResult<()> {
    for sql in [
        "DELETE FROM attachments WHERE thread_id = ?1 AND node_id IN (SELECT id FROM doomed_nodes)",
        "UPDATE todo_items SET created_at_node_id = NULL WHERE thread_id = ?1 AND created_at_node_id IN (SELECT id FROM doomed_nodes)",
        "UPDATE todo_items SET completed_at_node_id = NULL WHERE thread_id = ?1 AND completed_at_node_id IN (SELECT id FROM doomed_nodes)",
        "DELETE FROM workspace_checkpoints WHERE thread_id = ?1 AND node_id IN (SELECT id FROM doomed_nodes)",
        "UPDATE agent_runs SET root_node_id = NULL WHERE thread_id = ?1 AND root_node_id IN (SELECT id FROM doomed_nodes)",
    ] {
        exec_cached(tx, sql, [thread_id])?;
    }
    Ok(())
}

/// Purges graph and search index rows (`dag_edges`, `nodes.parent_id`, FTS/CJK indexes, and
/// `nodes`) for every ID staged in `doomed_nodes` without touching side-table rows, then clears
/// `doomed_nodes`. Callers must remove or update any `dag_refs` pointing into `doomed_nodes`
/// before invoking this helper.
pub(super) fn purge_doomed_graph_in_tx(
    tx: &Transaction<'_>,
    thread_id: &str,
    fts_active: bool,
) -> BistreResult<usize> {
    for sql in [
        "DELETE FROM dag_edges WHERE thread_id = ?1 AND (child_id IN (SELECT id FROM doomed_nodes) OR parent_id IN (SELECT id FROM doomed_nodes))",
        "UPDATE nodes SET parent_id = NULL WHERE thread_id = ?1 AND id IN (SELECT id FROM doomed_nodes)",
    ] {
        exec_cached(tx, sql, [thread_id])?;
    }
    crate::search::delete_fts_for_doomed_nodes_in_tx(tx, thread_id, fts_active)?;
    let deleted = exec_cached(
        tx,
        "DELETE FROM nodes WHERE thread_id = ?1 AND id IN (SELECT id FROM doomed_nodes)",
        [thread_id],
    )?;
    exec_cached(tx, "DELETE FROM doomed_nodes", [])?;
    Ok(deleted)
}

/// Canonical cleanup path for subtree truncation and thread clear: purges side-table rows
/// (`attachments`, `todo_items`, `workspace_checkpoints`), `dag_edges`, `nodes.parent_id`, FTS
/// indexes, and `nodes` rows for every ID staged in `doomed_nodes`, then clears `doomed_nodes`.
///
/// Callers must update or delete any `dag_refs` pointing into `doomed_nodes` before invoking this
/// helper. Returns the number of `nodes` rows deleted.
pub(super) fn purge_doomed_nodes_in_tx(
    tx: &Transaction<'_>,
    thread_id: &str,
    fts_active: bool,
) -> BistreResult<usize> {
    purge_doomed_side_tables_in_tx(tx, thread_id)?;
    purge_doomed_graph_in_tx(tx, thread_id, fts_active)
}
