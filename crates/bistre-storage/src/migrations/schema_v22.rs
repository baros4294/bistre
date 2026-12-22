//! Idempotent `v21 -> v22` SQLite schema Expand migration for CJK unigram/bigram search
//! and role/date filter indexes on `nodes`.

use std::collections::HashSet;

use bistre_protocol::BistreResult;
use rusqlite::{Connection, Transaction, params};

use crate::durability::{map_sqlite_err, query_exists};
use crate::search::is_cjk_char;

#[cfg(test)]
pub(crate) const NODES_CREATED_AT_INDEX_NAME: &str = "idx_nodes_created_at";
#[cfg(test)]
pub(crate) const NODES_ROLE_CREATED_AT_INDEX_NAME: &str = "idx_nodes_role_created_at";

const SCHEMA_V22_SQL: &str = "CREATE VIRTUAL TABLE IF NOT EXISTS nodes_fts_cjk USING fts5(content, tokenize='unicode61'); CREATE TRIGGER IF NOT EXISTS nodes_cjk_ad AFTER DELETE ON nodes BEGIN DELETE FROM nodes_fts_cjk WHERE rowid = old.rowid; END; CREATE INDEX IF NOT EXISTS idx_nodes_created_at ON nodes (created_at_ms); CREATE INDEX IF NOT EXISTS idx_nodes_role_created_at ON nodes (role, created_at_ms);";

/// Returns `true` for CJK characters that SQLite's `unicode61` tokenizer treats as token
/// characters (Han, Hiragana, Katakana, Hangul), excluding CJK punctuation and whitespace.
#[inline]
pub(crate) fn is_cjk_indexable_char(ch: char) -> bool {
    is_cjk_char(ch) && ch.is_alphanumeric()
}

/// Extracts deduplicated CJK unigrams and adjacent bigrams from `text`, separated by spaces.
/// Returns an empty string immediately when `text` has no indexable CJK characters.
pub(crate) fn extract_cjk_tokens(text: &str) -> String {
    if !text.chars().any(is_cjk_indexable_char) {
        return String::new();
    }
    let (mut seen, mut out, mut prev) = (HashSet::new(), String::new(), None);
    for ch in text.chars() {
        if !is_cjk_indexable_char(ch) {
            prev = None;
            continue;
        }
        if seen.insert((ch, None)) {
            if !out.is_empty() {
                out.push(' ');
            }
            out.push(ch);
        }
        if let Some(p) = prev
            && seen.insert((p, Some(ch)))
        {
            out.extend([' ', p, ch]);
        }
        prev = Some(ch);
    }
    out
}

/// Builds a quoted FTS5 `nodes_fts_cjk` query and residual exact-substring `LIKE` verification
/// terms for short CJK / mixed queries. Returns `None` when no indexable CJK tokens exist.
pub(crate) fn build_cjk_fts_query(terms: &[String]) -> Option<(String, Vec<&str>)> {
    let (mut tokens, mut verify) = (Vec::new(), Vec::new());
    for term in terms {
        let mut run = Vec::new();
        let before = tokens.len();
        for ch in term.chars().chain(std::iter::once(' ')) {
            if is_cjk_indexable_char(ch) {
                run.push(ch);
                continue;
            }
            if let [single] = run.as_slice() {
                tokens.push(format!("\"{single}\""));
            } else {
                tokens.extend(run.windows(2).filter_map(|p| match p {
                    [a, b] => Some(format!("\"{a}{b}\"")),
                    _ => None,
                }));
            }
            run.clear();
        }
        if tokens.len() == before
            || term.chars().count() > 2
            || !term.chars().all(is_cjk_indexable_char)
        {
            verify.push(term.as_str());
        }
    }
    (!tokens.is_empty()).then(|| (tokens.join(" "), verify))
}

/// Applies the `v21 -> v22` Expand migration inside the caller's `BEGIN IMMEDIATE` transaction.
pub(crate) fn apply_v21_to_v22_tx(tx: &Transaction<'_>) -> BistreResult<()> {
    tx.execute_batch(SCHEMA_V22_SQL).map_err(map_sqlite_err)?;
    rebuild_cjk_index_tx(tx)
}

/// Recreates `nodes_fts_cjk` from canonical `nodes` inside the caller's transaction.
pub(crate) fn rebuild_cjk_index_tx(tx: &Transaction<'_>) -> BistreResult<()> {
    tx.execute_batch(
        "DROP TABLE IF EXISTS nodes_fts_cjk; CREATE VIRTUAL TABLE nodes_fts_cjk USING fts5(content, tokenize='unicode61');",
    )
    .map_err(map_sqlite_err)?;
    let mut select = tx
        .prepare("SELECT rowid, content FROM nodes")
        .map_err(map_sqlite_err)?;
    let mut insert = tx
        .prepare("INSERT INTO nodes_fts_cjk(rowid, content) VALUES (?1, ?2)")
        .map_err(map_sqlite_err)?;
    let mut rows = select.query([]).map_err(map_sqlite_err)?;
    while let Some(row) = rows.next().map_err(map_sqlite_err)? {
        let (rowid, content): (i64, String) = (
            row.get(0).map_err(map_sqlite_err)?,
            row.get(1).map_err(map_sqlite_err)?,
        );
        let tokens = extract_cjk_tokens(&content);
        if !tokens.is_empty() {
            insert
                .execute(params![rowid, tokens])
                .map_err(map_sqlite_err)?;
        }
    }
    Ok(())
}

fn cjk_index_active(conn: &Connection) -> BistreResult<bool> {
    query_exists(
        conn,
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'trigger' AND name = ?1)",
        "nodes_cjk_ad",
    )
}

/// Indexes extracted CJK tokens for a newly inserted `nodes` row when search triggers are active.
pub(crate) fn sync_node_cjk_insert(
    conn: &Connection,
    rowid: i64,
    content: &str,
) -> BistreResult<()> {
    let tokens = extract_cjk_tokens(content);
    if tokens.is_empty() || !cjk_index_active(conn)? {
        return Ok(());
    }
    crate::thread_repo::exec_cached(
        conn,
        "INSERT INTO nodes_fts_cjk(rowid, content) VALUES (?1, ?2)",
        params![rowid, tokens],
    )
    .map(|_| ())
}

/// Replaces extracted CJK tokens for an updated `nodes` row when search triggers are active.
pub(crate) fn sync_node_cjk_update_by_id(
    conn: &Connection,
    thread_id: &str,
    node_id: &str,
    content: &str,
) -> BistreResult<()> {
    if !cjk_index_active(conn)? {
        return Ok(());
    }
    let Some(rowid) = crate::query_opt::<i64, _, _>(
        conn,
        "SELECT rowid FROM nodes WHERE id = ?1 AND thread_id = ?2",
        params![node_id, thread_id],
        |row| row.get(0),
    )?
    else {
        return Ok(());
    };
    crate::thread_repo::exec_cached(conn, "DELETE FROM nodes_fts_cjk WHERE rowid = ?1", [rowid])?;
    let tokens = extract_cjk_tokens(content);
    if !tokens.is_empty() {
        crate::thread_repo::exec_cached(
            conn,
            "INSERT INTO nodes_fts_cjk(rowid, content) VALUES (?1, ?2)",
            params![rowid, tokens],
        )?;
    }
    Ok(())
}
