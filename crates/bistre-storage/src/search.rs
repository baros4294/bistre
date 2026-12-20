//! Full-text search over messages (Spec 01 section 8): the ranked word index, the trigram
//! index for CJK and substrings, the bounded scan used while an index is stale or the
//! query is shorter than a trigram, and the one-time rebuild at open after corruption.

use rusqlite::{Connection, OptionalExtension, params, params_from_iter, types::Value};

use bistre_protocol::{BistreResult, DiagnosticKey, NodeRole, SearchHit};

use crate::{StorageHandle, map_sqlite_err, schema};

/// Full-text search within one thread: ?1 FTS query, ?2 thread id, ?3 limit.
pub(crate) const SEARCH_IN_THREAD_SQL: &str = "SELECT n.id, n.thread_id, n.role,
        snippet(nodes_fts, 0, '[', ']', '...', 16),
        n.created_at_ms
 FROM nodes_fts
 JOIN nodes n ON n.rowid = nodes_fts.rowid
 WHERE nodes_fts MATCH ?1 AND n.thread_id = ?2
 ORDER BY bm25(nodes_fts)
 LIMIT ?3";

/// Full-text search across every thread: ?1 FTS query, ?2 limit.
pub(crate) const SEARCH_ALL_SQL: &str = "SELECT n.id, n.thread_id, n.role,
        snippet(nodes_fts, 0, '[', ']', '...', 16),
        n.created_at_ms
 FROM nodes_fts
 JOIN nodes n ON n.rowid = nodes_fts.rowid
 WHERE nodes_fts MATCH ?1
 ORDER BY bm25(nodes_fts)
 LIMIT ?2";

/// Trigram search (CJK and mid-word substrings), in one thread: ?1 quoted phrase, ?2 thread, ?3 limit.
const SEARCH_TRI_IN_THREAD_SQL: &str = "SELECT n.id, n.thread_id, n.role,
        snippet(nodes_fts_tri, 0, '[', ']', '...', 16),
        n.created_at_ms
 FROM nodes_fts_tri
 JOIN nodes n ON n.rowid = nodes_fts_tri.rowid
 WHERE nodes_fts_tri MATCH ?1 AND n.thread_id = ?2
 ORDER BY bm25(nodes_fts_tri)
 LIMIT ?3";

/// Trigram search across every thread: ?1 quoted phrase, ?2 limit.
const SEARCH_TRI_ALL_SQL: &str = "SELECT n.id, n.thread_id, n.role,
        snippet(nodes_fts_tri, 0, '[', ']', '...', 16),
        n.created_at_ms
 FROM nodes_fts_tri
 JOIN nodes n ON n.rowid = nodes_fts_tri.rowid
 WHERE nodes_fts_tri MATCH ?1
 ORDER BY bm25(nodes_fts_tri)
 LIMIT ?2";

const MAX_SEARCH_TERMS: usize = 16;

