//! FTS5 index synchronization, batched deletion, and stale-index rebuild routines.

use bistre_protocol::{BistreResult, DiagnosticKey};
use rusqlite::{Connection, Transaction, params};

use crate::durability::{exec_batch, map_sqlite_err};

use super::tokenizer::extract_cjk_tokens;

pub(crate) fn cjk_index_active(conn: &Connection) -> BistreResult<bool> {
    let active: i64 = conn
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'trigger' AND name = 'nodes_ai') AND EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'nodes_fts_cjk')",
            [],
            |r| r.get(0),
        )
        .map_err(map_sqlite_err)?;
    Ok(active != 0)
}

/// Removes all FTS5 word and CJK index entries for `thread_id` in two set-based statements.
pub(crate) fn delete_fts_for_thread_in_tx(
    tx: &Transaction<'_>,
    thread_id: &str,
    fts_active: bool,
    cjk_active: bool,
) -> BistreResult<()> {
    if fts_active {
        crate::thread_repo::exec_cached(
            tx,
            "INSERT INTO nodes_fts(nodes_fts, rowid, content) SELECT 'delete', rowid, content FROM nodes WHERE thread_id = ?1",
            [thread_id],
        )?;
    }
    if cjk_active {
        crate::thread_repo::exec_cached(
            tx,
            "DELETE FROM nodes_fts_cjk WHERE rowid IN (SELECT rowid FROM nodes WHERE thread_id = ?1)",
            [thread_id],
        )?;
    }
    Ok(())
}

/// Removes FTS5 word and CJK index entries for all nodes in the temp table `doomed_nodes`.
pub(crate) fn delete_fts_for_doomed_nodes_in_tx(
    tx: &Transaction<'_>,
    thread_id: &str,
    fts_active: bool,
    cjk_active: bool,
) -> BistreResult<()> {
    if fts_active {
        crate::thread_repo::exec_cached(
            tx,
            "INSERT INTO nodes_fts(nodes_fts, rowid, content) SELECT 'delete', rowid, content FROM nodes WHERE thread_id = ?1 AND id IN (SELECT id FROM doomed_nodes)",
            [thread_id],
        )?;
    }
    if cjk_active {
        crate::thread_repo::exec_cached(
            tx,
            "DELETE FROM nodes_fts_cjk WHERE rowid IN (SELECT rowid FROM nodes WHERE thread_id = ?1 AND id IN (SELECT id FROM doomed_nodes))",
            [thread_id],
        )?;
    }
    Ok(())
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

fn rebuild_cjk_index_tx(tx: &Transaction<'_>) -> BistreResult<()> {
    exec_batch(
        tx,
        "DROP TABLE IF EXISTS nodes_fts_cjk; CREATE VIRTUAL TABLE nodes_fts_cjk USING fts5(content, content='', contentless_delete=1, tokenize='ascii', detail=none); INSERT INTO nodes_fts_cjk(nodes_fts_cjk, rank) VALUES('pgsz', 4096);",
    )?;
    let mut select = tx
        .prepare("SELECT rowid, content FROM nodes")
        .map_err(map_sqlite_err)?;
    let mut insert = tx
        .prepare("INSERT INTO nodes_fts_cjk(rowid, content) VALUES (?1, ?2)")
        .map_err(map_sqlite_err)?;
    let mut rows = select.query([]).map_err(map_sqlite_err)?;
    while let Some(row) = rows.next().map_err(map_sqlite_err)? {
        let rowid: i64 = row.get(0).map_err(map_sqlite_err)?;
        let tokens = extract_cjk_tokens(&row.get::<_, String>(1).map_err(map_sqlite_err)?);
        if !tokens.is_empty() {
            insert
                .execute(params![rowid, tokens])
                .map_err(map_sqlite_err)?;
        }
    }
    Ok(())
}

/// Rebuilds stale FTS5 indexes (`nodes_fts`, `nodes_fts_cjk`, `memory_entries_fts`) and restores
/// sync triggers inside one `BEGIN IMMEDIATE` transaction. Returns `true` if still stale.
pub(crate) fn rebuild_stale_search_index(conn: &mut Connection) -> bool {
    match crate::boot_snapshot::get_kv_meta_on(conn, "search.fts_stale") {
        Ok(Some(f)) if f == "1" => {}
        Ok(_) => return false,
        Err(err) => {
            tracing::error!(error = %err, "search index state unreadable; rebuild skipped");
            return true;
        }
    }
    let res = crate::immediate_tx(conn).and_then(|tx| {
        exec_batch(&tx, crate::schema::DROP_SEARCH_TRIGGERS_SQL)?;
        exec_batch(
            &tx,
            "DROP TABLE IF EXISTS nodes_fts; CREATE VIRTUAL TABLE nodes_fts USING fts5(content, content='nodes', content_rowid='rowid', tokenize='unicode61 tokenchars ''_'''); INSERT INTO nodes_fts(nodes_fts, rank) VALUES('pgsz', 4096); INSERT INTO nodes_fts(nodes_fts) VALUES('rebuild');",
        )?;
        rebuild_cjk_index_tx(&tx)?;
        exec_batch(
            &tx,
            "DROP TABLE IF EXISTS memory_entries_fts; CREATE VIRTUAL TABLE memory_entries_fts USING fts5(key, content, content='memory_entries', content_rowid='rowid', tokenize='unicode61'); INSERT INTO memory_entries_fts(memory_entries_fts, rank) VALUES('secure-delete', 1); INSERT INTO memory_entries_fts(memory_entries_fts) VALUES('rebuild');",
        )?;
        exec_batch(&tx, crate::schema::CREATE_SEARCH_TRIGGERS_SQL)?;
        crate::boot_snapshot::delete_kv_meta_on(&tx, "search.fts_stale")?;
        tx.commit().map_err(map_sqlite_err)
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
