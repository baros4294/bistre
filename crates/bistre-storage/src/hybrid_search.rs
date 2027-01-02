//! Unified DAG-native hybrid search across canonical `nodes` (`dag_edges`, `dag_refs`) and
//! persistent `memory_entries` with full CJK support and strict SQL workspace isolation.

use std::collections::HashSet;
use std::sync::atomic::Ordering;

use bistre_protocol::{
    BistreResult, DagBranchRelation, HybridCandidate, HybridSearchHit, HybridSourceKind,
    MemoryScopeKind, ToolOutcomeSignal, build_search_snippet, classify_tool_outcome,
    normalize_fts5_bm25, rank_hybrid_candidates, scan_lexical_relevance,
};
use rusqlite::{Connection, params};

use crate::durability::map_sqlite_err;
use crate::node_lookup::{SnapshotConn, with_deferred_snapshot};
use crate::scoped_search::{
    MemoryAccessScope, MemoryFtsIndex, MemoryScopeFilter, ScopedHistoryQuery,
    build_memory_fts_query,
};
use crate::search::{build_cjk_fts_query, is_cjk_char, prepare_query};
use crate::{MAX_BRANCH_DEPTH, StorageHandle, now_unix_ms};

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

#[derive(Default)]
struct ActiveThreadContext {
    active_ancestors: HashSet<String>,
    masked_tool_ids: HashSet<String>,
    context_pin_id: Option<String>,
}

pub(crate) const HYBRID_TARGETED_LINEAR_ANCESTRY_SQL: &str = "\
WITH RECURSIVE resolved_head(id) AS ( \
  SELECT COALESCE( \
    ?2, \
    (SELECT active_head_node_id FROM threads WHERE id = ?1), \
    (SELECT head_node_id FROM dag_refs WHERE thread_id = ?1 \
     ORDER BY CASE WHEN ref_name = 'main' THEN 0 ELSE 1 END, updated_at_ms DESC LIMIT 1) \
  ) \
), \
active_branch(id, parent_id, depth) AS ( \
  SELECT id, parent_id, 0 FROM nodes \
  WHERE thread_id = ?1 AND id = (SELECT id FROM resolved_head) \
  UNION ALL \
  SELECT n.id, n.parent_id, b.depth + 1 \
  FROM active_branch b \
  CROSS JOIN nodes n ON n.thread_id = ?1 AND n.id = b.parent_id \
  WHERE b.parent_id IS NOT NULL AND b.depth < ?3 \
) \
SELECT 0 AS tag, id, NULL AS val FROM active_branch \
UNION ALL \
SELECT 1 AS tag, key, value FROM kv_meta WHERE key IN (?4, ?5)";

pub(crate) const HYBRID_TARGETED_ANCESTRY_SQL: &str = "\
WITH RECURSIVE resolved_head(id) AS ( \
  SELECT COALESCE( \
    ?2, \
    (SELECT active_head_node_id FROM threads WHERE id = ?1), \
    (SELECT head_node_id FROM dag_refs WHERE thread_id = ?1 \
     ORDER BY CASE WHEN ref_name = 'main' THEN 0 ELSE 1 END, updated_at_ms DESC LIMIT 1) \
  ) \
), \
active_branch(id) AS ( \
  SELECT n.id FROM nodes n \
  WHERE n.thread_id = ?1 AND n.id = (SELECT id FROM resolved_head) \
  UNION \
  SELECT CASE WHEN leg.k = 0 THEN e.parent_id ELSE n.parent_id END \
  FROM active_branch b \
  CROSS JOIN nodes n ON n.thread_id = ?1 AND n.id = b.id \
  CROSS JOIN (SELECT 0 AS k UNION ALL SELECT 1 AS k) leg \
  LEFT JOIN dag_edges e \
    ON leg.k = 0 AND e.thread_id = ?1 AND e.child_id = b.id \
       AND (e.ord = 0 OR (e.ord = 1 AND n.kind = 'branch_fold')) \
  WHERE (leg.k = 0 AND e.parent_id IS NOT NULL) \
     OR (leg.k = 1 AND n.parent_id IS NOT NULL \
         AND NOT EXISTS (SELECT 1 FROM dag_edges e0 WHERE e0.thread_id = ?1 AND e0.child_id = b.id AND e0.ord = 0)) \
  LIMIT ?3 \
) \
SELECT 0 AS tag, id, NULL AS val FROM active_branch \
UNION ALL \
SELECT 1 AS tag, key, value FROM kv_meta WHERE key IN (?4, ?5)";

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
        let candidate_lim = lim.saturating_mul(4).clamp(40, 400);
        let is_ascii = trimmed.is_ascii();
        let query_lower = if is_ascii {
            trimmed.to_ascii_lowercase()
        } else {
            trimmed.to_lowercase()
        };
        let terms_lower: Vec<String> = terms
            .iter()
            .map(|t| {
                if t.is_ascii() {
                    t.to_ascii_lowercase()
                } else {
                    t.to_lowercase()
                }
            })
            .collect();
        let is_cjk = if is_ascii {
            false
        } else {
            trimmed.chars().any(is_cjk_char)
        };

        let candidates = with_deferred_snapshot(self, "hybrid_search", |snap| {
            let (workspace_id, thread_head, has_branch_folds) =
                resolve_search_workspace(&snap, req)?;
            let node_rows = if req.include_nodes {
                let scope = ScopedHistoryQuery {
                    thread_id: req.thread_id,
                    allow_cross_thread: req.allow_cross_thread,
                    workspace_id: workspace_id.as_deref(),
                };
                self.fetch_hybrid_nodes(&snap, (&trimmed, &terms, is_cjk), &scope, candidate_lim)?
            } else {
                Vec::new()
            };
            let mem_rows = if req.include_memories {
                let access = MemoryAccessScope::new(req.thread_id, workspace_id.as_deref());
                self.fetch_hybrid_memories(
                    &snap,
                    (&trimmed, &terms, is_cjk),
                    req.memory_scope,
                    &access,
                    candidate_lim,
                )?
            } else {
                Vec::new()
            };

            let has_active_thread_hits = node_rows.iter().any(|r| r.thread_id == req.thread_id);
            let ctx = if has_active_thread_hits {
                let head_hint = req
                    .active_head_override
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .or(thread_head.as_deref());
                let use_fold_cte = match has_branch_folds {
                    Some(v) => v,
                    None => crate::durability::query_exists(
                        &snap,
                        "SELECT EXISTS(SELECT 1 FROM nodes WHERE thread_id = ?1 AND kind = 'branch_fold')",
                        req.thread_id,
                    )?,
                };
                resolve_active_thread_context(snap, req.thread_id, head_hint, use_fold_cte)?
            } else {
                ActiveThreadContext::default()
            };

            let mut out = Vec::with_capacity(node_rows.len() + mem_rows.len());
            for row in node_rows {
                out.push(build_node_candidate(
                    row,
                    req.thread_id,
                    &ctx,
                    &query_lower,
                    &terms_lower,
                ));
            }
            let ws_fallback = workspace_id.as_deref().unwrap_or_default();
            for row in mem_rows {
                out.push(build_memory_candidate(
                    row,
                    ws_fallback,
                    &query_lower,
                    &terms_lower,
                ));
            }
            Ok(out)
        })?;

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
        self.run_fts_or_fallback(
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
        self.run_fts_or_fallback(
            trimmed,
            terms.len(),
            |fq| run(MemoryFtsIndex::Word, fq, &[]),
            scan,
        )
    }
}

