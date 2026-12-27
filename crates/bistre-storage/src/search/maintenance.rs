//! FTS5 index synchronization, batched deletion, and stale-index rebuild routines.

use bistre_protocol::{BistreResult, DiagnosticKey};
use rusqlite::{Connection, Transaction, params};

use crate::durability::{exec_batch, map_sqlite_err};

use super::tokenizer::{extract_cjk_tokens, extract_memory_cjk_tokens};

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

pub(crate) fn memory_cjk_index_active(conn: &Connection) -> BistreResult<bool> {
    let active: i64 = conn
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'trigger' AND name = 'memory_entries_ai') AND EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'memory_entries_fts_cjk')",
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

/// Synchronizes `memory_entries_fts_cjk` for an inserted or updated `memory_entries` row.
/// Always clears any stale tokens for `rowid` first and only inserts when extracted CJK tokens
/// are non-empty so Latin-only memories incur zero index bloat.
pub(crate) fn sync_memory_cjk_upsert(
    conn: &Connection,
    rowid: i64,
    key: &str,
    content: &str,
) -> BistreResult<()> {
    if !memory_cjk_index_active(conn)? {
        return Ok(());
    }
    crate::thread_repo::exec_cached(
        conn,
        "DELETE FROM memory_entries_fts_cjk WHERE rowid = ?1",
        [rowid],
    )?;
    let tokens = extract_memory_cjk_tokens(key, content);
    if tokens.is_empty() {
        return Ok(());
    }
    crate::thread_repo::exec_cached(
        conn,
        "INSERT INTO memory_entries_fts_cjk(rowid, content) VALUES (?1, ?2)",
        params![rowid, tokens],
    )
    .map(|_| ())
}

/// Removes a single deleted `memory_entries` row from `memory_entries_fts_cjk`.
pub(crate) fn delete_memory_cjk_row(conn: &Connection, rowid: i64) -> BistreResult<()> {
    if !memory_cjk_index_active(conn)? {
        return Ok(());
    }
    crate::thread_repo::exec_cached(
        conn,
        "DELETE FROM memory_entries_fts_cjk WHERE rowid = ?1",
        [rowid],
    )
    .map(|_| ())
}

/// Removes `memory_entries_fts_cjk` entries for all thread-scoped memories belonging to `thread_id`.
pub(crate) fn delete_memory_cjk_for_thread_in_tx(
    tx: &Transaction<'_>,
    thread_id: &str,
    cjk_active: bool,
) -> BistreResult<()> {
    if !cjk_active || !memory_cjk_index_active(tx)? {
        return Ok(());
    }
    crate::thread_repo::exec_cached(
        tx,
        "DELETE FROM memory_entries_fts_cjk WHERE rowid IN (SELECT rowid FROM memory_entries WHERE scope = 'thread' AND scope_id = ?1)",
        [thread_id],
    )
    .map(|_| ())
}

/// Clears all entries from `memory_entries_fts_cjk` during factory settings reset.
pub(crate) fn clear_memory_cjk_in_tx(tx: &Transaction<'_>) -> BistreResult<()> {
    if !memory_cjk_index_active(tx)? {
        return Ok(());
    }
    crate::thread_repo::exec_cached(tx, "DELETE FROM memory_entries_fts_cjk", []).map(|_| ())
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

fn rebuild_memory_cjk_index_tx(tx: &Transaction<'_>) -> BistreResult<()> {
    exec_batch(
        tx,
        "DROP TABLE IF EXISTS memory_entries_fts_cjk; CREATE VIRTUAL TABLE memory_entries_fts_cjk USING fts5(content, content='', contentless_delete=1, tokenize='ascii', detail=none); INSERT INTO memory_entries_fts_cjk(memory_entries_fts_cjk, rank) VALUES('secure-delete', 1);",
    )?;
    let mut select = tx
        .prepare("SELECT rowid, key, content FROM memory_entries")
        .map_err(map_sqlite_err)?;
    let mut insert = tx
        .prepare("INSERT INTO memory_entries_fts_cjk(rowid, content) VALUES (?1, ?2)")
        .map_err(map_sqlite_err)?;
    let mut rows = select.query([]).map_err(map_sqlite_err)?;
    while let Some(row) = rows.next().map_err(map_sqlite_err)? {
        let rowid: i64 = row.get(0).map_err(map_sqlite_err)?;
        let key: String = row.get(1).map_err(map_sqlite_err)?;
        let content: String = row.get(2).map_err(map_sqlite_err)?;
        let tokens = extract_memory_cjk_tokens(&key, &content);
        if !tokens.is_empty() {
            insert
                .execute(params![rowid, tokens])
                .map_err(map_sqlite_err)?;
        }
    }
    Ok(())
}

/// Rebuilds stale FTS5 indexes (`nodes_fts`, `nodes_fts_cjk`, `memory_entries_fts`,
/// `memory_entries_fts_cjk`) and restores sync triggers inside one `BEGIN IMMEDIATE` transaction.
/// Returns `true` if still stale.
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
        rebuild_memory_cjk_index_tx(&tx)?;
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
