//! Full-text search over messages (Spec 01 section 8): the ranked word index, the trigram
//! index for CJK and substrings, the bounded scan used while an index is stale or the
//! query is shorter than a trigram, and the one-time rebuild at open after corruption.

use std::sync::atomic::Ordering;

use rusqlite::{Connection, params, params_from_iter, types::Value};

use bistre_protocol::{
    BistreResult, DiagnosticKey, NodeRole, SearchHit, SearchNodesFilter, build_search_snippet,
};

use crate::{StorageHandle, schema};

/// Full-text search within one thread: ?1 FTS query, ?2 thread id, ?3 limit.
/// Pushes BM25 ranking + `LIMIT` down to `(rowid)` before hydrating `nodes.content`.
pub(crate) const SEARCH_IN_THREAD_SQL: &str =
    "SELECT n.id, n.thread_id, n.role, n.content, n.created_at_ms,
            COALESCE(t.title, ''), COALESCE(t.workspace_id, '')
 FROM (SELECT nodes_fts.rowid AS hit_rowid FROM nodes_fts
       CROSS JOIN nodes nf ON nf.rowid = nodes_fts.rowid
       WHERE nodes_fts MATCH ?1 AND nf.thread_id = ?2
       ORDER BY nodes_fts.rank LIMIT ?3) h
 CROSS JOIN nodes n ON n.rowid = h.hit_rowid
 LEFT JOIN threads t ON t.id = n.thread_id";

/// Full-text search across every thread: ?1 FTS query, ?2 limit.
/// Pushes BM25 ranking + `LIMIT` down to `(rowid)` before hydrating `nodes.content`.
pub(crate) const SEARCH_ALL_SQL: &str =
    "SELECT n.id, n.thread_id, n.role, n.content, n.created_at_ms,
            COALESCE(t.title, ''), COALESCE(t.workspace_id, '')
 FROM (SELECT nodes_fts.rowid AS hit_rowid FROM nodes_fts
       WHERE nodes_fts MATCH ?1 ORDER BY nodes_fts.rank LIMIT ?2) h
 CROSS JOIN nodes n ON n.rowid = h.hit_rowid
 LEFT JOIN threads t ON t.id = n.thread_id";

/// Trigram search (CJK and mid-word substrings), in one thread: ?1 quoted phrase, ?2 thread, ?3 limit.
pub(crate) const SEARCH_TRI_IN_THREAD_SQL: &str =
    "SELECT n.id, n.thread_id, n.role, n.content, n.created_at_ms,
            COALESCE(t.title, ''), COALESCE(t.workspace_id, '')
 FROM (SELECT nodes_fts_tri.rowid AS hit_rowid FROM nodes_fts_tri
       CROSS JOIN nodes nf ON nf.rowid = nodes_fts_tri.rowid
       WHERE nodes_fts_tri MATCH ?1 AND nf.thread_id = ?2
       ORDER BY nodes_fts_tri.rank LIMIT ?3) h
 CROSS JOIN nodes n ON n.rowid = h.hit_rowid
 LEFT JOIN threads t ON t.id = n.thread_id";

/// Trigram search across every thread: ?1 quoted phrase, ?2 limit.
pub(crate) const SEARCH_TRI_ALL_SQL: &str =
    "SELECT n.id, n.thread_id, n.role, n.content, n.created_at_ms,
            COALESCE(t.title, ''), COALESCE(t.workspace_id, '')
 FROM (SELECT nodes_fts_tri.rowid AS hit_rowid FROM nodes_fts_tri
       WHERE nodes_fts_tri MATCH ?1 ORDER BY nodes_fts_tri.rank LIMIT ?2) h
 CROSS JOIN nodes n ON n.rowid = h.hit_rowid
 LEFT JOIN threads t ON t.id = n.thread_id";

