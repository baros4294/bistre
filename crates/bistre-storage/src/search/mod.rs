//! Full-text search over messages: the ranked word index (`nodes_fts`), the CJK unigram/bigram
//! index (`nodes_fts_cjk`), and the bounded `LIKE` scan fallback.

mod maintenance;
mod sql_builder;
mod tokenizer;

use std::sync::Arc;
use std::sync::atomic::Ordering;

use rusqlite::{Connection, params, types::Value};

use bistre_protocol::{
    BistreResult, DiagnosticKey, NodeRole, SearchHit, SearchNodesFilter, build_search_snippet,
};

use crate::StorageHandle;

pub(crate) use maintenance::{
    clear_memory_cjk_in_tx, delete_fts_for_doomed_nodes_in_tx, delete_fts_for_thread_in_tx,
    delete_memory_cjk_for_thread_in_tx, delete_memory_cjk_row, disable_corrupt_search_index_on,
    rebuild_stale_search_index, sync_memory_cjk_upsert, sync_node_cjk_insert,
};
#[cfg(test)]
pub(crate) use sql_builder::build_scan_query;
pub(crate) use sql_builder::{
    SqlQuery, append_like_terms, append_memory_like_terms, append_node_filters,
    search_nodes_by_scan,
};
#[cfg(test)]
pub(crate) use tokenizer::split_mixed_terms;
pub(crate) use tokenizer::{build_cjk_fts_query, extract_cjk_tokens, is_cjk_char};
pub use tokenizer::{
    escape_like_pattern, prepare_query, sanitize_fts_or_query, sanitize_fts_query, strip_nul_bytes,
};

macro_rules! node_hit_select_sql {
    ($($suffix:literal),+) => {
        concat!(
            "SELECT n.id, n.thread_id, n.role, n.content, n.created_at_ms, COALESCE(t.title, ''), COALESCE(t.workspace_id, '') ",
            $($suffix),+
        )
    };
}
pub(crate) use node_hit_select_sql;

macro_rules! search_sql {
    ($fts:literal) => {
        node_hit_select_sql!(
            "FROM (SELECT ", $fts, ".rowid AS hit_rowid FROM ", $fts, " WHERE ", $fts, " MATCH ?1 ORDER BY ", $fts,
            ".rank LIMIT ?2) h CROSS JOIN nodes n ON n.rowid = h.hit_rowid LEFT JOIN threads t ON t.id = n.thread_id"
        )
    };
    ($fts:literal, thread) => {
        node_hit_select_sql!(
            "FROM (SELECT ", $fts, ".rowid AS hit_rowid FROM ", $fts, " CROSS JOIN nodes nf ON nf.rowid = ", $fts,
            ".rowid WHERE ", $fts, " MATCH ?1 AND nf.thread_id = ?2 ORDER BY ", $fts,
            ".rank LIMIT ?3) h CROSS JOIN nodes n ON n.rowid = h.hit_rowid LEFT JOIN threads t ON t.id = n.thread_id"
        )
    };
    (filtered, $fts:literal, $jt:literal) => {
        node_hit_select_sql!(
            "FROM (SELECT ", $fts, ".rowid AS hit_rowid FROM ", $fts,
            " CROSS JOIN nodes nf ON nf.rowid = ", $fts, ".rowid", $jt, " WHERE ", $fts, " MATCH ?1"
        )
    };
}

pub(crate) const SEARCH_IN_THREAD_SQL: &str = search_sql!("nodes_fts", thread);
pub(crate) const SEARCH_ALL_SQL: &str = search_sql!("nodes_fts");
pub(crate) const SEARCH_CJK_IN_THREAD_SQL: &str = search_sql!("nodes_fts_cjk", thread);
pub(crate) const SEARCH_CJK_ALL_SQL: &str = search_sql!("nodes_fts_cjk");
const FILTERED_WORD_SQL: &str = search_sql!(filtered, "nodes_fts", "");
const FILTERED_WORD_WS_SQL: &str = search_sql!(
    filtered,
    "nodes_fts",
    " CROSS JOIN threads tf ON tf.id = nf.thread_id"
);
const FILTERED_CJK_SQL: &str = search_sql!(filtered, "nodes_fts_cjk", "");
const FILTERED_CJK_WS_SQL: &str = search_sql!(
    filtered,
    "nodes_fts_cjk",
    " CROSS JOIN threads tf ON tf.id = nf.thread_id"
);

