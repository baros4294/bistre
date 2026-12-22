//! Full-text search over messages (Spec 01 section 8): the ranked word index, the trigram
//! index for CJK and substrings, the bounded scan used while an index is stale or the
//! query is shorter than a trigram, and the one-time rebuild at open after corruption.

use std::sync::atomic::Ordering;

use rusqlite::{Connection, params, params_from_iter, types::Value};

use bistre_protocol::{
    BistreResult, DiagnosticKey, NodeRole, SearchHit, SearchNodesFilter, build_search_snippet,
};

use crate::{StorageHandle, schema};

macro_rules! search_sql {
    ($fts:literal) => {
        concat!(
            "SELECT n.id, n.thread_id, n.role, n.content, n.created_at_ms, COALESCE(t.title, ''), COALESCE(t.workspace_id, '') ",
            "FROM (SELECT ", $fts, ".rowid AS hit_rowid FROM ", $fts, " WHERE ", $fts, " MATCH ?1 ORDER BY ", $fts,
            ".rank LIMIT ?2) h CROSS JOIN nodes n ON n.rowid = h.hit_rowid LEFT JOIN threads t ON t.id = n.thread_id"
        )
    };
    ($fts:literal, thread) => {
        concat!(
            "SELECT n.id, n.thread_id, n.role, n.content, n.created_at_ms, COALESCE(t.title, ''), COALESCE(t.workspace_id, '') ",
            "FROM (SELECT ", $fts, ".rowid AS hit_rowid FROM ", $fts, " CROSS JOIN nodes nf ON nf.rowid = ", $fts,
            ".rowid WHERE ", $fts, " MATCH ?1 AND nf.thread_id = ?2 ORDER BY ", $fts,
            ".rank LIMIT ?3) h CROSS JOIN nodes n ON n.rowid = h.hit_rowid LEFT JOIN threads t ON t.id = n.thread_id"
        )
    };
}

pub(crate) const SEARCH_IN_THREAD_SQL: &str = search_sql!("nodes_fts", thread);
pub(crate) const SEARCH_ALL_SQL: &str = search_sql!("nodes_fts");
pub(crate) const SEARCH_TRI_IN_THREAD_SQL: &str = search_sql!("nodes_fts_tri", thread);
pub(crate) const SEARCH_TRI_ALL_SQL: &str = search_sql!("nodes_fts_tri");
pub(crate) const SEARCH_CJK_IN_THREAD_SQL: &str = search_sql!("nodes_fts_cjk", thread);
pub(crate) const SEARCH_CJK_ALL_SQL: &str = search_sql!("nodes_fts_cjk");

#[derive(Clone, Copy)]
enum FtsIndex {
    Word,
    Trigram,
    Cjk,
}

pub(crate) const NODE_HIT_SELECT: &str = "SELECT n.id, n.thread_id, n.role, n.content, n.created_at_ms, COALESCE(t.title, ''), COALESCE(t.workspace_id, '') ";
const MAX_SEARCH_TERMS: usize = 16;

pub fn prepare_query(query: &str, limit: u32, max: u32) -> Option<(String, Vec<String>, i64)> {
    let trimmed = strip_nul_bytes(query).trim().to_owned();
    let terms = split_mixed_terms(&trimmed);
    (!terms.is_empty()).then(|| (trimmed, terms, i64::from(limit.clamp(1, max))))
}

impl StorageHandle {
    /// Full-text searches canonical nodes via SQLite FTS5, returning ranked snippets.
    /// Strips NUL bytes before FTS5 queries and falls back to a bounded scan on
    /// `SQLITE_CORRUPT_VTAB` (`R2-S5`).
    pub fn search_nodes(
        &self,
        query: &str,
        thread_id: Option<&str>,
        limit: u32,
    ) -> BistreResult<Vec<SearchHit>> {
        self.search_nodes_filtered(query, thread_id, limit, &SearchNodesFilter::default())
    }

