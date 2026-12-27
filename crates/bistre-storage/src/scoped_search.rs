//! Scoped `history_search` and `memory_entries_fts` BM25 search
//! with NUL-byte stripping and `SQLITE_CORRUPT_VTAB` scan fallback.

use std::sync::atomic::Ordering;

use bistre_protocol::{BistreResult, MemoryEntryRecord, SearchHit};
use rusqlite::{Connection, types::Value};

use crate::StorageHandle;
use crate::harness::map_memory_row;
use crate::search::{
    SqlQuery, append_like_terms, append_memory_like_terms, build_cjk_fts_query, is_cjk_char,
    map_search_hit, node_hit_select_sql, prepare_query, sanitize_fts_or_query,
};

/// Scoped search predicate for `history_search`: defaults strictly to
/// `thread_id` and requires explicit `allow_cross_thread` opt-in with `workspace_id`
/// scoping while always excluding private threads (`topic = 'private'`).
#[derive(Debug, Clone, Default)]
pub struct ScopedHistoryQuery<'a> {
    pub thread_id: &'a str,
    pub allow_cross_thread: bool,
    pub workspace_id: Option<&'a str>,
}

/// Caller-scoped access predicate for `memory_entries`: permits only `'global'` (isolated to
/// caller workspace when `workspace_id` is set and `source_thread_id` is present),
/// `('thread', thread_id)`, `('workspace', workspace_id)` (when assigned), and
/// `('project', project_id)` (when assigned).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MemoryAccessScope<'a> {
    pub thread_id: &'a str,
    pub project_id: Option<&'a str>,
    pub workspace_id: Option<&'a str>,
}

impl<'a> MemoryAccessScope<'a> {
    #[must_use]
    pub fn new(thread_id: &'a str, project_id: Option<&'a str>) -> Self {
        let project_id = project_id.map(str::trim).filter(|s| !s.is_empty());
        Self {
            thread_id,
            project_id,
            workspace_id: None,
        }
    }

    #[must_use]
    pub fn with_workspace(mut self, workspace_id: Option<&'a str>) -> Self {
        self.workspace_id = workspace_id.map(str::trim).filter(|s| !s.is_empty());
        self
    }

    #[must_use]
    pub fn allows(&self, scope: &str, scope_id: &str) -> bool {
        match scope {
            "global" => true,
            "thread" => scope_id == self.thread_id,
            "workspace" => self.workspace_id.is_some_and(|w| w == scope_id),
            "project" => self.project_id.is_some_and(|p| p == scope_id),
            _ => false,
        }
    }
}

#[derive(Clone, Copy)]
pub(crate) enum MemoryScopeFilter<'a> {
    Unscoped(Option<&'a str>, Option<&'a str>),
    Scoped(Option<&'a str>, &'a MemoryAccessScope<'a>),
}