const MAX_SEARCH_TERMS: usize = 16;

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
        let cleaned = strip_nul_bytes(query);
        let trimmed = cleaned.trim();
        let terms = split_mixed_terms(trimmed);
        if terms.is_empty() {
            return Ok(Vec::new());
        }
        let capped_limit = i64::from(limit.clamp(1, 200));
        let conn = self.open_reader()?;
        if self.fts_stale.load(Ordering::Acquire) {
            return search_nodes_by_scan(&conn, &terms, thread_id, filter, capped_limit);
        }

        let needle = terms.first().map_or_else(String::new, |t| t.to_lowercase());
        if !trimmed.chars().any(is_cjk_char) {
            let fts_query = sanitize_fts_query(trimmed);
            match run_fts_query(
                &conn,
                ("nodes_fts", SEARCH_IN_THREAD_SQL, SEARCH_ALL_SQL),
                &fts_query,
                (thread_id, filter, &[]),
                capped_limit,
                &needle,
            ) {
                Ok(words) if !words.is_empty() => return Ok(words),
                Ok(_) => {}
                Err(err) if err.key == DiagnosticKey::StorageSearchIndexCorrupt => {
                    return search_nodes_by_scan(&conn, &terms, thread_id, filter, capped_limit);
                }
                Err(err) => return Err(err),
            }
        }
        match search_nodes_trigram_or_hybrid(
            &conn,
            &terms,
            thread_id,
            filter,
            capped_limit,
            &needle,
        ) {
            Err(err) if err.key == DiagnosticKey::StorageSearchIndexCorrupt => {
                search_nodes_by_scan(&conn, &terms, thread_id, filter, capped_limit)
            }
            other => other,
        }
    }
}

fn is_cjk_char(ch: char) -> bool {
    matches!(
        ch,
        '\u{1100}'..='\u{11FF}'
            | '\u{3000}'..='\u{30FF}'
            | '\u{3130}'..='\u{318F}'
            | '\u{3400}'..='\u{4DBF}'
            | '\u{4E00}'..='\u{9FFF}'
            | '\u{AC00}'..='\u{D7AF}'
            | '\u{F900}'..='\u{FAFF}'
            | '\u{FF65}'..='\u{FF9F}'
            | '\u{20000}'..='\u{2FA1F}'
    )
}

/// Splits queries on whitespace and Latin/CJK script boundaries (`"API設計"` -> `["API", "設計"]`).
pub(crate) fn split_mixed_terms(raw: &str) -> Vec<String> {
    let mut terms = Vec::new();
    for word in raw.split_whitespace() {
        let mut cur = String::new();
        let mut cur_cjk: Option<bool> = None;
        for ch in word.chars() {
            let cjk = is_cjk_char(ch);
            if cur_cjk.is_some_and(|prev| prev != cjk) && !cur.is_empty() {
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
            if terms.len() >= MAX_SEARCH_TERMS {
                return terms;
            }
        }
    }
    terms
}

/// Uses `nodes_fts_tri` for all `>= 3`-char terms (indexed BM25) and filters any `< 3`-char
/// terms via SQL `LIKE` before `LIMIT`, falling back to a multi-term scan when none is `>= 3` chars.
fn search_nodes_trigram_or_hybrid(
    conn: &Connection,
    terms: &[String],
    thread_id: Option<&str>,
    filter: &SearchNodesFilter,
    limit: i64,
    needle_lower: &str,
) -> BistreResult<Vec<SearchHit>> {
    let (tri_terms, short_terms): (Vec<&str>, Vec<&str>) = terms
        .iter()
        .map(String::as_str)
        .partition(|t| t.chars().count() >= 3);
    if tri_terms.is_empty() {
        return search_nodes_by_scan(conn, terms, thread_id, filter, limit);
    }
    let tri_query = tri_terms
        .iter()
        .map(|t| format!("\"{}\"", t.replace('"', "\"\"")))
        .collect::<Vec<_>>()
        .join(" ");
    run_fts_query(
        conn,
        (
            "nodes_fts_tri",
            SEARCH_TRI_IN_THREAD_SQL,
            SEARCH_TRI_ALL_SQL,
        ),
        &tri_query,
        (thread_id, filter, &short_terms),
        limit,
        needle_lower,
    )
}

fn run_fts_query(
    conn: &Connection,
    (fts_table, in_thread_sql, all_sql): (&str, &str, &str),
    fts_query: &str,
    (thread_id, filter, short_terms): (Option<&str>, &SearchNodesFilter, &[&str]),
    limit: i64,
    needle_lower: &str,
) -> BistreResult<Vec<SearchHit>> {
    let mapper = |row: &rusqlite::Row<'_>| map_search_hit(row, needle_lower, true);
    if short_terms.is_empty() && filter.is_empty() {
        return match thread_id {
            Some(tid) => {
                crate::query_all(conn, in_thread_sql, params![fts_query, tid, limit], mapper)
            }
            None => crate::query_all(conn, all_sql, params![fts_query, limit], mapper),
        };
    }
    let join_threads = if filter.workspace_id.is_some() {
        " CROSS JOIN threads tf ON tf.id = nf.thread_id"
    } else {
        ""
    };
    let mut sql = format!(
        "SELECT n.id, n.thread_id, n.role, n.content, n.created_at_ms, \
         COALESCE(t.title, ''), COALESCE(t.workspace_id, '') \
         FROM (SELECT {fts_table}.rowid AS hit_rowid FROM {fts_table} \
         CROSS JOIN nodes nf ON nf.rowid = {fts_table}.rowid{join_threads} \
         WHERE {fts_table} MATCH ?1"
    );
    let mut bind: Vec<Value> = vec![Value::Text(fts_query.to_owned())];
    append_node_filters(&mut sql, &mut bind, ("nf", "tf"), thread_id, filter);
    append_like_terms(&mut sql, &mut bind, "nf", short_terms.iter().copied());
    bind.push(Value::Integer(limit));
    sql.push_str(&format!(
        " ORDER BY {fts_table}.rank LIMIT ?{}) h \
         CROSS JOIN nodes n ON n.rowid = h.hit_rowid \
         LEFT JOIN threads t ON t.id = n.thread_id",
        bind.len()
    ));
    crate::query_all(conn, &sql, params_from_iter(bind), mapper)
}

fn push_filter(sql: &mut String, bind: &mut Vec<Value>, alias: &str, col_op: &str, value: Value) {
    bind.push(value);
    sql.push_str(&format!(" AND {alias}.{col_op} ?{}", bind.len()));
}

fn append_like_terms<'a>(
    sql: &mut String,
    bind: &mut Vec<Value>,
    alias: &str,
    terms: impl IntoIterator<Item = &'a str>,
) {
    for term in terms {
        bind.push(Value::Text(escape_like_pattern(term)));
        sql.push_str(&format!(
            " AND {alias}.content LIKE ?{} ESCAPE '\\'",
            bind.len()
        ));
    }
}