    /// Full-text searches canonical nodes with optional project, role, and date filters
    /// pushed inside the SQLite FTS5 subquery before `LIMIT`.
    pub fn search_nodes_filtered(
        &self,
        query: &str,
        thread_id: Option<&str>,
        limit: u32,
        filter: &SearchNodesFilter,
    ) -> BistreResult<Vec<SearchHit>> {
        let Some((trimmed, terms, capped_limit)) = prepare_query(query, limit, 200) else {
            return Ok(Vec::new());
        };
        let conn = self.open_reader()?;
        let scan = || search_nodes_by_scan(&conn, &terms, thread_id, filter, capped_limit);
        if self.fts_stale.load(Ordering::Acquire) {
            return scan();
        }

        let needle = terms.first().map_or_else(String::new, |t| t.to_lowercase());
        if !trimmed.chars().any(is_cjk_char) {
            let sq = sanitize_fts_query(&trimmed);
            let ctx = (thread_id, filter, &[][..]);
            match run_fts_query(&conn, FtsIndex::Word, &sq, ctx, capped_limit, &needle) {
                Ok(words) if !words.is_empty() => return Ok(words),
                Ok(_) => {}
                Err(e) => return self.or_scan_on_fts_corrupt(Err(e), scan),
            }
        }
        self.or_scan_on_fts_corrupt(
            search_nodes_trigram_or_hybrid(&conn, &terms, thread_id, filter, capped_limit, &needle),
            scan,
        )
    }

    /// Marks the FTS indexes stale in memory and persists `search.fts_stale = '1'` once so
    /// `rebuild_stale_search_index` repairs all indexes on the next open.
    pub(crate) fn mark_fts_stale(&self) {
        if self.fts_stale.swap(true, Ordering::AcqRel) {
            return;
        }
        if let Err(err) = self.set_kv_meta("search.fts_stale".to_owned(), "1".to_owned()) {
            tracing::error!(
                key = err.key.as_key(),
                "search index corrupt: failed to persist search.fts_stale flag"
            );
        }
    }

    /// Persists staleness and falls back to `scan` when an FTS read returns `StorageSearchIndexCorrupt`.
    pub(crate) fn or_scan_on_fts_corrupt<T>(
        &self,
        res: BistreResult<T>,
        scan: impl FnOnce() -> BistreResult<T>,
    ) -> BistreResult<T> {
        match res {
            Err(e) if e.key == DiagnosticKey::StorageSearchIndexCorrupt => {
                self.mark_fts_stale();
                scan()
            }
            other => other,
        }
    }
}

pub(crate) fn is_cjk_char(ch: char) -> bool {
    matches!(
        ch,
        '\u{1100}'..='\u{11FF}' | '\u{3000}'..='\u{30FF}' | '\u{3130}'..='\u{318F}'
            | '\u{3400}'..='\u{4DBF}' | '\u{4E00}'..='\u{9FFF}' | '\u{AC00}'..='\u{D7AF}'
            | '\u{F900}'..='\u{FAFF}' | '\u{FF65}'..='\u{FF9F}' | '\u{20000}'..='\u{2FA1F}'
    )
}

/// Splits queries on whitespace and Latin/CJK script boundaries (`"API設計"` -> `["API", "設計"]`).
pub(crate) fn split_mixed_terms(raw: &str) -> Vec<String> {
    let mut terms = Vec::new();
    for word in raw.split_whitespace() {
        let (mut cur, mut cur_cjk) = (String::new(), None);
        for ch in word.chars() {
            let cjk = is_cjk_char(ch);
            if cur_cjk.is_some_and(|p| p != cjk) && !cur.is_empty() {
                terms.push(std::mem::take(&mut cur));
                if terms.len() >= MAX_SEARCH_TERMS {
                    return terms;
                }
            }
            cur_cjk = Some(cjk);
            cur.push(ch);
        }
        if !cur.is_empty() {
            terms.push(cur);
        }
        if terms.len() >= MAX_SEARCH_TERMS {
            break;
        }
    }
    terms
}