#[derive(Clone, Copy)]
enum FtsIndex {
    Word,
    Cjk,
}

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

    /// Full-text searches canonical nodes with optional workspace, role, and date filters
    /// pushed inside the SQLite FTS5 subquery before `LIMIT`.
    pub fn search_nodes_filtered(
        &self,
        query: &str,
        thread_id: Option<&str>,
        limit: u32,
        filter: &SearchNodesFilter,
    ) -> BistreResult<Vec<SearchHit>> {
        let conn = self.open_reader()?;
        self.search_nodes_filtered_on(&conn, query, thread_id, limit, filter)
    }

    pub(crate) fn search_nodes_filtered_on(
        &self,
        conn: &Connection,
        query: &str,
        thread_id: Option<&str>,
        limit: u32,
        filter: &SearchNodesFilter,
    ) -> BistreResult<Vec<SearchHit>> {
        let Some((trimmed, terms, capped_limit)) = prepare_query(query, limit, 200) else {
            return Ok(Vec::new());
        };
        let scan = || search_nodes_by_scan(conn, &terms, thread_id, filter, capped_limit);
        if self.shared.fts_stale.load(Ordering::Acquire) {
            return scan();
        }

        let terms_lower: Vec<String> = terms.iter().map(|t| t.to_lowercase()).collect();
        if !trimmed.chars().any(is_cjk_char) {
            let sq = sanitize_fts_query(&trimmed);
            if !sq.is_empty() {
                let ctx = (thread_id, filter, &[][..]);
                match run_fts_query(conn, FtsIndex::Word, &sq, ctx, capped_limit, &terms_lower) {
                    Ok(words) if !words.is_empty() => return Ok(words),
                    Ok(_) => {}
                    Err(e) => return self.or_scan_on_fts_corrupt(Err(e), scan),
                }
            }
        }
        self.or_scan_on_fts_corrupt(
            search_nodes_cjk_or_scan(conn, &terms, thread_id, filter, capped_limit, &terms_lower),
            scan,
        )
    }

    /// Runs a non-CJK FTS5 `AND` query, retrying with `OR` on empty multi-term results, and
    /// falls back to `scan` on empty sanitized input or `StorageSearchIndexCorrupt`.
    pub(crate) fn run_fts_and_or_fallback<T>(
        &self,
        trimmed: &str,
        term_count: usize,
        mut run_fts: impl FnMut(&str) -> BistreResult<Vec<T>>,
        scan: impl FnOnce() -> BistreResult<Vec<T>>,
    ) -> BistreResult<Vec<T>> {
        let sq = sanitize_fts_query(trimmed);
        if sq.is_empty() {
            return scan();
        }
        let mut res = run_fts(&sq);
        if res.as_ref().is_ok_and(Vec::is_empty) && term_count > 1 {
            let or_sq = sanitize_fts_or_query(trimmed);
            if !or_sq.is_empty() {
                res = run_fts(&or_sq);
            }
        }
        self.or_scan_on_fts_corrupt(res, scan)
    }

    /// Marks the FTS indexes stale in memory, drops search triggers, and persists
    /// `search.fts_stale = '1'` once.
    pub(crate) fn mark_fts_stale(&self) {
        if self.shared.fts_stale.swap(true, Ordering::AcqRel) {
            return;
        }
        let shared = Arc::clone(&self.shared);
        if let Err(err) = self.write(move |conn| disable_corrupt_search_index_on(conn, &shared)) {
            tracing::error!(
                key = err.key.as_key(),
                "search index corrupt: failed to drop search triggers and persist search.fts_stale flag"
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

fn search_nodes_cjk_or_scan(
    conn: &Connection,
    terms: &[String],
    thread_id: Option<&str>,
    filter: &SearchNodesFilter,
    limit: i64,
    terms_lower: &[String],
) -> BistreResult<Vec<SearchHit>> {
    if let Some((q, verify)) = build_cjk_fts_query(terms) {
        return run_fts_query(
            conn,
            FtsIndex::Cjk,
            &q,
            (thread_id, filter, &verify),
            limit,
            terms_lower,
        );
    }
    search_nodes_by_scan(conn, terms, thread_id, filter, limit)
}

fn run_fts_query(
    conn: &Connection,
    index: FtsIndex,
    fts_query: &str,
    (thread_id, filter, short_terms): (Option<&str>, &SearchNodesFilter, &[&str]),
    limit: i64,
    terms_lower: &[String],
) -> BistreResult<Vec<SearchHit>> {
    let (fts, in_thread_sql, all_sql) = match index {
        FtsIndex::Cjk => (
            "nodes_fts_cjk",
            SEARCH_CJK_IN_THREAD_SQL,
            SEARCH_CJK_ALL_SQL,
        ),
        FtsIndex::Word => ("nodes_fts", SEARCH_IN_THREAD_SQL, SEARCH_ALL_SQL),
    };
    let mapper = |row: &rusqlite::Row<'_>| map_search_hit(row, terms_lower);
    if short_terms.is_empty() && filter.is_empty() {
        return match thread_id {
            Some(tid) => {
                crate::query_all(conn, in_thread_sql, params![fts_query, tid, limit], mapper)
            }
            None => crate::query_all(conn, all_sql, params![fts_query, limit], mapper),
        };
    }
    let prefix = match (fts == "nodes_fts_cjk", filter.workspace_id.is_some()) {
        (true, true) => FILTERED_CJK_WS_SQL,
        (true, false) => FILTERED_CJK_SQL,
        (false, true) => FILTERED_WORD_WS_SQL,
        (false, false) => FILTERED_WORD_SQL,
    };
    let mut q = SqlQuery::new(prefix);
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

pub(crate) fn map_search_hit(
    row: &rusqlite::Row<'_>,
    terms_lower: &[String],
) -> rusqlite::Result<SearchHit> {
    let content: String = row.get(3)?;
    let snippet = build_search_snippet(&content, terms_lower);
    Ok(SearchHit {
        node_id: row.get(0)?,
        thread_id: row.get(1)?,
        thread_title: row.get(5)?,
        workspace_id: row.get(6)?,
        role: crate::query_util::parse_sql_enum(
            2,
            &row.get::<_, String>(2)?,
            NodeRole::try_parse,
            "node_role",
        )?,
        snippet: snippet.text,
        highlight_ranges: snippet.highlight_ranges,
        created_at_ms: row.get(4)?,
    })
}