fn resolve_search_workspace(
    conn: &Connection,
    req: &HybridSearchQuery<'_>,
) -> BistreResult<(Option<String>, Option<String>, Option<bool>)> {
    if let Some(ws) = req.workspace_id.map(str::trim).filter(|s| !s.is_empty()) {
        return Ok((Some(ws.to_owned()), None, None));
    }
    let thread_row: Option<(String, Option<String>, i64)> = crate::query_opt(
        conn,
        "SELECT workspace_id, active_head_node_id, EXISTS(SELECT 1 FROM nodes WHERE thread_id = ?1 AND kind = 'branch_fold') FROM threads WHERE id = ?1",
        [req.thread_id],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
    )?;
    Ok(match thread_row {
        Some((ws, head, has_folds)) => (Some(ws), head, Some(has_folds != 0)),
        None => (None, None, Some(false)),
    })
}

fn resolve_active_thread_context(
    snap: SnapshotConn<'_>,
    thread_id: &str,
    head_hint: Option<&str>,
    has_branch_folds: bool,
) -> BistreResult<ActiveThreadContext> {
    let masked_key = format!("thread_masked_tools:{thread_id}");
    let context_pin_key = format!("thread_context_start:{thread_id}");
    let mut ctx = ActiveThreadContext::default();
    let sql = if has_branch_folds {
        HYBRID_TARGETED_ANCESTRY_SQL
    } else {
        HYBRID_TARGETED_LINEAR_ANCESTRY_SQL
    };
    #[cfg(test)]
    crate::query_util::record_sql_for_test(sql);
    let mut stmt = snap.prepare_cached(sql).map_err(map_sqlite_err)?;
    let mut rows = stmt
        .query(params![
            thread_id,
            head_hint,
            MAX_BRANCH_DEPTH,
            &masked_key,
            &context_pin_key,
        ])
        .map_err(map_sqlite_err)?;
    while let Some(row) = rows.next().map_err(map_sqlite_err)? {
        let tag: i64 = row.get(0).map_err(map_sqlite_err)?;
        if tag == 0 {
            ctx.active_ancestors
                .insert(row.get::<_, String>(1).map_err(map_sqlite_err)?);
        } else if tag == 1 {
            let key = row
                .get_ref(1)
                .and_then(|v| v.as_str().map_err(rusqlite::Error::from))
                .map_err(map_sqlite_err)?;
            let val: String = row.get(2).map_err(map_sqlite_err)?;
            if key == masked_key {
                match serde_json::from_str::<Vec<String>>(&val) {
                    Ok(ids) => ctx.masked_tool_ids.extend(ids),
                    Err(err) => {
                        tracing::warn!(thread_id, error = %err, "malformed thread_masked_tools metadata");
                    }
                }
            } else if key == context_pin_key {
                ctx.context_pin_id = Some(val);
            }
        }
    }
    Ok(ctx)
}

fn build_node_candidate(
    row: RawNodeCandidate,
    active_thread_id: &str,
    ctx: &ActiveThreadContext,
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
        row.payload_json.as_deref(),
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
