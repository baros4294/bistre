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
        let trimmed = query.trim();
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
        let has_cjk = trimmed.chars().any(is_cjk_char);
        if !has_cjk {
            let fts_query = sanitize_fts_query(trimmed);
            let words = if filter.is_empty() {
                run_fts_search(
                    &conn,
                    (SEARCH_IN_THREAD_SQL, SEARCH_ALL_SQL),
                    &fts_query,
                    thread_id,
                    capped_limit,
                    &needle,
                )?
            } else {
                let spec = FtsQuerySpec {
                    table: "nodes_fts",
                    fts_query: &fts_query,
                    thread_id,
                    filter,
                    short_terms: &[],
                    limit: capped_limit,
                    needle_lower: &needle,
                };
                run_filtered_fts_search(&conn, &spec)?
            };
            if !words.is_empty() {
                return Ok(words);
            }
            if trimmed.chars().count() < 3 {
                return search_nodes_by_scan(&conn, &terms, thread_id, filter, capped_limit);
            }
        }
        search_nodes_trigram_or_hybrid(&conn, &terms, thread_id, filter, capped_limit, &needle)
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
fn split_mixed_terms(raw: &str) -> Vec<String> {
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
    if short_terms.is_empty() && filter.is_empty() {
        return run_fts_search(
            conn,
            (SEARCH_TRI_IN_THREAD_SQL, SEARCH_TRI_ALL_SQL),
            &tri_query,
            thread_id,
            limit,
            needle_lower,
        );
    }
    let spec = FtsQuerySpec {
        table: "nodes_fts_tri",
        fts_query: &tri_query,
        thread_id,
        filter,
        short_terms: &short_terms,
        limit,
        needle_lower,
    };
    run_filtered_fts_search(conn, &spec)
}

struct FtsQuerySpec<'a> {
    table: &'a str,
    fts_query: &'a str,
    thread_id: Option<&'a str>,
    filter: &'a SearchNodesFilter,
    short_terms: &'a [&'a str],
    limit: i64,
    needle_lower: &'a str,
}

fn run_filtered_fts_search(
    conn: &Connection,
    spec: &FtsQuerySpec<'_>,
) -> BistreResult<Vec<SearchHit>> {
    let fts_table = spec.table;
    let mut sql = format!(
        "SELECT n.id, n.thread_id, n.role, n.content, n.created_at_ms,
                COALESCE(t.title, ''), COALESCE(t.workspace_id, '')
         FROM (
             SELECT {fts_table}.rowid AS hit_rowid
             FROM {fts_table}
             CROSS JOIN nodes nf ON nf.rowid = {fts_table}.rowid"
    );
    if spec.filter.workspace_id.is_some() {
        sql.push_str(" CROSS JOIN threads tf ON tf.id = nf.thread_id");
    }
    sql.push_str(" WHERE ");
    sql.push_str(fts_table);
    sql.push_str(" MATCH ?1");
    let mut bind: Vec<Value> = vec![Value::Text(spec.fts_query.to_owned())];
    append_node_filters(
        &mut sql,
        &mut bind,
        "nf",
        Some("tf"),
        spec.thread_id,
        spec.filter,
    );
    for term in spec.short_terms {
        bind.push(Value::Text(escape_like_pattern(term)));
        sql.push_str(" AND nf.content LIKE ?");
        sql.push_str(&bind.len().to_string());
        sql.push_str(" ESCAPE '\\'");
    }
    bind.push(Value::Integer(spec.limit));
    sql.push_str(" ORDER BY ");
    sql.push_str(fts_table);
    sql.push_str(".rank LIMIT ?");
    sql.push_str(&bind.len().to_string());
    sql.push_str(
        ") h CROSS JOIN nodes n ON n.rowid = h.hit_rowid \
         LEFT JOIN threads t ON t.id = n.thread_id",
    );

    crate::query_all(conn, &sql, params_from_iter(bind), |row| {
        map_search_hit(row, spec.needle_lower, true)
    })
}

fn push_clause(sql: &mut String, alias: &str, col_op: &str, param_idx: usize) {
    sql.push_str(" AND ");
    sql.push_str(alias);
    sql.push('.');
    sql.push_str(col_op);
    sql.push_str(" ?");
    sql.push_str(&param_idx.to_string());
}

fn append_node_filters(
    sql: &mut String,
    bind: &mut Vec<Value>,
    node_alias: &str,
    thread_alias: Option<&str>,
    thread_id: Option<&str>,
    filter: &SearchNodesFilter,
) {
    if let Some(tid) = thread_id {
        bind.push(Value::Text(tid.to_owned()));
        push_clause(sql, node_alias, "thread_id =", bind.len());
    }
    if let (Some(wid), Some(ta)) = (filter.workspace_id.as_deref(), thread_alias) {
        bind.push(Value::Text(wid.to_owned()));
        push_clause(sql, ta, "workspace_id =", bind.len());
    }
    if let Some(role) = filter.role {
        bind.push(Value::Text(role.as_str().to_owned()));
        push_clause(sql, node_alias, "role =", bind.len());
    }
    if let Some(after_ms) = filter.created_after_ms {
        bind.push(Value::Integer(after_ms));
        push_clause(sql, node_alias, "created_at_ms >=", bind.len());
    }
    if let Some(before_ms) = filter.created_before_ms {
        bind.push(Value::Integer(before_ms));
        push_clause(sql, node_alias, "created_at_ms <=", bind.len());
    }
}

fn escape_like_pattern(term: &str) -> String {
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

/// Quotes user terms safely for FTS5 MATCH so punctuation/operators never cause SQL errors.
fn sanitize_fts_query(raw: &str) -> String {
    raw.split_whitespace()
        .map(|token| {
            let escaped = token.replace('"', "\"\"");
            format!("\"{escaped}\"*")
        })
        .collect::<Vec<_>>()
        .join(" ")
}

/// Multi-term bounded `LIKE` scan (`%` and `_` escaped) used when FTS is stale or all terms
/// are shorter than a trigram (`< 3` chars).
fn search_nodes_by_scan(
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
    for term in terms {
        bind.push(Value::Text(escape_like_pattern(term)));
        sql.push_str(" AND n.content LIKE ?");
        sql.push_str(&bind.len().to_string());
        sql.push_str(" ESCAPE '\\'");
    }
    append_node_filters(&mut sql, &mut bind, "n", Some("t"), thread_id, filter);
    bind.push(Value::Integer(limit));
    sql.push_str(" ORDER BY n.rowid DESC LIMIT ?");
    sql.push_str(&bind.len().to_string());

    let needle = terms.first().map_or_else(String::new, |t| t.to_lowercase());
    crate::query_all(conn, &sql, params_from_iter(bind), |row| {
        map_search_hit(row, &needle, false)
    })
}

fn map_search_hit(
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

/// Runs one FTS query (`(in_thread_sql, all_sql)`) and maps only the `<= limit` hits to snippets.
fn run_fts_search(
    conn: &Connection,
    (in_thread_sql, all_sql): (&str, &str),
    query: &str,
    thread_id: Option<&str>,
    limit: i64,
    needle_lower: &str,
) -> BistreResult<Vec<SearchHit>> {
    let mapper = |row: &rusqlite::Row<'_>| map_search_hit(row, needle_lower, true);
    if let Some(tid) = thread_id {
        crate::query_all(conn, in_thread_sql, params![query, tid, limit], mapper)
    } else {
        crate::query_all(conn, all_sql, params![query, limit], mapper)
    }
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
