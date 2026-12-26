//! Thread and message-tree repository (`impl StorageHandle`): threads, nodes, branches, and compaction summaries.

use super::{
    BistreResult, Connection, DEFAULT_ASSISTANT_ID, DEFAULT_WORKSPACE_ID, DiagnosticKey,
    NodeRecord, NodeRole, StorageHandle, ThreadMode, ThreadPatch, ThreadSummary, Uuid,
    clean_opt_string, map_sqlite_err, map_thread_row, normalize_topic, now_unix_ms, params, schema,
};
use crate::durability::{err_detail, exec_batch, not_found};

pub(crate) const THREAD_SELECT: &str = "SELECT id, workspace_id, title, mode, topic, assistant_id, is_pinned, active_head_node_id, provider_id_override, model_id_override, system_prompt_override, temperature_milli, max_output_tokens, top_p_milli, created_at_ms, updated_at_ms FROM threads";

/// Canonical per-thread `kv_meta` key prefixes removed via indexed PK lookups on `delete_thread`.
pub(crate) const THREAD_KV_PREFIXES: [&str; 10] = [
    "thread_todos:",
    "thread_reply_prefill:",
    "thread.last_viewed_rev:",
    "thread_pinned_nodes:",
    "thread_spend_limit:",
    "thread_context_start:",
    "thread_excluded:",
    "thread_masked_tools:",
    "thread_goal:",
    "thread_persistent:",
];

fn apply_thread_patch(
    mut t: ThreadSummary,
    patch: ThreadPatch,
    now: i64,
) -> BistreResult<ThreadSummary> {
    if let Some(raw) = patch.title {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Err(err_detail(
                DiagnosticKey::InvalidInput,
                "empty_thread_title",
            ));
        }
        trimmed.clone_into(&mut t.title);
    }
    if let Some(topic) = patch.topic.as_deref() {
        t.topic = normalize_topic(Some(topic));
    }
    if let Some(aid) = patch
        .assistant_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        aid.clone_into(&mut t.assistant_id);
    }
    if let Some(raw) = patch.workspace_id {
        let s = raw.trim();
        (if s.is_empty() {
            DEFAULT_WORKSPACE_ID
        } else {
            s
        })
        .clone_into(&mut t.workspace_id);
    }
    t.mode = patch.mode.unwrap_or(t.mode);
    t.is_pinned = patch.is_pinned.unwrap_or(t.is_pinned);
    for (dst, src) in [
        (&mut t.provider_id_override, patch.provider_id_override),
        (&mut t.model_id_override, patch.model_id_override),
        (&mut t.system_prompt_override, patch.system_prompt_override),
    ] {
        if let Some(opt) = src {
            *dst = clean_opt_string(opt);
        }
    }
    let refs = (
        &mut t.temperature_milli,
        &mut t.max_output_tokens,
        &mut t.top_p_milli,
    );
    let vals = (
        patch.temperature_milli,
        patch.max_output_tokens,
        patch.top_p_milli,
    );
    crate::catalog_repo::clamp_sampling(refs, vals);
    t.updated_at_ms = now;
    Ok(t)
}

impl StorageHandle {
    /// Creates a new thread inside `workspace_id` (or the default workspace when `None`).
    pub fn create_thread(
        &self,
        workspace_id: Option<String>,
        title: &str,
        mode: ThreadMode,
        topic: Option<&str>,
        assistant_id: Option<&str>,
    ) -> BistreResult<ThreadSummary> {
        let trimmed = title.trim().to_owned();
        if trimmed.is_empty() {
            return Err(err_detail(
                DiagnosticKey::InvalidInput,
                "empty_thread_title",
            ));
        }
        let now = now_unix_ms();
        let summary = ThreadSummary {
            id: Uuid::now_v7().to_string(),
            workspace_id: workspace_id.unwrap_or_else(|| DEFAULT_WORKSPACE_ID.to_owned()),
            title: trimmed,
            mode,
            topic: normalize_topic(topic),
            assistant_id: assistant_id
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or(DEFAULT_ASSISTANT_ID)
                .to_owned(),
            is_pinned: false,
            active_head_node_id: None,
            provider_id_override: None,
            model_id_override: None,
            system_prompt_override: None,
            temperature_milli: None,
            max_output_tokens: None,
            top_p_milli: None,
            created_at_ms: now,
            updated_at_ms: now,
        };
        self.write(move |conn| {
            exec_cached(
                conn,
                "INSERT INTO threads (id, workspace_id, title, mode, topic, assistant_id, is_pinned, active_head_node_id, created_at_ms, updated_at_ms) VALUES (?1, ?2, ?3, ?4, ?5, ?6, 0, NULL, ?7, ?7)",
                params![summary.id, summary.workspace_id, summary.title, summary.mode.as_str(), summary.topic, summary.assistant_id, now],
            )?;
            Ok(summary)
        })
    }

