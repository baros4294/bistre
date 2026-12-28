//! Thread message-node, branch, and fork repository (`impl StorageHandle`).

use std::sync::Arc;

use super::{
    BistreResult, Connection, NodeRecord, NodeRole, StorageHandle, ThreadSummary, Uuid,
    map_thread_row, now_unix_ms, params,
};
use crate::durability::not_found;

const COPY_THREAD_ROW_RETURNING_SQL: &str = "INSERT INTO threads (id, workspace_id, title, mode, topic, assistant_id, is_pinned, active_head_node_id, provider_id_override, model_id_override, system_prompt_override, temperature_milli, max_output_tokens, top_p_milli, created_at_ms, updated_at_ms) SELECT ?1, workspace_id, title, mode, topic, assistant_id, 0, ?2, provider_id_override, model_id_override, system_prompt_override, temperature_milli, max_output_tokens, top_p_milli, ?3, ?3 FROM threads WHERE id = ?4 RETURNING id, workspace_id, title, mode, topic, assistant_id, is_pinned, active_head_node_id, provider_id_override, model_id_override, system_prompt_override, temperature_milli, max_output_tokens, top_p_milli, created_at_ms, updated_at_ms";

impl StorageHandle {
    /// Appends a new canonical DAG node to `thread_id`, updating `active_head_node_id` and `updated_at_ms` atomically.
    pub fn append_node(
        &self,
        thread_id: String,
        parent_id: Option<String>,
        role: NodeRole,
        content: String,
        provider_meta_json: Option<String>,
    ) -> BistreResult<NodeRecord> {
        let node = NodeRecord {
            id: Uuid::now_v7().to_string(),
            thread_id,
            parent_id,
            role,
            content,
            provider_meta_json,
            created_at_ms: now_unix_ms(),
        };
        let shared = Arc::clone(&self.shared);
        self.write_node_change_tx(move |tx| {
            let mut persisted = node.clone();
            crate::thread_commit::append_thread_node(tx, &mut persisted, shared.fts_active())?;
            Ok(persisted)
        })
    }

    /// Lists all DAG nodes belonging to `thread_id` ordered chronologically by insertion (`rowid ASC`).
    pub fn list_nodes(&self, thread_id: &str) -> BistreResult<Vec<NodeRecord>> {
        crate::query_all(
            &*self.open_reader()?,
            "SELECT id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms FROM nodes WHERE thread_id = ?1 ORDER BY rowid ASC",
            [thread_id],
            map_node_row,
        )
    }

    /// The newest `limit` (1..=500) of `thread_id`'s messages that carry files, newest first,
    /// with their text left out (`content` is empty).
    pub fn list_nodes_with_files(
        &self,
        thread_id: &str,
        limit: usize,
    ) -> BistreResult<Vec<NodeRecord>> {
        list_nodes_with_files_on(&*self.open_reader()?, thread_id, limit)
    }

    /// A page of `thread_id`'s nodes, oldest first: the newest `limit` (1..=500) written before
    /// the node `before_node_id`, or the newest overall without it. Paging by write order never
    /// skips nodes that share a timestamp. A `before_node_id` that is not in the thread is
    /// `StorageNotFound`.
    pub fn list_nodes_window(
        &self,
        thread_id: &str,
        before_node_id: Option<&str>,
        limit: usize,
    ) -> BistreResult<Vec<NodeRecord>> {
        crate::thread_queries::list_nodes_window_on(
            &*self.open_reader()?,
            thread_id,
            before_node_id,
            limit,
        )
        .map(|(nodes, _)| nodes)
    }

    /// Returns a monotonic history revision (`MAX(rowid)`, or `0` when empty) for `thread_id`,
    /// enabling lag-free unread badges (`last_viewed_rev` vs `history_rev`) without reloading nodes.
    pub fn thread_history_rev(&self, thread_id: &str) -> BistreResult<i64> {
        thread_history_rev_on(&*self.open_reader()?, thread_id)
    }

    /// Deletes a single DAG node cleanly, re-hashing descendants and updating `dag_refs` and `active_head_node_id`.
    pub fn delete_node(&self, thread_id: String, node_id: String) -> BistreResult<()> {
        let now = now_unix_ms();
        self.run_node_delete(move |tx, fts_active| {
            crate::dag::mutations::delete_node_in_tx(tx, &thread_id, &node_id, now, fts_active)?;
            Ok(true)
        })
    }