impl StorageHandle {
    /// Full-text searches canonical nodes via SQLite FTS5, returning ranked snippets.
    pub fn search_nodes(
        &self,
        query: &str,
        thread_id: Option<&str>,
        limit: u32,
    ) -> BistreResult<Vec<SearchHit>> {
        let trimmed = query.trim();
        let terms = split_mixed_terms(trimmed);
        if terms.is_empty() {
            return Ok(Vec::new());
        }
        let capped_limit = i64::from(limit.clamp(1, 200));
        let conn = self.open_reader()?;
        let stale: Option<String> = conn
            .query_row(
                "SELECT value FROM kv_meta WHERE key = 'search.fts_stale'",
                [],
                |row| row.get(0),
            )
            .optional()
            .map_err(map_sqlite_err)?;
        if stale.as_deref() == Some("1") {
            return search_nodes_by_scan(&conn, &terms, thread_id, capped_limit);
        }

        let has_cjk = trimmed.chars().any(is_cjk_char);
        if !has_cjk {
            let fts_query = sanitize_fts_query(trimmed);
            let words = run_fts_search(
                &conn,
                (SEARCH_IN_THREAD_SQL, SEARCH_ALL_SQL),
                &fts_query,
                thread_id,
                capped_limit,
            )?;
            if !words.is_empty() {
                return Ok(words);
            }
            if trimmed.chars().count() < 3 {
                return search_nodes_by_scan(&conn, &terms, thread_id, capped_limit);
            }
        }
        search_nodes_trigram_or_hybrid(&conn, &terms, thread_id, capped_limit)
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

/// Splits queries on whitespace and Latin/CJK script boundaries (`"API設計"` -> `["API", "設計"]`,
/// `"hello世界"` -> `["hello", "世界"]`, `"rust 日本語"` -> `["rust", "日本語"]`).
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
/// terms (e.g. 2-char CJK like `"設計"`/`"世界"` or 2-char Latin like `"AI"`) via SQL `LIKE`
/// before `LIMIT`, falling back to a multi-term scan when no term has `>= 3` chars.
fn search_nodes_trigram_or_hybrid(
    conn: &Connection,
    terms: &[String],
    thread_id: Option<&str>,
    limit: i64,
) -> BistreResult<Vec<SearchHit>> {
    let (tri_terms, short_terms): (Vec<&str>, Vec<&str>) = terms
        .iter()
        .map(String::as_str)
        .partition(|t| t.chars().count() >= 3);
    if tri_terms.is_empty() {
        return search_nodes_by_scan(conn, terms, thread_id, limit);
    }
    let tri_query = tri_terms
        .iter()
        .map(|t| format!("\"{}\"", t.replace('"', "\"\"")))
        .collect::<Vec<_>>()
        .join(" ");
    if short_terms.is_empty() {
        return run_fts_search(
            conn,
            (SEARCH_TRI_IN_THREAD_SQL, SEARCH_TRI_ALL_SQL),
            &tri_query,
            thread_id,
            limit,
        );
    }

    let mut sql = String::from(
        "SELECT n.id, n.thread_id, n.role,
                snippet(nodes_fts_tri, 0, '[', ']', '...', 16),
                n.created_at_ms
         FROM nodes_fts_tri
         JOIN nodes n ON n.rowid = nodes_fts_tri.rowid
         WHERE nodes_fts_tri MATCH ?1",
    );
    let mut bind: Vec<Value> = vec![Value::Text(tri_query)];
    if let Some(tid) = thread_id {
        bind.push(Value::Text(tid.to_owned()));
        sql.push_str(" AND n.thread_id = ?");
        sql.push_str(&bind.len().to_string());
    }
    for term in &short_terms {
        bind.push(Value::Text(escape_like_pattern(term)));
        sql.push_str(" AND n.content LIKE ?");
        sql.push_str(&bind.len().to_string());
        sql.push_str(" ESCAPE '\\'");
    }
    bind.push(Value::Integer(limit));
    sql.push_str(" ORDER BY bm25(nodes_fts_tri) LIMIT ?");
    sql.push_str(&bind.len().to_string());

    let mut stmt = conn.prepare(&sql).map_err(map_sqlite_err)?;
    let rows = stmt
        .query_map(params_from_iter(bind), |row| {
            let role_raw: String = row.get(2)?;
            Ok(SearchHit {
                node_id: row.get(0)?,
                thread_id: row.get(1)?,
                role: NodeRole::parse(&role_raw),
                snippet: row.get(3)?,
                created_at_ms: row.get(4)?,
            })
        })
        .map_err(map_sqlite_err)?;
    rows.collect::<Result<Vec<_>, _>>().map_err(map_sqlite_err)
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
    limit: i64,
) -> BistreResult<Vec<SearchHit>> {
    let mut sql =
        String::from("SELECT id, thread_id, role, content, created_at_ms FROM nodes WHERE 1=1");
    let mut bind: Vec<Value> = Vec::with_capacity(terms.len() + 2);
    for term in terms {
        bind.push(Value::Text(escape_like_pattern(term)));
        sql.push_str(" AND content LIKE ?");
        sql.push_str(&bind.len().to_string());
        sql.push_str(" ESCAPE '\\'");
    }
    if let Some(tid) = thread_id {
        bind.push(Value::Text(tid.to_owned()));
        sql.push_str(" AND thread_id = ?");
        sql.push_str(&bind.len().to_string());
    }
    bind.push(Value::Integer(limit));
    sql.push_str(" ORDER BY rowid DESC LIMIT ?");
    sql.push_str(&bind.len().to_string());

    let mut stmt = conn.prepare(&sql).map_err(map_sqlite_err)?;
    let needle = terms.first().map_or_else(String::new, |t| t.to_lowercase());
    let rows = stmt
        .query_map(params_from_iter(bind), |row| {
            let role_raw: String = row.get(2)?;
            let content: String = row.get(3)?;
            Ok(SearchHit {
                node_id: row.get(0)?,
                thread_id: row.get(1)?,
                role: NodeRole::parse(&role_raw),
                snippet: scan_snippet(&content, &needle),
                created_at_ms: row.get(4)?,
            })
        })
        .map_err(map_sqlite_err)?;
    rows.collect::<Result<Vec<_>, _>>().map_err(map_sqlite_err)
}

/// About 80 characters around the first case-insensitive match, char-boundary safe and
/// immune to Unicode case-fold expansions (e.g. `U+0130` `'İ'` -> `"i\u{0307}"`) (`A-174`).
pub(crate) fn scan_snippet(content: &str, needle_lower: &str) -> String {
    if content.is_empty() {
        return String::new();
    }
    let mut lowered = String::with_capacity(content.len());
    let mut orig_char_for_lower_byte: Vec<usize> = Vec::with_capacity(content.len());
    for (orig_char_idx, ch) in content.chars().enumerate() {
        for low_ch in ch.to_lowercase() {
            lowered.push(low_ch);
            orig_char_for_lower_byte.resize(lowered.len(), orig_char_idx);
        }
    }
    let (match_start_char, match_end_char) = if needle_lower.is_empty() {
        (0, 0)
    } else if let Some(at_byte) = lowered.find(needle_lower) {
        let start = orig_char_for_lower_byte.get(at_byte).copied().unwrap_or(0);
        let end_byte = at_byte.saturating_add(needle_lower.len());
        let end = end_byte
            .checked_sub(1)
            .and_then(|last| orig_char_for_lower_byte.get(last).copied())
            .map_or(start, |idx| idx.saturating_add(1));
        (start, end)
    } else {
        (0, 0)
    };
    let start_char = match_start_char.saturating_sub(40);
    let end_char = match_end_char.saturating_add(40);
    content
        .chars()
        .skip(start_char)
        .take(end_char.saturating_sub(start_char))
        .collect()
}

/// Runs one FTS query (`(in_thread_sql, all_sql)`) and maps rows to hits.
fn run_fts_search(
    conn: &Connection,
    (in_thread_sql, all_sql): (&str, &str),
    query: &str,
    thread_id: Option<&str>,
    limit: i64,
) -> BistreResult<Vec<SearchHit>> {
    let map_row = |row: &rusqlite::Row<'_>| -> rusqlite::Result<SearchHit> {
        let role_raw: String = row.get(2)?;
        Ok(SearchHit {
            node_id: row.get(0)?,
            thread_id: row.get(1)?,
            role: NodeRole::parse(&role_raw),
            snippet: row.get(3)?,
            created_at_ms: row.get(4)?,
        })
    };
    if let Some(tid) = thread_id {
        let mut stmt = conn.prepare_cached(in_thread_sql).map_err(map_sqlite_err)?;
        let rows = stmt
            .query_map(params![query, tid, limit], map_row)
            .map_err(map_sqlite_err)?;
        rows.collect::<Result<Vec<_>, _>>().map_err(map_sqlite_err)
    } else {
        let mut stmt = conn.prepare_cached(all_sql).map_err(map_sqlite_err)?;
        let rows = stmt
            .query_map(params![query, limit], map_row)
            .map_err(map_sqlite_err)?;
        rows.collect::<Result<Vec<_>, _>>().map_err(map_sqlite_err)
    }
}

/// When the search index was marked stale, rebuild both full-text indexes from `nodes`
/// and restore their triggers, once, at open (before any write; never live). A failed
/// rebuild is logged and search stays on the plain scan; opening never fails for it.
pub(crate) fn rebuild_stale_search_index(conn: &mut Connection) {
    let stale = conn
        .query_row(
            "SELECT value FROM kv_meta WHERE key = 'search.fts_stale'",
            [],
            |row| row.get::<_, String>(0),
        )
        .optional();
    match stale {
        Ok(Some(flag)) if flag == "1" => {}
        Ok(_) => return,
        Err(err) => {
            tracing::error!(error = %err, "search index state unreadable; rebuild skipped");
            return;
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
        Ok(()) => tracing::info!("search index rebuilt"),
        Err(err) => tracing::error!(
            key = DiagnosticKey::StorageSearchIndexCorrupt.as_key(),
            error = %err,
            "search index rebuild failed; search keeps using a plain scan"
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn search_nodes_handles_mixed_latin_and_cjk_queries() -> BistreResult<()> {
        let dir = tempfile::tempdir()
            .map_err(|_| bistre_protocol::BistreError::new(DiagnosticKey::StorageIoError))?;
        let store = StorageHandle::open(dir.path().join("search_cjk.db"))?;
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
