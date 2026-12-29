//! Unified DAG-native hybrid search across canonical `nodes` (`dag_edges`, `dag_refs`) and
//! persistent `memory_entries` with full CJK support and strict SQL workspace isolation.

use std::collections::HashSet;
use std::sync::atomic::Ordering;

use bistre_protocol::{
    BistreResult, DagBranchRelation, HybridCandidate, HybridSearchHit, HybridSourceKind,
    MemoryScopeKind, ToolOutcomeSignal, build_search_snippet, classify_tool_outcome,
    normalize_fts5_bm25, rank_hybrid_candidates, scan_lexical_relevance,
};
use rusqlite::Connection;

use crate::scoped_search::{
    MemoryAccessScope, MemoryFtsIndex, MemoryScopeFilter, ScopedHistoryQuery,
    build_memory_fts_query,
};
use crate::search::{build_cjk_fts_query, is_cjk_char, prepare_query};
use crate::{StorageHandle, now_unix_ms};

#[path = "hybrid_search_sql.rs"]
mod sql;

use sql::{
    NodeFtsIndex, RawMemoryCandidate, RawNodeCandidate, map_raw_memory_candidate,
    query_hybrid_nodes_fts, scan_hybrid_memories, scan_hybrid_nodes,
};

/// Unified hybrid search request over canonical DAG history and persistent `memory_entries`.
#[derive(Debug, Clone)]
pub struct HybridSearchQuery<'a> {
    pub query: &'a str,
    pub thread_id: &'a str,
    pub workspace_id: Option<&'a str>,
    pub allow_cross_thread: bool,
    pub include_nodes: bool,
    pub include_memories: bool,
    pub memory_scope: Option<MemoryScopeKind>,
    pub active_head_override: Option<&'a str>,
    pub reference_time_ms: Option<i64>,
    pub limit: u32,
}

impl<'a> HybridSearchQuery<'a> {
    #[must_use]
    pub const fn new(query: &'a str, thread_id: &'a str) -> Self {
        Self {
            query,
            thread_id,
            workspace_id: None,
            allow_cross_thread: false,
            include_nodes: true,
            include_memories: true,
            memory_scope: None,
            active_head_override: None,
            reference_time_ms: None,
            limit: 20,
        }
    }
}

struct ThreadAncestryContext {
    workspace_id: Option<String>,
    active_ancestors: HashSet<String>,
    masked_tool_ids: HashSet<String>,
    context_pin_id: Option<String>,
}

impl StorageHandle {
    /// Executes a unified, deterministic DAG-native hybrid search across `nodes` and
    /// `memory_entries`, combining FTS5 BM25 (including CJK), canonical DAG branch ancestry,
    /// explicit tool outcomes, pinned status, and recency decay.
    pub fn hybrid_search(&self, req: &HybridSearchQuery<'_>) -> BistreResult<Vec<HybridSearchHit>> {
        if !req.include_nodes && !req.include_memories {
            return Ok(Vec::new());
        }
        let Some((trimmed, terms, lim)) = prepare_query(req.query, req.limit, 200) else {
            return Ok(Vec::new());
        };
        let conn = self.open_reader()?;
        let ctx = resolve_thread_ancestry(&conn, req)?;
        let candidate_lim = lim.saturating_mul(4).clamp(40, 400);
        let query_lower = trimmed.to_lowercase();
        let terms_lower: Vec<String> = terms.iter().map(|t| t.to_lowercase()).collect();
        let is_cjk = trimmed.chars().any(is_cjk_char);
        let mut candidates = Vec::new();

        if req.include_nodes {
            let scope = ScopedHistoryQuery {
                thread_id: req.thread_id,
                allow_cross_thread: req.allow_cross_thread,
                workspace_id: ctx.workspace_id.as_deref(),
            };
            let rows =
                self.fetch_hybrid_nodes(&conn, (&trimmed, &terms, is_cjk), &scope, candidate_lim)?;
            for row in rows {
                candidates.push(build_node_candidate(
                    row,
                    req.thread_id,
                    &ctx,
                    &query_lower,
                    &terms_lower,
                ));
            }
        }

        if req.include_memories {
            let access = MemoryAccessScope::new(req.thread_id, ctx.workspace_id.as_deref());
            let rows = self.fetch_hybrid_memories(
                &conn,
                (&trimmed, &terms, is_cjk),
                req.memory_scope,
                &access,
                candidate_lim,
            )?;
            let ws_fallback = ctx.workspace_id.as_deref().unwrap_or_default();
            for row in rows {
                candidates.push(build_memory_candidate(
                    row,
                    ws_fallback,
                    &query_lower,
                    &terms_lower,
                ));
            }
        }

        let ref_time_ms = req.reference_time_ms.unwrap_or_else(now_unix_ms);
        let limit_usize = usize::try_from(lim).unwrap_or(20);
        Ok(rank_hybrid_candidates(candidates, ref_time_ms, limit_usize))
    }