impl StorageHandle {
    /// Scoped full-text search for `history_search`:
    /// - Defaults strictly to `scope.thread_id`; cross-thread recall requires `allow_cross_thread`.
    /// - Enforces `workspace_id` (failing closed to the caller thread workspace when absent) and
    ///   non-private thread predicates in SQL (never `SEARCH_ALL_SQL`).
    /// - Routes CJK queries through `nodes_fts_cjk` with residual `LIKE` verification, uses ranked
    ///   `AND` to `OR` BM25 on `nodes_fts` for non-CJK queries, and falls back to a bounded scan on
    ///   `SQLITE_CORRUPT_VTAB`.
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
        let terms_lower: Vec<String> = terms.iter().map(|t| t.to_lowercase()).collect();
        let scan = || search_nodes_scoped_by_scan(&conn, &terms, scope, lim, &terms_lower);
        if self.shared.fts_stale.load(Ordering::Acquire) {
            return scan();
        }
        if trimmed.chars().any(is_cjk_char) {
            let res = match build_cjk_fts_query(&terms) {
                Some((fq, verify)) => run_scoped_fts_query(
                    &conn,
                    ("nodes_fts_cjk", &fq, &verify),
                    scope,
                    lim,
                    &terms_lower,
                ),
                None => scan(),
            };
            return self.or_scan_on_fts_corrupt(res, scan);
        }
        self.run_fts_and_or_fallback(
            &trimmed,
            terms.len(),
            |fq| run_scoped_fts_query(&conn, ("nodes_fts", fq, &[]), scope, lim, &terms_lower),
            scan,
        )
    }

    /// Searches `memory_entries` via `memory_entries_fts` BM25 with NUL stripping and
    /// `SQLITE_CORRUPT_VTAB` scan fallback.
    pub fn search_memory_entries(
        &self,
        query: &str,
        scope: Option<&str>,
        scope_id: Option<&str>,
        limit: u32,
    ) -> BistreResult<Vec<MemoryEntryRecord>> {
        self.search_memory_entries_inner(query, MemoryScopeFilter::Unscoped(scope, scope_id), limit)
    }

    /// Caller-scoped BM25 search over `memory_entries` enforcing `MemoryAccessScope` on both FTS5
    /// and `SQLITE_CORRUPT_VTAB` scan fallback paths.
    pub fn search_memory_entries_scoped(
        &self,
        query: &str,
        scope: Option<&str>,
        access: &MemoryAccessScope<'_>,
        limit: u32,
    ) -> BistreResult<Vec<MemoryEntryRecord>> {
        self.search_memory_entries_inner(query, MemoryScopeFilter::Scoped(scope, access), limit)
    }

    fn search_memory_entries_inner(
        &self,
        query: &str,
        filter: MemoryScopeFilter<'_>,
        limit: u32,
    ) -> BistreResult<Vec<MemoryEntryRecord>> {
        let Some((trimmed, terms, lim)) = prepare_query(query, limit, 100) else {
            return Ok(Vec::new());
        };
        let conn = self.open_reader()?;
        let scan = || search_memory_entries_by_scan(&conn, &terms, filter, lim);
        if self.shared.fts_stale.load(Ordering::Acquire) {
            return scan();
        }
        if trimmed.chars().any(is_cjk_char) {
            let res = match build_cjk_fts_query(&terms) {
                Some((fq, verify)) => {
                    run_memory_fts_search(&conn, MemoryFtsIndex::Cjk, &fq, &verify, filter, lim)
                }
                None => scan(),
            };
            return self.or_scan_on_fts_corrupt(res, scan);
        }
        let fts_q = sanitize_fts_or_query(&trimmed);
        if fts_q.is_empty() {
            return scan();
        }
        self.or_scan_on_fts_corrupt(
            run_memory_fts_search(&conn, MemoryFtsIndex::Word, &fts_q, &[], filter, lim),
            scan,
        )
    }
}

pub(crate) fn append_scope_predicates(
    q: &mut SqlQuery,
    alias: &str,
    scope: &ScopedHistoryQuery<'_>,
) {
    let tid = Value::Text(scope.thread_id.to_owned());
    if scope.allow_cross_thread {
        q.bind(
            &format!(" AND ({alias}.thread_id = ?"),
            tid.clone(),
            " OR (LOWER(COALESCE(t.topic, '')) != 'private' AND ",
        );
        match scope.workspace_id.map(str::trim).filter(|s| !s.is_empty()) {
            Some(ws_id) => q.bind("t.workspace_id = ?", Value::Text(ws_id.to_owned()), "))"),
            None => q.bind(
                "t.workspace_id = (SELECT workspace_id FROM threads WHERE id = ?",
                tid,
                ")))",
            ),
        }
    } else {
        q.bind(&format!(" AND {alias}.thread_id = ?"), tid, "");
    }
}

const SCOPED_SCAN_PREFIX_SQL: &str =
    node_hit_select_sql!("FROM nodes n CROSS JOIN threads t ON t.id = n.thread_id WHERE 1=1");
