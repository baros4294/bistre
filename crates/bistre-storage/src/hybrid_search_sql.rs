//! SQL query builders and row mappers for DAG-native hybrid search candidates.

use bistre_protocol::{BistreResult, MemoryScopeKind, NodeRole};
use rusqlite::{Connection, types::Value};

use crate::query_util::parse_sql_enum;
use crate::scoped_search::{
    MemoryAccessScope, ScopedHistoryQuery, append_memory_access, append_scope_predicates,
};
use crate::search::{SqlQuery, append_like_terms, append_memory_like_terms};

#[derive(Debug, Clone, Copy)]
pub(super) enum NodeFtsIndex {
    Word,
    Cjk,
}

pub(super) struct RawNodeCandidate {
    pub(super) id: String,
    pub(super) thread_id: String,
    pub(super) role: NodeRole,
    pub(super) content: String,
    pub(super) provider_meta_json: Option<String>,
    pub(super) payload_json: Option<String>,
    pub(super) created_at_ms: i64,
    pub(super) thread_title: String,
    pub(super) workspace_id: String,
    pub(super) thread_is_pinned: bool,
    pub(super) bm25_raw: Option<f64>,
}

pub(super) struct RawMemoryCandidate {
    pub(super) id: String,
    pub(super) scope: MemoryScopeKind,
    pub(super) key: String,
    pub(super) content: String,
    pub(super) source_thread_id: Option<String>,
    pub(super) pinned: bool,
    pub(super) updated_at_ms: i64,
    pub(super) bm25_raw: Option<f64>,
}

macro_rules! hybrid_node_select_sql {
    ($suffix:literal) => {
        concat!(
            "SELECT n.id, n.thread_id, n.role, n.content, n.provider_meta_json, CASE WHEN n.role = 'tool' THEN n.payload_json ELSE NULL END, n.created_at_ms, COALESCE(t.title, ''), COALESCE(t.workspace_id, ''), t.is_pinned",
            $suffix
        )
    };
}

fn map_raw_node_candidate(
    r: &rusqlite::Row<'_>,
    has_bm25: bool,
) -> rusqlite::Result<RawNodeCandidate> {
    let role_raw = r.get_ref(2)?.as_str().map_err(|err| {
        rusqlite::Error::FromSqlConversionFailure(2, rusqlite::types::Type::Text, Box::new(err))
    })?;
    Ok(RawNodeCandidate {
        id: r.get(0)?,
        thread_id: r.get(1)?,
        role: parse_sql_enum(2, role_raw, NodeRole::try_parse, "node_role")?,
        content: r.get(3)?,
        provider_meta_json: r.get(4)?,
        payload_json: r.get(5)?,
        created_at_ms: r.get(6)?,
        thread_title: r.get(7)?,
        workspace_id: r.get(8)?,
        thread_is_pinned: r.get::<_, i64>(9)? != 0,
        bm25_raw: if has_bm25 { Some(r.get(10)?) } else { None },
    })
}

pub(super) fn query_hybrid_nodes_fts(
    conn: &Connection,
    index: NodeFtsIndex,
    fts_query: &str,
    verify_terms: &[&str],
    scope: &ScopedHistoryQuery<'_>,
    limit: i64,
) -> BistreResult<Vec<RawNodeCandidate>> {
    let (prefix, order_clause) = match index {
        NodeFtsIndex::Cjk => (
            hybrid_node_select_sql!(
                ", h.hit_rank FROM (SELECT nodes_fts_cjk.rowid AS hit_rowid, nodes_fts_cjk.rank AS hit_rank FROM nodes_fts_cjk CROSS JOIN nodes nf ON nf.rowid = nodes_fts_cjk.rowid CROSS JOIN threads t ON t.id = nf.thread_id WHERE nodes_fts_cjk MATCH ?1"
            ),
            " ORDER BY nodes_fts_cjk.rank LIMIT ?",
        ),
        NodeFtsIndex::Word => (
            hybrid_node_select_sql!(
                ", h.hit_rank FROM (SELECT nodes_fts.rowid AS hit_rowid, nodes_fts.rank AS hit_rank FROM nodes_fts CROSS JOIN nodes nf ON nf.rowid = nodes_fts.rowid CROSS JOIN threads t ON t.id = nf.thread_id WHERE nodes_fts MATCH ?1"
            ),
            " ORDER BY nodes_fts.rank LIMIT ?",
        ),
    };
    let mut q = SqlQuery::new(prefix);
    q.bind.push(Value::Text(fts_query.to_owned()));
    append_scope_predicates(&mut q, "nf", scope);
    append_like_terms(&mut q, "nf", verify_terms.iter().copied());
    q.bind(
        order_clause,
        Value::Integer(limit),
        ") h CROSS JOIN nodes n ON n.rowid = h.hit_rowid LEFT JOIN threads t ON t.id = n.thread_id",
    );
    q.query(conn, |r| map_raw_node_candidate(r, true))
}

pub(super) fn scan_hybrid_nodes(
    conn: &Connection,
    terms: &[String],
    scope: &ScopedHistoryQuery<'_>,
    limit: i64,
) -> BistreResult<Vec<RawNodeCandidate>> {
    let mut q = SqlQuery::new(hybrid_node_select_sql!(
        " FROM nodes n CROSS JOIN threads t ON t.id = n.thread_id WHERE 1=1"
    ));
    append_like_terms(&mut q, "n", terms.iter().map(String::as_str));
    append_scope_predicates(&mut q, "n", scope);
    q.int(" ORDER BY n.rowid DESC LIMIT ?", limit);
    q.query(conn, |r| map_raw_node_candidate(r, false))
}

pub(super) fn map_raw_memory_candidate(
    r: &rusqlite::Row<'_>,
    has_bm25: bool,
) -> rusqlite::Result<RawMemoryCandidate> {
    Ok(RawMemoryCandidate {
        id: r.get(0)?,
        scope: parse_sql_enum(
            1,
            &r.get::<_, String>(1)?,
            MemoryScopeKind::try_parse,
            "memory_scope",
        )?,
        key: r.get(2)?,
        content: r.get(3)?,
        source_thread_id: r.get(4)?,
        pinned: r.get::<_, i64>(5)? != 0,
        updated_at_ms: r.get(6)?,
        bm25_raw: if has_bm25 { Some(r.get(7)?) } else { None },
    })
}

pub(super) fn scan_hybrid_memories(
    conn: &Connection,
    terms: &[String],
    scope_opt: Option<MemoryScopeKind>,
    access: &MemoryAccessScope<'_>,
    limit: i64,
) -> BistreResult<Vec<RawMemoryCandidate>> {
    let mut q = SqlQuery::new(
        "SELECT id, scope, key, content, source_thread_id, pinned, updated_at_ms FROM memory_entries WHERE 1=1",
    );
    append_memory_access(&mut q, "", scope_opt, access);
    append_memory_like_terms(&mut q, "", terms.iter().map(String::as_str));
    q.int(" ORDER BY pinned DESC, updated_at_ms DESC LIMIT ?", limit);
    q.query(conn, |r| map_raw_memory_candidate(r, false))
}
