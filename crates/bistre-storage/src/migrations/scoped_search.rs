//! Scoped `history_search` (`A-128`, `A-142`) and `memory_entries_fts` BM25 search (`A-007`)
//! with NUL-byte stripping and `SQLITE_CORRUPT_VTAB` scan fallback.

use std::sync::atomic::Ordering;

use bistre_protocol::{
    BistreResult, DiagnosticKey, MemoryEntryRecord, SearchHit, SearchNodesFilter,
};
use rusqlite::{Connection, types::Value};

use crate::StorageHandle;
use crate::search::{
    SqlQuery, escape_like_pattern, map_search_hit, prepare_query, sanitize_fts_or_query,
    sanitize_fts_query, search_nodes_by_scan,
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
        let Some((trimmed, terms, lim)) = prepare_query(query, limit, 200) else {
            return Ok(Vec::new());
        };
        let conn = self.open_reader()?;
        let needle = terms.first().map_or_else(String::new, |t| t.to_lowercase());
        let scan = || {
            let tid = (!scope.allow_cross_thread).then_some(scope.thread_id);
            search_nodes_by_scan(&conn, &terms, tid, &SearchNodesFilter::default(), lim)
        };
        if self.fts_stale.load(Ordering::Acquire) {
            return scan();
        }
        let mut res =
            run_scoped_fts_query(&conn, &sanitize_fts_query(&trimmed), scope, lim, &needle);
        if res.as_ref().is_ok_and(Vec::is_empty) && terms.len() != 1 {
            res =
                run_scoped_fts_query(&conn, &sanitize_fts_or_query(&trimmed), scope, lim, &needle);
        }
        match res {
            Ok(hits) => Ok(hits),
            Err(e) if e.key == DiagnosticKey::StorageSearchIndexCorrupt => scan(),
            Err(e) => Err(e),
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
        let Some((trimmed, terms, lim)) = prepare_query(query, limit, 100) else {
            return Ok(Vec::new());
        };
        let conn = self.open_reader()?;
        match run_memory_fts_search(
            &conn,
            &sanitize_fts_or_query(&trimmed),
            scope,
            scope_id,
            lim,
        ) {
            Err(e) if e.key == DiagnosticKey::StorageSearchIndexCorrupt => {
                search_memory_entries_by_scan(&conn, &terms, scope, scope_id, lim)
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
    needle: &str,
) -> BistreResult<Vec<SearchHit>> {
    let mut q = SqlQuery::new(
        "SELECT n.id, n.thread_id, n.role, n.content, n.created_at_ms, \
         COALESCE(t.title, ''), COALESCE(t.workspace_id, '') \
         FROM (SELECT nodes_fts.rowid AS hit_rowid FROM nodes_fts \
         CROSS JOIN nodes nf ON nf.rowid = nodes_fts.rowid \
         CROSS JOIN threads t ON t.id = nf.thread_id \
         LEFT JOIN workspaces w ON w.id = t.workspace_id WHERE nodes_fts MATCH ?1",
    );
    q.bind.push(Value::Text(fts_query.to_owned()));
    if scope.allow_cross_thread {
        let tid = Value::Text(scope.thread_id.to_owned());
        q.bind(
            " AND (nf.thread_id = ?",
            tid,
            " OR LOWER(COALESCE(t.topic, '')) != 'private')",
        );
        let root = scope.workspace_root.filter(|r| !r.trim().is_empty());
        q.opt(" AND w.root_path = ?", root.map(|r| Value::Text(r.into())));
    } else {
        q.opt(
            " AND nf.thread_id = ?",
            Some(Value::from(scope.thread_id.to_owned())),
        );
    }
    q.bind(
        " ORDER BY nodes_fts.rank LIMIT ?",
        Value::Integer(limit),
        ") h CROSS JOIN nodes n ON n.rowid = h.hit_rowid LEFT JOIN threads t ON t.id = n.thread_id",
    );
    q.query(conn, |r| map_search_hit(r, needle, true))
}

fn append_memory_scope(q: &mut SqlQuery, p: &str, scope: Option<&str>, id: Option<&str>) {
    for (col, val) in [("scope", scope), ("scope_id", id)] {
        q.opt(
            &format!(" AND {p}{col} = ?"),
            val.map(|s| Value::Text(s.into())),
        );
    }
}

fn run_memory_fts_search(
    conn: &Connection,
    fts_query: &str,
    scope: Option<&str>,
    scope_id: Option<&str>,
    limit: i64,
) -> BistreResult<Vec<MemoryEntryRecord>> {
    let mut q = SqlQuery::new(
        "SELECT m.id, m.scope, m.scope_id, m.key, m.content, m.source_thread_id, m.pinned, m.updated_at_ms \
         FROM memory_entries_fts f JOIN memory_entries m ON m.rowid = f.rowid \
         WHERE memory_entries_fts MATCH ?1",
    );
    q.bind.push(Value::Text(fts_query.to_owned()));
    append_memory_scope(&mut q, "m.", scope, scope_id);
    q.int(
        " ORDER BY bm25(memory_entries_fts) ASC, m.pinned DESC, m.updated_at_ms DESC LIMIT ?",
        limit,
    );
    q.query(conn, map_memory_search_row)
}

fn search_memory_entries_by_scan(
    conn: &Connection,
    terms: &[String],
    scope: Option<&str>,
    scope_id: Option<&str>,
    limit: i64,
) -> BistreResult<Vec<MemoryEntryRecord>> {
    let mut q = SqlQuery::new(
        "SELECT id, scope, scope_id, key, content, source_thread_id, pinned, updated_at_ms \
         FROM memory_entries WHERE 1=1",
    );
    append_memory_scope(&mut q, "", scope, scope_id);
    for term in terms {
        q.bind.push(Value::Text(escape_like_pattern(term)));
        let i = q.bind.len().to_string();
        q.sql.extend([
            " AND (key LIKE ?",
            &i,
            " ESCAPE '\\' OR content LIKE ?",
            &i,
            " ESCAPE '\\')",
        ]);
    }
    q.int(" ORDER BY pinned DESC, updated_at_ms DESC LIMIT ?", limit);
    q.query(conn, map_memory_search_row)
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
