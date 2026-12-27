//! Thread and message-tree repository (`impl StorageHandle`): threads, nodes, branches, and compaction summaries.

use std::sync::Arc;
use std::sync::atomic::Ordering;

use super::{
    BistreResult, Connection, DEFAULT_ASSISTANT_ID, DEFAULT_WORKSPACE_ID, DiagnosticKey,
    StorageHandle, ThreadMode, ThreadPatch, ThreadSummary, Uuid, clean_opt_string, map_sqlite_err,
    map_thread_row, normalize_topic, now_unix_ms, params, schema,
};
use crate::durability::{err_detail, exec_batch, not_found};
pub(crate) use crate::thread_nodes_repo::{
    list_nodes_with_files_on, map_node_row, thread_history_rev_on,
};

macro_rules! thread_select_sql {
    ($suffix:literal) => {
        concat!(
            "SELECT id, workspace_id, title, mode, topic, assistant_id, is_pinned, active_head_node_id, provider_id_override, model_id_override, system_prompt_override, temperature_milli, max_output_tokens, top_p_milli, created_at_ms, updated_at_ms FROM threads",
            $suffix
        )
    };
}

const THREAD_BY_ID_SQL: &str = thread_select_sql!(" WHERE id = ?1");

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
            THREAD_BY_ID_SQL,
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
            let existing = crate::query_opt(tx, THREAD_BY_ID_SQL, [&thread_id], map_thread_row)?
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
        let shared = Arc::clone(&self.shared);
        self.write_erased(Box::new(move |conn| {
            let mut retried = false;
            loop {
                match op(conn) {
                    Err(err) if !retried && err.key == DiagnosticKey::StorageSearchIndexCorrupt => {
                        retried = true;
                        let (fts, cjk) = (&shared.fts_stale, &shared.cjk_index_active);
                        recover_corrupt_search_index(conn, fts, cjk, &err)?;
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
        let shared = Arc::clone(&self.shared);
        self.write_node_change_tx(move |tx| {
            let fts_active = !shared.fts_stale.load(Ordering::Acquire);
            let cjk_active = shared.cjk_index_active.load(Ordering::Acquire);
            if crate::thread_batch_repo::delete_thread_rows_in_tx(
                tx, &thread_id, fts_active, cjk_active,
            )?
            .is_none()
            {
                return Err(not_found());
            }
            shared.event_ring.purge_thread(&thread_id);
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
    fts_stale.store(true, Ordering::Release);
    cjk_index_active.store(false, Ordering::Release);
    Ok(())
}