const SCOPED_WORD_FTS_PREFIX_SQL: &str = node_hit_select_sql!(
    "FROM (SELECT nodes_fts.rowid AS hit_rowid FROM nodes_fts CROSS JOIN nodes nf ON nf.rowid = nodes_fts.rowid CROSS JOIN threads t ON t.id = nf.thread_id WHERE nodes_fts MATCH ?1"
);
const SCOPED_CJK_FTS_PREFIX_SQL: &str = node_hit_select_sql!(
    "FROM (SELECT nodes_fts_cjk.rowid AS hit_rowid FROM nodes_fts_cjk CROSS JOIN nodes nf ON nf.rowid = nodes_fts_cjk.rowid CROSS JOIN threads t ON t.id = nf.thread_id WHERE nodes_fts_cjk MATCH ?1"
);

fn search_nodes_scoped_by_scan(
    conn: &Connection,
    terms: &[String],
    scope: &ScopedHistoryQuery<'_>,
    limit: i64,
    terms_lower: &[String],
) -> BistreResult<Vec<SearchHit>> {
    let mut q = SqlQuery::new(SCOPED_SCAN_PREFIX_SQL);
    append_like_terms(&mut q, "n", terms.iter().map(String::as_str));
    append_scope_predicates(&mut q, "n", scope);
    q.int(" ORDER BY n.rowid DESC LIMIT ?", limit);
    q.query(conn, |r| map_search_hit(r, terms_lower))
}

fn run_scoped_fts_query(
    conn: &Connection,
    (fts, fts_query, verify_terms): (&str, &str, &[&str]),
    scope: &ScopedHistoryQuery<'_>,
    limit: i64,
    terms_lower: &[String],
) -> BistreResult<Vec<SearchHit>> {
    let prefix = if fts == "nodes_fts_cjk" {
        SCOPED_CJK_FTS_PREFIX_SQL
    } else {
        SCOPED_WORD_FTS_PREFIX_SQL
    };
    let mut q = SqlQuery::new(prefix);
    q.bind.push(Value::Text(fts_query.to_owned()));
    append_scope_predicates(&mut q, "nf", scope);
    append_like_terms(&mut q, "nf", verify_terms.iter().copied());
    q.bind(
        &format!(" ORDER BY {fts}.rank LIMIT ?"),
        Value::Integer(limit),
        ") h CROSS JOIN nodes n ON n.rowid = h.hit_rowid LEFT JOIN threads t ON t.id = n.thread_id",
    );
    q.query(conn, |r| map_search_hit(r, terms_lower))
}

pub(crate) fn append_memory_access(
    q: &mut SqlQuery,
    p: &str,
    scope: Option<&str>,
    access: &MemoryAccessScope<'_>,
) {
    q.opt(
        &format!(" AND {p}scope = ?"),
        scope.map(|s| Value::Text(s.into())),
    );
    if let Some(ws) = access.workspace_id.map(str::trim).filter(|s| !s.is_empty()) {
        q.bind(
            &format!(
                " AND (({p}scope = 'global' AND ({p}source_thread_id IS NULL OR NOT EXISTS (SELECT 1 FROM threads st WHERE st.id = {p}source_thread_id AND st.workspace_id != ?"
            ),
            Value::Text(ws.to_owned()),
            ")))",
        );
        q.bind(
            &format!(" OR ({p}scope = 'workspace' AND {p}scope_id = ?"),
            Value::Text(ws.to_owned()),
            ")",
        );
    } else {
        q.sql.push_str(" AND (");
        q.sql.push_str(p);
        q.sql.push_str("scope = 'global'");
    }
    q.bind(
        &format!(" OR ({p}scope = 'thread' AND {p}scope_id = ?"),
        Value::Text(access.thread_id.to_owned()),
        ")",
    );
    if let Some(pid) = access.project_id.map(str::trim).filter(|s| !s.is_empty()) {
        q.bind(
            &format!(" OR ({p}scope = 'project' AND {p}scope_id = ?"),
            Value::Text(pid.to_owned()),
            ")",
        );
    }
    q.sql.push(')');
}

pub(crate) fn append_memory_filter(q: &mut SqlQuery, p: &str, filter: MemoryScopeFilter<'_>) {
    match filter {
        MemoryScopeFilter::Unscoped(scope, id) => {
            for (col, val) in [("scope", scope), ("scope_id", id)] {
                q.opt(
                    &format!(" AND {p}{col} = ?"),
                    val.map(|s| Value::Text(s.into())),
                );
            }
        }
        MemoryScopeFilter::Scoped(scope, access) => append_memory_access(q, p, scope, access),
    }
}