    /// Fetches a single thread by ID.
    pub fn get_thread(&self, thread_id: &str) -> BistreResult<Option<ThreadSummary>> {
        crate::query_opt(
            &*self.open_reader()?,
            &format!("{THREAD_SELECT} WHERE id = ?1"),
            [thread_id],
            map_thread_row,
        )
    }

    /// Updates mutable thread metadata (title, pin, topic, assistant, and per-chat overrides) atomically.
    pub fn update_thread(
        &self,
        thread_id: String,
        patch: ThreadPatch,
    ) -> BistreResult<ThreadSummary> {
        let now = now_unix_ms();
        self.write_tx(move |tx| {
            let existing = crate::query_opt(
                tx,
                &format!("{THREAD_SELECT} WHERE id = ?1"),
                [&thread_id],
                map_thread_row,
            )?
            .ok_or_else(not_found)?;

            let updated = apply_thread_patch(existing, patch, now)?;
            exec_cached(
                tx,
                "UPDATE threads SET workspace_id = ?1, title = ?2, is_pinned = ?3, topic = ?4, mode = ?5, assistant_id = ?6, provider_id_override = ?7, model_id_override = ?8, system_prompt_override = ?9, temperature_milli = ?10, max_output_tokens = ?11, top_p_milli = ?12, updated_at_ms = ?13 WHERE id = ?14",
                params![updated.workspace_id, updated.title, i64::from(updated.is_pinned), updated.topic, updated.mode.as_str(), updated.assistant_id, updated.provider_id_override, updated.model_id_override, updated.system_prompt_override, updated.temperature_milli.map(i64::from), updated.max_output_tokens.map(i64::from), updated.top_p_milli.map(i64::from), now, thread_id],
            )?;
            Ok(updated)
        })
    }

    /// Deletes a thread (and cascades its nodes and draft via FK constraints).
    /// Runs a write that changes `nodes` (and so fires the FTS triggers). If the full-text index
    /// is corrupt, the search triggers are dropped and the index marked stale in one
    /// transaction, and the write is retried once: saving messages never depends on search.
    /// The index is never rebuilt live; search falls back to a plain scan meanwhile.
    pub(crate) fn write_node_change<T, F>(&self, mut op: F) -> BistreResult<T>
    where
        T: Send + 'static,
        F: FnMut(&mut Connection) -> BistreResult<T> + Send + 'static,
    {
        let raw = self.write_node_change_erased(Box::new(move |conn| {
            Ok(Box::new(op(conn)?) as crate::ErasedValue)
        }))?;
        crate::downcast_erased(raw)
    }

    fn write_node_change_erased(&self, mut op: NodeChangeOp) -> BistreResult<crate::ErasedValue> {
        let fts_stale = std::sync::Arc::clone(&self.fts_stale);
        let cjk_index_active = std::sync::Arc::clone(&self.cjk_index_active);
        self.write_erased(Box::new(move |conn| {
            let mut retried = false;
            loop {
                match op(conn) {
                    Err(err) if !retried && err.key == DiagnosticKey::StorageSearchIndexCorrupt => {
                        retried = true;
                        recover_corrupt_search_index(conn, &fts_stale, &cjk_index_active, &err)?;
                    }
                    other => return other,
                }
            }
        }))
    }