/// Uses `nodes_fts_tri` for `>= 3`-char terms, `nodes_fts_cjk` for 1-2 char CJK terms (with
/// exact `LIKE` verification for non-CJK or punctuation-bearing terms before `LIMIT`), and falls
/// back to a bounded scan when no indexed term is available.
fn search_nodes_trigram_or_hybrid(
    conn: &Connection,
    terms: &[String],
    thread_id: Option<&str>,
    filter: &SearchNodesFilter,
    limit: i64,
    needle: &str,
) -> BistreResult<Vec<SearchHit>> {
    let (tri, short): (Vec<_>, Vec<_>) = terms
        .iter()
        .map(String::as_str)
        .partition(|t| t.chars().count() >= 3);
    if !tri.is_empty() {
        let q = tri
            .iter()
            .map(|t| format!("\"{}\"", t.replace('"', "\"\"")))
            .collect::<Vec<_>>()
            .join(" ");
        return run_fts_query(
            conn,
            FtsIndex::Trigram,
            &q,
            (thread_id, filter, &short),
            limit,
            needle,
        );
    }
    if let Some((q, verify)) = crate::schema_v22::build_cjk_fts_query(terms) {
        return run_fts_query(
            conn,
            FtsIndex::Cjk,
            &q,
            (thread_id, filter, &verify),
            limit,
            needle,
        );
    }
    search_nodes_by_scan(conn, terms, thread_id, filter, limit)
}

pub(crate) struct SqlQuery {
    pub sql: String,
    pub bind: Vec<Value>,
}

impl SqlQuery {
    pub(crate) fn new(sql: impl Into<String>) -> Self {
        Self {
            sql: sql.into(),
            bind: Vec::new(),
        }
    }

    pub(crate) fn bind(&mut self, pre: &str, val: Value, post: &str) {
        self.bind.push(val);
        self.sql.push_str(pre);
        self.sql.push_str(&self.bind.len().to_string());
        self.sql.push_str(post);
    }

    pub(crate) fn opt(&mut self, pre: &str, val: Option<Value>) {
        if let Some(v) = val {
            self.bind(pre, v, "");
        }
    }

    pub(crate) fn col(&mut self, tbl: &str, cond: &str, val: Option<Value>) {
        if let Some(v) = val {
            self.bind(&format!(" AND {tbl}.{cond} ?"), v, "");
        }
    }

    pub(crate) fn int(&mut self, pre: &str, val: i64) {
        self.bind(pre, Value::Integer(val), "");
    }