    /// Copies the branch that ends at `leaf_id` into a new chat with the source chat's title
    /// and settings, and returns it. Every message gets a new content-addressed DAG id, references
    /// to the old ids in its metadata are rewritten to the new ones, and the files sent with the
    /// messages are shared (attachment rows are copied; the stored files are never deleted per chat).
    /// Each `kv_meta` value at `<prefix><thread_id>` for a prefix in `carried_kv` is copied
    /// to `<prefix><new id>` with the same rewrite.
    pub fn fork_thread(
        &self,
        thread_id: &str,
        leaf_id: &str,
        carried_kv: &[&str],
    ) -> BistreResult<ThreadSummary> {
        let source_id = thread_id.to_owned();
        let leaf_id = leaf_id.to_owned();
        let carried_kv: Vec<String> = carried_kv.iter().map(|&s| s.to_owned()).collect();
        let now = now_unix_ms();
        let shared = Arc::clone(&self.shared);
        self.write_node_change_tx(move |tx| {
            let carried_refs: Vec<&str> = carried_kv.iter().map(String::as_str).collect();
            let snap = crate::node_lookup::SnapshotConn::from_tx(tx);
            let plan = crate::fork_plan::prepare_fork_plan_for_leaf(
                snap,
                &source_id,
                &leaf_id,
                &carried_refs,
            )?;
            let head_hex = plan.head_id.map(|id| id.to_hex());
            let summary = copy_thread_row_returning(
                tx,
                &plan.new_thread_id,
                head_hex.as_deref(),
                now,
                &source_id,
            )?;
            let fts_active = shared.fts_active();
            crate::fork_plan::insert_fork_plan_rows(tx, &plan, now, fts_active)?;
            Ok(summary)
        })
    }

    /// Deletes `node_id` with every message after it (all its replies and their branches) and
    /// the attachment rows of those messages, in one transaction. The active head and `dag_refs`
    /// move to the node's parent when it was among them.
    pub fn delete_from_node(&self, thread_id: String, node_id: String) -> BistreResult<()> {
        let now = now_unix_ms();
        self.run_node_delete(move |tx, fts_active| {
            crate::dag::mutations::delete_from_node_in_tx(
                tx, &thread_id, &node_id, now, fts_active,
            )?;
            Ok(true)
        })
    }

    /// Deletes every message of a chat and their attachment rows, keeping the chat itself
    /// with its title and settings.
    pub fn clear_thread_messages(&self, thread_id: String) -> BistreResult<()> {
        let now = now_unix_ms();
        self.run_node_delete(move |tx, fts_active| {
            crate::dag::mutations::clear_thread_messages_in_tx(tx, &thread_id, now, fts_active)
        })
    }

    fn run_node_delete<F>(&self, mut f: F) -> BistreResult<()>
    where
        F: FnMut(&rusqlite::Transaction<'_>, bool) -> BistreResult<bool> + Send + 'static,
    {
        let shared = Arc::clone(&self.shared);
        self.write_node_change_tx(move |tx| {
            let fts_active = shared.fts_active();
            let _removed = f(tx, fts_active)?;
            Ok(())
        })
    }
}

fn copy_thread_row_returning(
    tx: &rusqlite::Transaction<'_>,
    new_thread_id: &str,
    head_id: Option<&str>,
    now: i64,
    source_id: &str,
) -> BistreResult<ThreadSummary> {
    crate::query_opt(
        tx,
        COPY_THREAD_ROW_RETURNING_SQL,
        params![new_thread_id, head_id, now, source_id],
        map_thread_row,
    )?
    .ok_or_else(not_found)
}

pub(crate) fn map_node_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<NodeRecord> {
    let role = crate::query_util::parse_sql_enum(
        3,
        row.get_ref(3)?.as_str()?,
        NodeRole::try_parse,
        "node_role",
    )?;
    Ok(NodeRecord {
        id: row.get(0)?,
        thread_id: row.get(1)?,
        parent_id: row.get(2)?,
        role,
        content: row.get(4)?,
        provider_meta_json: row.get(5)?,
        created_at_ms: row.get(6)?,
    })
}

pub(crate) fn list_nodes_with_files_on(
    conn: &Connection,
    thread_id: &str,
    limit: usize,
) -> BistreResult<Vec<NodeRecord>> {
    let cap = i64::try_from(limit.clamp(1, 500)).unwrap_or(500);
    crate::query_all(
        conn,
        crate::node_lookup::LIST_NODES_WITH_FILES_SQL,
        params![thread_id, cap],
        |row| {
            Ok(NodeRecord {
                id: row.get(0)?,
                thread_id: row.get(1)?,
                parent_id: row.get(2)?,
                role: crate::query_util::parse_sql_enum(
                    3,
                    &row.get::<_, String>(3)?,
                    NodeRole::try_parse,
                    "node_role",
                )?,
                content: String::new(),
                provider_meta_json: row.get(4)?,
                created_at_ms: row.get(5)?,
            })
        },
    )
}

pub(crate) fn thread_history_rev_on(conn: &Connection, thread_id: &str) -> BistreResult<i64> {
    crate::query_one(
        conn,
        "SELECT COALESCE(MAX(rowid), 0) FROM nodes WHERE thread_id = ?1",
        [thread_id],
        |row| row.get(0),
    )
}