fn append_node_filters(
    sql: &mut String,
    bind: &mut Vec<Value>,
    (node_alias, thread_alias): (&str, &str),
    thread_id: Option<&str>,
    filter: &SearchNodesFilter,
) {
    if let Some(tid) = thread_id {
        push_filter(
            sql,
            bind,
            node_alias,
            "thread_id =",
            Value::Text(tid.to_owned()),
        );
    }
    if let Some(wid) = filter.workspace_id.as_deref() {
        push_filter(
            sql,
            bind,
            thread_alias,
            "workspace_id =",
            Value::Text(wid.to_owned()),
        );
    }
    if let Some(role) = filter.role {
        push_filter(
            sql,
            bind,
            node_alias,
            "role =",
            Value::Text(role.as_str().to_owned()),
        );
    }
    if let Some(after_ms) = filter.created_after_ms {
        push_filter(
            sql,
            bind,
            node_alias,
            "created_at_ms >=",
            Value::Integer(after_ms),
        );
    }
    if let Some(before_ms) = filter.created_before_ms {
        push_filter(
            sql,
            bind,
            node_alias,
            "created_at_ms <=",
            Value::Integer(before_ms),
        );
    }
}

pub(crate) fn escape_like_pattern(term: &str) -> String {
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

pub(crate) fn strip_nul_bytes(raw: &str) -> std::borrow::Cow<'_, str> {
    if raw.contains('\0') {
        std::borrow::Cow::Owned(raw.replace('\0', " "))
    } else {
        std::borrow::Cow::Borrowed(raw)
    }
}

/// Quotes user terms safely for FTS5 MATCH so punctuation/operators never cause SQL errors.
pub(crate) fn sanitize_fts_query(raw: &str) -> String {
    strip_nul_bytes(raw)
        .split_whitespace()
        .take(MAX_SEARCH_TERMS)
        .map(|token| {
            let escaped = token.replace('"', "\"\"");
            format!("\"{escaped}\"*")
        })
        .collect::<Vec<_>>()
        .join(" ")
}