    pub(crate) fn query<T>(
        self,
        conn: &Connection,
        f: impl FnMut(&rusqlite::Row<'_>) -> rusqlite::Result<T>,
    ) -> BistreResult<Vec<T>> {
        crate::query_all(conn, &self.sql, params_from_iter(self.bind), f)
    }
}

fn run_fts_query(
    conn: &Connection,
    index: FtsIndex,
    fts_query: &str,
    (thread_id, filter, short_terms): (Option<&str>, &SearchNodesFilter, &[&str]),
    limit: i64,
    needle_lower: &str,
) -> BistreResult<Vec<SearchHit>> {
    let (fts, in_thread_sql, all_sql) = match index {
        FtsIndex::Trigram => (
            "nodes_fts_tri",
            SEARCH_TRI_IN_THREAD_SQL,
            SEARCH_TRI_ALL_SQL,
        ),
        FtsIndex::Cjk => (
            "nodes_fts_cjk",
            SEARCH_CJK_IN_THREAD_SQL,
            SEARCH_CJK_ALL_SQL,
        ),
        FtsIndex::Word => ("nodes_fts", SEARCH_IN_THREAD_SQL, SEARCH_ALL_SQL),
    };
    let mapper = |row: &rusqlite::Row<'_>| map_search_hit(row, needle_lower, true);
    if short_terms.is_empty() && filter.is_empty() {
        return match thread_id {
            Some(tid) => {
                crate::query_all(conn, in_thread_sql, params![fts_query, tid, limit], mapper)
            }
            None => crate::query_all(conn, all_sql, params![fts_query, limit], mapper),
        };
    }
    let jt = filter
        .workspace_id
        .as_ref()
        .map_or("", |_| " CROSS JOIN threads tf ON tf.id = nf.thread_id");
    let mut q = SqlQuery::new(format!(
        "{NODE_HIT_SELECT}FROM (SELECT {fts}.rowid AS hit_rowid FROM {fts} \
         CROSS JOIN nodes nf ON nf.rowid = {fts}.rowid{jt} WHERE {fts} MATCH ?1"
    ));
    q.bind.push(Value::Text(fts_query.to_owned()));
    append_node_filters(&mut q, ("nf", "tf"), thread_id, filter);
    append_like_terms(&mut q, "nf", short_terms.iter().copied());
    q.bind(
        &format!(" ORDER BY {fts}.rank LIMIT ?"),
        Value::Integer(limit),
        ") h CROSS JOIN nodes n ON n.rowid = h.hit_rowid LEFT JOIN threads t ON t.id = n.thread_id",
    );
    q.query(conn, mapper)
}

pub(crate) fn append_like_terms<'a>(
    q: &mut SqlQuery,
    alias: &str,
    terms: impl IntoIterator<Item = &'a str>,
) {
    let pre = format!(" AND {alias}.content LIKE ?");
    for term in terms {
        q.bind(&pre, Value::Text(escape_like_pattern(term)), " ESCAPE '\\'");
    }
}

fn append_node_filters(
    q: &mut SqlQuery,
    (n, t): (&str, &str),
    tid: Option<&str>,
    f: &SearchNodesFilter,
) {
    q.col(n, "thread_id =", tid.map(|s| Value::Text(s.into())));
    q.col(t, "workspace_id =", f.workspace_id.clone().map(Value::Text));
    q.col(n, "role =", f.role.map(|r| Value::Text(r.as_str().into())));
    q.col(n, "created_at_ms >=", f.created_after_ms.map(Value::from));
    q.col(n, "created_at_ms <=", f.created_before_ms.map(Value::from));
}

pub fn escape_like_pattern(term: &str) -> String {
    let mut escaped = String::with_capacity(term.len().saturating_add(4));
    escaped.push('%');
    for c in term.chars() {
        if matches!(c, '%' | '_' | '\\') {
            escaped.push('\\');
        }
        escaped.push(c);
    }
    escaped.push('%');
    escaped
}

pub fn strip_nul_bytes(raw: &str) -> std::borrow::Cow<'_, str> {
    if raw.contains('\0') {
        raw.replace('\0', " ").into()
    } else {
        raw.into()
    }
}

fn join_fts_tokens(raw: &str, sep: &str) -> String {
    strip_nul_bytes(raw)
        .split_whitespace()
        .take(MAX_SEARCH_TERMS)
        .map(|token| format!("\"{}\"*", token.replace('"', "\"\"")))
        .collect::<Vec<_>>()
        .join(sep)
}

/// Quotes user terms safely for FTS5 MATCH so punctuation/operators never cause SQL errors.
pub fn sanitize_fts_query(raw: &str) -> String {
    join_fts_tokens(raw, " ")
}

/// Quotes user terms as a ranked BM25 `OR` FTS5 query for fallback recall.
pub fn sanitize_fts_or_query(raw: &str) -> String {
    join_fts_tokens(raw, " OR ")
}

pub(crate) fn build_scan_query(
    terms: &[String],
    thread_id: Option<&str>,
    filter: &SearchNodesFilter,
    limit: i64,
) -> SqlQuery {
    let mut q = SqlQuery::new(format!(
        "{NODE_HIT_SELECT}FROM nodes n LEFT JOIN threads t ON t.id = n.thread_id WHERE 1=1"
    ));
    append_like_terms(&mut q, "n", terms.iter().map(String::as_str));
    append_node_filters(&mut q, ("n", "t"), thread_id, filter);
    let order = if thread_id.is_none()
        && (filter.role.is_some()
            || filter.created_after_ms.is_some()
            || filter.created_before_ms.is_some())
    {
        " ORDER BY n.created_at_ms DESC LIMIT ?"
    } else {
        " ORDER BY n.rowid DESC LIMIT ?"
    };
    q.int(order, limit);
    q
}

