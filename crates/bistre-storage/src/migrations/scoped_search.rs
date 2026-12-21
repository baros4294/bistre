//! Scoped `history_search` (`A-128`, `A-142`) and `memory_entries_fts` BM25 search (`A-007`)
//! with NUL-byte stripping and `SQLITE_CORRUPT_VTAB` scan fallback.

use std::sync::atomic::Ordering;

use bistre_protocol::{
    BistreResult, DiagnosticKey, MemoryEntryRecord, SearchHit, SearchNodesFilter,
};
use rusqlite::{Connection, params_from_iter, types::Value};

use crate::StorageHandle;
use crate::search::{
    escape_like_pattern, map_search_hit, sanitize_fts_or_query, sanitize_fts_query,
    search_nodes_by_scan, split_mixed_terms, strip_nul_bytes,
};

/// Scoped search predicate for `history_search` (`A-128`, `A-142`): defaults strictly to
/// `thread_id` and requires explicit `allow_cross_thread` opt-in with optional `workspace_root`
/// scoping while always excluding private threads (`topic = 'private'`).
#[derive(Debug, Clone, Default)]
pub struct ScopedHistoryQuery<'a> {
    pub thread_id: &'a str,
    pub allow_cross_thread: bool,
    pub workspace_root: Option<&'a str>,
}

impl StorageHandle {
    /// Scoped full-text search for `history_search` (`A-128`, `A-142`):
    /// - Defaults strictly to `scope.thread_id`; cross-thread recall requires `allow_cross_thread`.
    /// - Enforces `workspace_root` and non-private thread predicates in SQL (never `SEARCH_ALL_SQL`).
    /// - Uses ranked `AND` FTS5 first, falling back to ranked `OR` BM25 when multi-word `AND` yields
    ///   zero hits, and falls back to a bounded scan on `SQLITE_CORRUPT_VTAB`.
    pub fn search_nodes_scoped(
        &self,
        query: &str,
        scope: &ScopedHistoryQuery<'_>,
        limit: u32,
    ) -> BistreResult<Vec<SearchHit>> {
        let cleaned = strip_nul_bytes(query);
        let trimmed = cleaned.trim();
        let terms = split_mixed_terms(trimmed);
        if terms.is_empty() {
            return Ok(Vec::new());
        }
        let capped_limit = i64::from(limit.clamp(1, 200));
        let conn = self.open_reader()?;
        let needle = terms.first().map_or_else(String::new, |t| t.to_lowercase());
        if self.fts_stale.load(Ordering::Acquire) {
            return search_nodes_by_scan(
                &conn,
                &terms,
                (!scope.allow_cross_thread).then_some(scope.thread_id),
                &SearchNodesFilter::default(),
                capped_limit,
            );
        }
        let and_query = sanitize_fts_query(trimmed);
        let mut fts_res = run_scoped_fts_query(&conn, &and_query, scope, capped_limit, &needle);
        if let Ok(hits) = &fts_res
            && hits.is_empty()
            && terms.len() != 1
        {
            let or_query = sanitize_fts_or_query(trimmed);
            fts_res = run_scoped_fts_query(&conn, &or_query, scope, capped_limit, &needle);
        }
        match fts_res {
            Ok(hits) => Ok(hits),
            Err(err) if err.key == DiagnosticKey::StorageSearchIndexCorrupt => {
                search_nodes_by_scan(
                    &conn,
                    &terms,
                    (!scope.allow_cross_thread).then_some(scope.thread_id),
                    &SearchNodesFilter::default(),
                    capped_limit,
                )
            }
            Err(err) => Err(err),
        }
    }

    /// Searches `memory_entries` via `memory_entries_fts` BM25 with NUL stripping and
    /// `SQLITE_CORRUPT_VTAB` scan fallback (`A-007`).
    pub fn search_memory_entries(
        &self,
        query: &str,
        scope: Option<&str>,
        scope_id: Option<&str>,
        limit: u32,
    ) -> BistreResult<Vec<MemoryEntryRecord>> {
        let cleaned = strip_nul_bytes(query);
        let trimmed = cleaned.trim();
        let terms = split_mixed_terms(trimmed);
        if terms.is_empty() {
            return Ok(Vec::new());
        }
        let capped_limit = i64::from(limit.clamp(1, 100));
        let conn = self.open_reader()?;
        let fts_query = sanitize_fts_or_query(trimmed);
        match run_memory_fts_search(&conn, &fts_query, scope, scope_id, capped_limit) {
            Err(err) if err.key == DiagnosticKey::StorageSearchIndexCorrupt => {
                search_memory_entries_by_scan(&conn, &terms, scope, scope_id, capped_limit)
            }
            other => other,
        }
    }
}