#[derive(Clone, Copy)]
pub(crate) enum MemoryFtsIndex {
    Word,
    Cjk,
}

pub(crate) fn build_memory_fts_query(
    index: MemoryFtsIndex,
    fts_query: &str,
    verify_terms: &[&str],
    filter: MemoryScopeFilter<'_>,
    limit: i64,
    hybrid_select: bool,
) -> SqlQuery {
    let (prefix, order) = match (index, hybrid_select) {
        (MemoryFtsIndex::Word, false) => (
            "SELECT m.id, m.scope, m.scope_id, m.key, m.content, m.source_thread_id, m.pinned, m.updated_at_ms FROM memory_entries_fts f JOIN memory_entries m ON m.rowid = f.rowid WHERE memory_entries_fts MATCH ?1",
            " ORDER BY bm25(memory_entries_fts) ASC, m.pinned DESC, m.updated_at_ms DESC LIMIT ?",
        ),
        (MemoryFtsIndex::Cjk, false) => (
            "SELECT m.id, m.scope, m.scope_id, m.key, m.content, m.source_thread_id, m.pinned, m.updated_at_ms FROM memory_entries_fts_cjk CROSS JOIN memory_entries m ON m.rowid = memory_entries_fts_cjk.rowid WHERE memory_entries_fts_cjk MATCH ?1",
            " ORDER BY memory_entries_fts_cjk.rank ASC, m.pinned DESC, m.updated_at_ms DESC LIMIT ?",
        ),
        (MemoryFtsIndex::Word, true) => (
            "SELECT m.id, m.scope, m.key, m.content, m.source_thread_id, m.pinned, m.updated_at_ms, bm25(memory_entries_fts) FROM memory_entries_fts f JOIN memory_entries m ON m.rowid = f.rowid WHERE memory_entries_fts MATCH ?1",
            " ORDER BY bm25(memory_entries_fts) ASC, m.pinned DESC, m.updated_at_ms DESC LIMIT ?",
        ),
        (MemoryFtsIndex::Cjk, true) => (
            "SELECT m.id, m.scope, m.key, m.content, m.source_thread_id, m.pinned, m.updated_at_ms, memory_entries_fts_cjk.rank FROM memory_entries_fts_cjk CROSS JOIN memory_entries m ON m.rowid = memory_entries_fts_cjk.rowid WHERE memory_entries_fts_cjk MATCH ?1",
            " ORDER BY memory_entries_fts_cjk.rank ASC, m.pinned DESC, m.updated_at_ms DESC LIMIT ?",
        ),
    };
    let mut q = SqlQuery::new(prefix);
    q.bind.push(Value::Text(fts_query.to_owned()));
    append_memory_filter(&mut q, "m.", filter);
    append_memory_like_terms(&mut q, "m.", verify_terms.iter().copied());
    q.int(order, limit);
    q
}

fn run_memory_fts_search(
    conn: &Connection,
    index: MemoryFtsIndex,
    fts_query: &str,
    verify_terms: &[&str],
    filter: MemoryScopeFilter<'_>,
    limit: i64,
) -> BistreResult<Vec<MemoryEntryRecord>> {
    build_memory_fts_query(index, fts_query, verify_terms, filter, limit, false)
        .query(conn, map_memory_row)
}

fn search_memory_entries_by_scan(
    conn: &Connection,
    terms: &[String],
    filter: MemoryScopeFilter<'_>,
    limit: i64,
) -> BistreResult<Vec<MemoryEntryRecord>> {
    let mut q = SqlQuery::new(
        "SELECT id, scope, scope_id, key, content, source_thread_id, pinned, updated_at_ms FROM memory_entries WHERE 1=1",
    );
    append_memory_filter(&mut q, "", filter);
    append_memory_like_terms(&mut q, "", terms.iter().map(String::as_str));
    q.int(" ORDER BY pinned DESC, updated_at_ms DESC LIMIT ?", limit);
    q.query(conn, map_memory_row)
}