/// Multi-term bounded `LIKE` scan (`%` and `_` escaped) used when FTS is stale or all terms
/// are shorter than a trigram (`< 3` chars).
pub(crate) fn search_nodes_by_scan(
    conn: &Connection,
    terms: &[String],
    thread_id: Option<&str>,
    filter: &SearchNodesFilter,
    limit: i64,
) -> BistreResult<Vec<SearchHit>> {
    let q = build_scan_query(terms, thread_id, filter, limit);
    let needle = terms.first().map_or_else(String::new, |t| t.to_lowercase());
    q.query(conn, |r| map_search_hit(r, &needle, false))
}

pub(crate) fn map_search_hit(
    row: &rusqlite::Row<'_>,
    needle_lower: &str,
    bracket_match: bool,
) -> rusqlite::Result<SearchHit> {
    let content: String = row.get(3)?;
    Ok(SearchHit {
        node_id: row.get(0)?,
        thread_id: row.get(1)?,
        thread_title: row.get(5)?,
        workspace_id: row.get(6)?,
        role: NodeRole::parse(&row.get::<_, String>(2)?),
        snippet: build_search_snippet(&content, needle_lower, bracket_match),
        created_at_ms: row.get(4)?,
    })
}

/// About 80 characters around the first case-insensitive match, char-boundary safe and
/// immune to Unicode case-fold expansions (e.g. `U+0130` `'İ'` -> `"i\u{0307}"`) (`A-174`).
#[cfg(test)]
pub(crate) fn scan_snippet(content: &str, needle_lower: &str) -> String {
    build_search_snippet(content, needle_lower, false)
}

/// When the search index was marked stale, rebuild both full-text indexes from `nodes`
/// and restore their triggers, once, at open (before any write; never live). Returns `true`
/// if the index remains stale after the attempt (so `search_nodes` falls back to a plain scan).
pub(crate) fn rebuild_stale_search_index(conn: &mut Connection) -> bool {
    match crate::boot_snapshot::get_kv_meta_on(conn, "search.fts_stale") {
        Ok(Some(f)) if f == "1" => {}
        Ok(_) => return false,
        Err(err) => {
            tracing::error!(error = %err, "search index state unreadable; rebuild skipped");
            return true;
        }
    }
    let res = conn
        .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
        .and_then(|tx| {
            tx.execute_batch(schema::SEARCH_TRIGGERS_SQL)?;
            tx.execute_batch(
                "INSERT INTO nodes_fts(nodes_fts) VALUES('rebuild');\
             INSERT INTO nodes_fts_tri(nodes_fts_tri) VALUES('rebuild');\
             DELETE FROM kv_meta WHERE key = 'search.fts_stale';",
            )?;
            crate::schema_v22::rebuild_cjk_index_tx(&tx).map_err(|_| {
                rusqlite::Error::SqliteFailure(
                    rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_CORRUPT_VTAB),
                    None,
                )
            })?;
            if crate::durability::fts_table_exists(&tx, "memory_entries_fts").unwrap_or(false) {
                tx.execute_batch(crate::schema_v19::MEMORY_FTS_TRIGGERS_SQL)?;
                tx.execute_batch(
                    "INSERT INTO memory_entries_fts(memory_entries_fts) VALUES('rebuild');",
                )?;
            }
            tx.commit()
        });
    if let Err(err) = res {
        tracing::error!(
            key = DiagnosticKey::StorageSearchIndexCorrupt.as_key(),
            error = %err,
            "search index rebuild failed; search keeps using a plain scan"
        );
        return true;
    }
    tracing::info!("search index rebuilt");
    false
}