    fn fetch_hybrid_nodes(
        &self,
        conn: &Connection,
        (trimmed, terms, is_cjk): (&str, &[String], bool),
        scope: &ScopedHistoryQuery<'_>,
        limit: i64,
    ) -> BistreResult<Vec<RawNodeCandidate>> {
        let scan = || scan_hybrid_nodes(conn, terms, scope, limit);
        if self.shared.fts_stale.load(Ordering::Acquire) {
            return scan();
        }
        if is_cjk {
            let res = match build_cjk_fts_query(terms) {
                Some((fq, verify)) => {
                    query_hybrid_nodes_fts(conn, NodeFtsIndex::Cjk, &fq, &verify, scope, limit)
                }
                None => scan(),
            };
            return self.or_scan_on_fts_corrupt(res, scan);
        }
        self.run_fts_and_or_fallback(
            trimmed,
            terms.len(),
            |fq| query_hybrid_nodes_fts(conn, NodeFtsIndex::Word, fq, &[], scope, limit),
            scan,
        )
    }

    fn fetch_hybrid_memories(
        &self,
        conn: &Connection,
        (trimmed, terms, is_cjk): (&str, &[String], bool),
        scope_opt: Option<MemoryScopeKind>,
        access: &MemoryAccessScope<'_>,
        limit: i64,
    ) -> BistreResult<Vec<RawMemoryCandidate>> {
        let scan = || scan_hybrid_memories(conn, terms, scope_opt, access, limit);
        if self.shared.fts_stale.load(Ordering::Acquire) {
            return scan();
        }
        let filter = MemoryScopeFilter::Scoped(scope_opt, access);
        let run = |idx, fq: &str, verify: &[&str]| {
            build_memory_fts_query(idx, fq, verify, filter, limit, true)
                .query(conn, |r| map_raw_memory_candidate(r, true))
        };
        if is_cjk {
            let res = match build_cjk_fts_query(terms) {
                Some((fq, verify)) => run(MemoryFtsIndex::Cjk, &fq, &verify),
                None => scan(),
            };
            return self.or_scan_on_fts_corrupt(res, scan);
        }
        self.run_fts_and_or_fallback(
            trimmed,
            terms.len(),
            |fq| run(MemoryFtsIndex::Word, fq, &[]),
            scan,
        )
    }
}