    pub(crate) fn write_node_change_tx<T, F>(&self, mut op: F) -> BistreResult<T>
    where
        T: Send + 'static,
        F: FnMut(&rusqlite::Transaction<'_>) -> BistreResult<T> + Send + 'static,
    {
        let raw = self.write_node_change_erased(Box::new(move |conn| {
            crate::run_tx_mut_erased(conn, &mut |tx| Ok(Box::new(op(tx)?) as crate::ErasedValue))
        }))?;
        crate::downcast_erased(raw)
    }

    /// Deletes a chat and everything derived from it in one transaction.
    pub fn delete_thread(&self, thread_id: String) -> BistreResult<()> {
        let event_ring = std::sync::Arc::clone(&self.event_ring);
        let fts_stale = std::sync::Arc::clone(&self.fts_stale);
        let cjk_index_active = std::sync::Arc::clone(&self.cjk_index_active);
        self.write_node_change_tx(move |tx| {
            let fts_active = !fts_stale.load(std::sync::atomic::Ordering::Acquire);
            let cjk_active = cjk_index_active.load(std::sync::atomic::Ordering::Acquire);
            if crate::thread_batch_repo::delete_thread_rows_in_tx(
                tx, &thread_id, fts_active, cjk_active,
            )?
            .is_none()
            {
                return Err(not_found());
            }
            event_ring.purge_thread(&thread_id);
            Ok(())
        })
    }

    /// Lists threads ordered pinned first, then newest-updated first.
    pub fn list_threads(&self, workspace_id: Option<&str>) -> BistreResult<Vec<ThreadSummary>> {
        crate::thread_queries::list_threads_on(&*self.open_reader()?, workspace_id)
    }

    /// Lists a bounded page of threads ordered pinned first, then newest-updated first.
    pub fn list_threads_page(
        &self,
        workspace_id: Option<&str>,
        limit: usize,
        offset: usize,
    ) -> BistreResult<Vec<ThreadSummary>> {
        crate::thread_queries::list_threads_page_on(
            &*self.open_reader()?,
            workspace_id,
            limit,
            offset,
        )
    }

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
        self.write_node_change_tx(move |tx| {
            let mut persisted = node.clone();
            crate::thread_commit::append_thread_node(tx, &mut persisted)?;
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
        self.run_node_delete(move |tx, fts_active, cjk_active| {
            crate::dag::mutations::delete_node_in_tx(
                tx, &thread_id, &node_id, now, fts_active, cjk_active,
            )?;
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
        let cjk_index_active = std::sync::Arc::clone(&self.cjk_index_active);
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
            let cjk_active = cjk_index_active.load(std::sync::atomic::Ordering::Acquire);
            crate::fork_plan::insert_fork_plan_rows(tx, &plan, now, cjk_active)?;
            Ok(summary)
        })
    }

    /// Deletes `node_id` with every message after it (all its replies and their branches) and
    /// the attachment rows of those messages, in one transaction. The active head and `dag_refs`
    /// move to the node's parent when it was among them.
    pub fn delete_from_node(&self, thread_id: String, node_id: String) -> BistreResult<()> {
        let now = now_unix_ms();
        self.run_node_delete(move |tx, fts_active, cjk_active| {
            crate::dag::mutations::delete_from_node_in_tx(
                tx, &thread_id, &node_id, now, fts_active, cjk_active,
            )?;
            Ok(true)
        })
    }

    /// Deletes every message of a chat and their attachment rows, keeping the chat itself
    /// with its title and settings.
    pub fn clear_thread_messages(&self, thread_id: String) -> BistreResult<()> {
        let now = now_unix_ms();
        self.run_node_delete(move |tx, fts_active, cjk_active| {
            crate::dag::mutations::clear_thread_messages_in_tx(
                tx, &thread_id, now, fts_active, cjk_active,
            )
        })
    }

    fn run_node_delete<F>(&self, mut f: F) -> BistreResult<()>
    where
        F: FnMut(&rusqlite::Transaction<'_>, bool, bool) -> BistreResult<bool> + Send + 'static,
    {
        let fts_stale = std::sync::Arc::clone(&self.fts_stale);
        let cjk_index_active = std::sync::Arc::clone(&self.cjk_index_active);
        self.write_node_change_tx(move |tx| {
            let fts_active = !fts_stale.load(std::sync::atomic::Ordering::Acquire);
            let cjk_active = cjk_index_active.load(std::sync::atomic::Ordering::Acquire);
            let _removed = f(tx, fts_active, cjk_active)?;
            Ok(())
        })
    }
}

pub(crate) fn exec_cached<P: rusqlite::Params>(
    conn: &Connection,
    sql: &str,
    p: P,
) -> BistreResult<usize> {
    conn.prepare_cached(sql)
        .map_err(map_sqlite_err)?
        .execute(p)
        .map_err(map_sqlite_err)
}

const COPY_THREAD_ROW_RETURNING_SQL: &str = "INSERT INTO threads (id, workspace_id, title, mode, topic, assistant_id, is_pinned, active_head_node_id, provider_id_override, model_id_override, system_prompt_override, temperature_milli, max_output_tokens, top_p_milli, created_at_ms, updated_at_ms) SELECT ?1, workspace_id, title, mode, topic, assistant_id, 0, ?2, provider_id_override, model_id_override, system_prompt_override, temperature_milli, max_output_tokens, top_p_milli, ?3, ?3 FROM threads WHERE id = ?4 RETURNING id, workspace_id, title, mode, topic, assistant_id, is_pinned, active_head_node_id, provider_id_override, model_id_override, system_prompt_override, temperature_milli, max_output_tokens, top_p_milli, created_at_ms, updated_at_ms";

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

type NodeChangeOp = Box<dyn FnMut(&mut Connection) -> BistreResult<crate::ErasedValue> + Send>;

#[cold]
#[inline(never)]
fn recover_corrupt_search_index(
    conn: &mut Connection,
    fts_stale: &std::sync::atomic::AtomicBool,
    cjk_index_active: &std::sync::atomic::AtomicBool,
    err: &bistre_protocol::BistreError,
) -> BistreResult<()> {
    tracing::error!(
        key = err.key.as_key(),
        "search index corrupt: search triggers dropped and index marked stale"
    );
    crate::run_tx(conn, |tx| {
        exec_batch(tx, schema::DROP_SEARCH_TRIGGERS_SQL)?;
        crate::boot_snapshot::set_kv_meta_on(tx, "search.fts_stale", "1")
    })?;
    fts_stale.store(true, std::sync::atomic::Ordering::Release);
    cjk_index_active.store(false, std::sync::atomic::Ordering::Release);
    Ok(())
}

pub(crate) fn map_node_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<NodeRecord> {
    let role = NodeRole::parse(row.get_ref(3)?.as_str()?);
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
                role: NodeRole::parse(&row.get::<_, String>(3)?),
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