fn run_scoped_fts_query(
    conn: &Connection,
    fts_query: &str,
    scope: &ScopedHistoryQuery<'_>,
    limit: i64,
    needle_lower: &str,
) -> BistreResult<Vec<SearchHit>> {
    let mut sql = String::from(
        "SELECT n.id, n.thread_id, n.role, n.content, n.created_at_ms,
                COALESCE(t.title, ''), COALESCE(t.workspace_id, '')
         FROM (
             SELECT nodes_fts.rowid AS hit_rowid
             FROM nodes_fts
             CROSS JOIN nodes nf ON nf.rowid = nodes_fts.rowid
             CROSS JOIN threads t ON t.id = nf.thread_id
             LEFT JOIN workspaces w ON w.id = t.workspace_id
             WHERE nodes_fts MATCH ?1",
    );
    let mut bind: Vec<Value> = vec![Value::Text(fts_query.to_owned())];
    if scope.allow_cross_thread {
        bind.push(Value::Text(scope.thread_id.to_owned()));
        let tid_idx = bind.len().to_string();
        sql.push_str(" AND (nf.thread_id = ?");
        sql.push_str(&tid_idx);
        sql.push_str(" OR LOWER(COALESCE(t.topic, '')) != 'private')");
        if let Some(root) = scope.workspace_root.filter(|r| !r.trim().is_empty()) {
            bind.push(Value::Text(root.to_owned()));
            sql.push_str(" AND w.root_path = ?");
            sql.push_str(&bind.len().to_string());
        }
    } else {
        bind.push(Value::Text(scope.thread_id.to_owned()));
        sql.push_str(" AND nf.thread_id = ?");
        sql.push_str(&bind.len().to_string());
    }
    bind.push(Value::Integer(limit));
    sql.push_str(" ORDER BY nodes_fts.rank LIMIT ?");
    sql.push_str(&bind.len().to_string());
    sql.push_str(
        ") h CROSS JOIN nodes n ON n.rowid = h.hit_rowid LEFT JOIN threads t ON t.id = n.thread_id",
    );

    crate::query_all(conn, &sql, params_from_iter(bind), |row| {
        map_search_hit(row, needle_lower, true)
    })
}

fn run_memory_fts_search(
    conn: &Connection,
    fts_query: &str,
    scope: Option<&str>,
    scope_id: Option<&str>,
    limit: i64,
) -> BistreResult<Vec<MemoryEntryRecord>> {
    let mut sql = String::from(
        "SELECT m.id, m.scope, m.scope_id, m.key, m.content, m.source_thread_id, m.pinned, m.updated_at_ms
         FROM memory_entries_fts f
         JOIN memory_entries m ON m.rowid = f.rowid
         WHERE memory_entries_fts MATCH ?1",
    );
    let mut bind: Vec<Value> = vec![Value::Text(fts_query.to_owned())];
    if let Some(sc) = scope {
        bind.push(Value::Text(sc.to_owned()));
        sql.push_str(" AND m.scope = ?");
        sql.push_str(&bind.len().to_string());
    }
    if let Some(sid) = scope_id {
        bind.push(Value::Text(sid.to_owned()));
        sql.push_str(" AND m.scope_id = ?");
        sql.push_str(&bind.len().to_string());
    }
    bind.push(Value::Integer(limit));
    sql.push_str(
        " ORDER BY bm25(memory_entries_fts) ASC, m.pinned DESC, m.updated_at_ms DESC LIMIT ?",
    );
    sql.push_str(&bind.len().to_string());
    crate::query_all(conn, &sql, params_from_iter(bind), map_memory_search_row)
}

fn search_memory_entries_by_scan(
    conn: &Connection,
    terms: &[String],
    scope: Option<&str>,
    scope_id: Option<&str>,
    limit: i64,
) -> BistreResult<Vec<MemoryEntryRecord>> {
    let mut sql = String::from(
        "SELECT id, scope, scope_id, key, content, source_thread_id, pinned, updated_at_ms
         FROM memory_entries WHERE 1=1",
    );
    let mut bind: Vec<Value> = Vec::new();
    if let Some(sc) = scope {
        bind.push(Value::Text(sc.to_owned()));
        sql.push_str(" AND scope = ?");
        sql.push_str(&bind.len().to_string());
    }
    if let Some(sid) = scope_id {
        bind.push(Value::Text(sid.to_owned()));
        sql.push_str(" AND scope_id = ?");
        sql.push_str(&bind.len().to_string());
    }
    for term in terms {
        bind.push(Value::Text(escape_like_pattern(term)));
        let idx = bind.len().to_string();
        sql.push_str(" AND (key LIKE ?");
        sql.push_str(&idx);
        sql.push_str(" ESCAPE '\\' OR content LIKE ?");
        sql.push_str(&idx);
        sql.push_str(" ESCAPE '\\')");
    }
    bind.push(Value::Integer(limit));
    sql.push_str(" ORDER BY pinned DESC, updated_at_ms DESC LIMIT ?");
    sql.push_str(&bind.len().to_string());
    crate::query_all(conn, &sql, params_from_iter(bind), map_memory_search_row)
}

fn map_memory_search_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<MemoryEntryRecord> {
    let pinned: i64 = row.get(6)?;
    Ok(MemoryEntryRecord {
        id: row.get(0)?,
        scope: row.get(1)?,
        scope_id: row.get(2)?,
        key: row.get(3)?,
        content: row.get(4)?,
        source_thread_id: row.get(5)?,
        pinned: pinned != 0,
        updated_at_ms: row.get(7)?,
    })
}