/// Quotes user terms as a ranked BM25 `OR` FTS5 query for fallback recall.
pub(crate) fn sanitize_fts_or_query(raw: &str) -> String {
    strip_nul_bytes(raw)
        .split_whitespace()
        .take(MAX_SEARCH_TERMS)
        .map(|token| {
            let escaped = token.replace('"', "\"\"");
            format!("\"{escaped}\"*")
        })
        .collect::<Vec<_>>()
        .join(" OR ")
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
    let mut sql = String::from(
        "SELECT n.id, n.thread_id, n.role, n.content, n.created_at_ms,
                COALESCE(t.title, ''), COALESCE(t.workspace_id, '')
         FROM nodes n
         LEFT JOIN threads t ON t.id = n.thread_id
         WHERE 1=1",
    );
    let mut bind: Vec<Value> = Vec::with_capacity(terms.len() + 6);
    append_like_terms(&mut sql, &mut bind, "n", terms.iter().map(String::as_str));
    append_node_filters(&mut sql, &mut bind, ("n", "t"), thread_id, filter);
    bind.push(Value::Integer(limit));
    sql.push_str(&format!(" ORDER BY n.rowid DESC LIMIT ?{}", bind.len()));

    let needle = terms.first().map_or_else(String::new, |t| t.to_lowercase());
    crate::query_all(conn, &sql, params_from_iter(bind), |row| {
        map_search_hit(row, &needle, false)
    })
}

pub(crate) fn map_search_hit(
    row: &rusqlite::Row<'_>,
    needle_lower: &str,
    bracket_match: bool,
) -> rusqlite::Result<SearchHit> {
    let role_raw: String = row.get(2)?;
    let content: String = row.get(3)?;
    Ok(SearchHit {
        node_id: row.get(0)?,
        thread_id: row.get(1)?,
        thread_title: row.get(5)?,
        workspace_id: row.get(6)?,
        role: NodeRole::parse(&role_raw),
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
        Ok(Some(flag)) if flag == "1" => {}
        Ok(_) => return false,
        Err(err) => {
            tracing::error!(error = %err, "search index state unreadable; rebuild skipped");
            return true;
        }
    }
    let rebuilt = conn
        .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
        .and_then(|tx| {
            tx.execute_batch(schema::SEARCH_TRIGGERS_SQL)?;
            tx.execute_batch(
                "INSERT INTO nodes_fts(nodes_fts) VALUES('rebuild');
                 INSERT INTO nodes_fts_tri(nodes_fts_tri) VALUES('rebuild');
                 DELETE FROM kv_meta WHERE key = 'search.fts_stale';",
            )?;
            if crate::durability::fts_table_exists(&tx, "memory_entries_fts").unwrap_or(false) {
                tx.execute_batch(crate::schema_v19::MEMORY_FTS_TRIGGERS_SQL)?;
                tx.execute_batch(
                    "INSERT INTO memory_entries_fts(memory_entries_fts) VALUES('rebuild');",
                )?;
            }
            tx.commit()
        });
    match rebuilt {
        Ok(()) => {
            tracing::info!("search index rebuilt");
            false
        }
        Err(err) => {
            tracing::error!(
                key = DiagnosticKey::StorageSearchIndexCorrupt.as_key(),
                error = %err,
                "search index rebuild failed; search keeps using a plain scan"
            );
            true
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn search_nodes_handles_mixed_latin_and_cjk_queries() -> BistreResult<()> {
        let dir = tempfile::tempdir()
            .map_err(|_| bistre_protocol::BistreError::new(DiagnosticKey::StorageIoError))?;
        let store = StorageHandle::open_test_ephemeral(dir.path().join("search_cjk.db"))?;
        let t = store.create_thread(None, "CJK", bistre_protocol::ThreadMode::Act, None, None)?;
        for content in [
            "日本語のrust解説とノート",
            "新しいAPI設計ガイド",
            "Greeting: hello世界!",
            "AI設計のまとめ",
        ] {
            store.append_node(t.id.clone(), None, NodeRole::User, content.to_owned(), None)?;
        }

        assert_eq!(store.search_nodes("rust 日本語", Some(&t.id), 10)?.len(), 1);
        assert_eq!(store.search_nodes("API設計", Some(&t.id), 10)?.len(), 1);
        assert_eq!(store.search_nodes("hello世界", Some(&t.id), 10)?.len(), 1);
        assert_eq!(store.search_nodes("AI設計", Some(&t.id), 10)?.len(), 1);
        assert_eq!(store.search_nodes("rust 設計", Some(&t.id), 10)?.len(), 0);
        Ok(())
    }
}