fn resolve_thread_ancestry(
    conn: &Connection,
    req: &HybridSearchQuery<'_>,
) -> BistreResult<ThreadAncestryContext> {
    let thread_row: Option<(String, Option<String>)> = crate::query_opt(
        conn,
        "SELECT workspace_id, active_head_node_id FROM threads WHERE id = ?1",
        [req.thread_id],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    let explicit_ws = req
        .workspace_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    let (workspace_id, thread_head) = match thread_row {
        Some((ws, head)) => (explicit_ws.or(Some(ws)), head),
        None => (explicit_ws, None),
    };
    let head = req
        .active_head_override
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .or(thread_head)
        .or_else(|| resolve_dag_ref_head(conn, req.thread_id));
    let mut active_ancestors = HashSet::new();
    if let Some(ref head_id) = head {
        match crate::thread_queries::walk_unfolded_branch_on(conn, req.thread_id, head_id) {
            Ok(unfolded) => {
                for item in unfolded {
                    active_ancestors.insert(item.id);
                }
            }
            Err(err) => {
                tracing::warn!(
                    thread_id = req.thread_id,
                    head_id,
                    error = %err,
                    "branch ancestry walk failed during hybrid search"
                );
            }
        }
    }
    let masked_tool_ids = load_masked_tool_ids(conn, req.thread_id)?;
    let context_pin_id = crate::boot_snapshot::get_kv_meta_on(
        conn,
        &format!("thread_context_start:{}", req.thread_id),
    )?;
    Ok(ThreadAncestryContext {
        workspace_id,
        active_ancestors,
        masked_tool_ids,
        context_pin_id,
    })
}

fn resolve_dag_ref_head(conn: &Connection, thread_id: &str) -> Option<String> {
    let sql = "SELECT head_node_id FROM dag_refs WHERE thread_id = ?1 ORDER BY CASE WHEN ref_name = 'main' THEN 0 ELSE 1 END, updated_at_ms DESC LIMIT 1";
    match crate::query_opt(conn, sql, [thread_id], |r| r.get::<_, String>(0)) {
        Ok(head) => head,
        Err(err) => {
            tracing::warn!(thread_id, error = %err, "dag_refs head lookup failed during hybrid search");
            None
        }
    }
}

fn load_masked_tool_ids(conn: &Connection, thread_id: &str) -> BistreResult<HashSet<String>> {
    let key = format!("thread_masked_tools:{thread_id}");
    let Some(raw) = crate::boot_snapshot::get_kv_meta_on(conn, &key)? else {
        return Ok(HashSet::new());
    };
    match serde_json::from_str::<Vec<String>>(&raw) {
        Ok(ids) => Ok(ids.into_iter().collect()),
        Err(err) => {
            tracing::warn!(thread_id, error = %err, "malformed thread_masked_tools metadata");
            Ok(HashSet::new())
        }
    }
}

fn build_node_candidate(
    row: RawNodeCandidate,
    active_thread_id: &str,
    ctx: &ThreadAncestryContext,
    query_lower: &str,
    terms_lower: &[String],
) -> HybridCandidate {
    let branch_relation = if row.thread_id == active_thread_id {
        if ctx.active_ancestors.contains(&row.id) {
            DagBranchRelation::ActiveBranchAncestor
        } else {
            DagBranchRelation::SiblingBranch
        }
    } else {
        DagBranchRelation::SameWorkspaceThread
    };
    let tool_outcome = classify_tool_outcome(
        row.role,
        row.provider_meta_json.as_deref(),
        Some(row.payload_json.as_str()),
        &row.content,
        ctx.masked_tool_ids.contains(&row.id),
    );
    let is_pinned = row.thread_is_pinned
        || ctx
            .context_pin_id
            .as_deref()
            .is_some_and(|p| p == row.id.as_str());
    let bm25_lexical = match row.bm25_raw {
        Some(raw) => normalize_fts5_bm25(raw),
        None => scan_lexical_relevance(&row.content, query_lower, terms_lower),
    };
    let snippet = build_search_snippet(&row.content, terms_lower).text;
    HybridCandidate {
        id: row.id,
        source_kind: HybridSourceKind::DagNode,
        thread_id: row.thread_id,
        thread_title: row.thread_title,
        workspace_id: row.workspace_id,
        role: Some(row.role),
        memory_scope: None,
        memory_key: None,
        snippet,
        created_at_ms: row.created_at_ms,
        is_pinned,
        branch_relation,
        tool_outcome,
        bm25_lexical,
    }
}

fn build_memory_candidate(
    row: RawMemoryCandidate,
    ws_fallback: &str,
    query_lower: &str,
    terms_lower: &[String],
) -> HybridCandidate {
    let scope_kind = row.scope;
    let bm25_lexical = row.bm25_raw.map_or_else(
        || {
            let combined = format!("{} {}", row.key, row.content);
            scan_lexical_relevance(&combined, query_lower, terms_lower)
        },
        normalize_fts5_bm25,
    );
    let snippet = build_search_snippet(&row.content, terms_lower).text;
    HybridCandidate {
        id: row.id,
        source_kind: HybridSourceKind::MemoryEntry,
        thread_id: row.source_thread_id.unwrap_or_default(),
        thread_title: String::new(),
        workspace_id: ws_fallback.to_owned(),
        role: None,
        memory_scope: Some(scope_kind),
        memory_key: Some(row.key),
        snippet,
        created_at_ms: row.updated_at_ms,
        is_pinned: row.pinned,
        branch_relation: DagBranchRelation::MemoryScoped(scope_kind),
        tool_outcome: ToolOutcomeSignal::NotTool,
        bm25_lexical,
    }
}
