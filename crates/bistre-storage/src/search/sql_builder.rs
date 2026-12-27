//! Parameterized SQL query builder and bounded `LIKE` fallback scan for node and memory search.

use bistre_protocol::{BistreResult, SearchHit, SearchNodesFilter};
use rusqlite::{Connection, params_from_iter, types::Value};

use super::tokenizer::escape_like_pattern;
use super::{map_search_hit, node_hit_select_sql};

const SCAN_NODES_PREFIX_SQL: &str =
    node_hit_select_sql!("FROM nodes n LEFT JOIN threads t ON t.id = n.thread_id WHERE 1=1");

pub(crate) struct SqlQuery {
    pub sql: String,
    pub bind: Vec<Value>,
}

impl SqlQuery {
    pub(crate) fn new(sql: impl Into<String>) -> Self {
        Self {
            sql: sql.into(),
            bind: Vec::new(),
        }
    }

    pub(crate) fn bind(&mut self, pre: &str, val: Value, post: &str) {
        self.bind.push(val);
        self.sql.push_str(pre);
        self.sql.push_str(&self.bind.len().to_string());
        self.sql.push_str(post);
    }

    pub(crate) fn opt(&mut self, pre: &str, val: Option<Value>) {
        if let Some(v) = val {
            self.bind(pre, v, "");
        }
    }

    pub(crate) fn col(&mut self, tbl: &str, cond: &str, val: Option<Value>) {
        if let Some(v) = val {
            self.bind(&format!(" AND {tbl}.{cond} ?"), v, "");
        }
    }

    pub(crate) fn int(&mut self, pre: &str, val: i64) {
        self.bind(pre, Value::Integer(val), "");
    }

    pub(crate) fn query<T>(
        self,
        conn: &Connection,
        f: impl FnMut(&rusqlite::Row<'_>) -> rusqlite::Result<T>,
    ) -> BistreResult<Vec<T>> {
        crate::query_all(conn, &self.sql, params_from_iter(self.bind), f)
    }
}

pub(crate) fn append_like_terms<'a>(
    q: &mut SqlQuery,
    alias: &str,
    terms: impl IntoIterator<Item = &'a str>,
) {
    let pre = format!(" AND {alias}.content LIKE ?");
    for term in terms {
        q.bind(&pre, Value::Text(escape_like_pattern(term)), " ESCAPE '\\'");
    }
}

pub(crate) fn append_memory_like_terms<'a>(
    q: &mut SqlQuery,
    prefix: &str,
    terms: impl IntoIterator<Item = &'a str>,
) {
    let key_pre = format!(" AND ({prefix}key LIKE ?");
    let content_pre = format!(" OR {prefix}content LIKE ?");
    for term in terms {
        let pat = escape_like_pattern(term);
        q.bind(&key_pre, Value::Text(pat.clone()), " ESCAPE '\\'");
        q.bind(&content_pre, Value::Text(pat), " ESCAPE '\\')");
    }
}

pub(crate) fn append_node_filters(
    q: &mut SqlQuery,
    (n, t): (&str, &str),
    tid: Option<&str>,
    f: &SearchNodesFilter,
) {
    q.col(n, "thread_id =", tid.map(|s| Value::Text(s.into())));
    q.col(t, "workspace_id =", f.workspace_id.clone().map(Value::Text));
    q.col(n, "role =", f.role.map(|r| Value::Text(r.as_str().into())));
    q.col(n, "created_at_ms >=", f.created_after_ms.map(Value::from));
    q.col(n, "created_at_ms <=", f.created_before_ms.map(Value::from));
}

pub(crate) fn build_scan_query(
    terms: &[String],
    thread_id: Option<&str>,
    filter: &SearchNodesFilter,
    limit: i64,
) -> SqlQuery {
    let mut q = SqlQuery::new(SCAN_NODES_PREFIX_SQL);
    append_like_terms(&mut q, "n", terms.iter().map(String::as_str));
    append_node_filters(&mut q, ("n", "t"), thread_id, filter);
    let order = if thread_id.is_none()
        && (filter.role.is_some()
            || filter.created_after_ms.is_some()
            || filter.created_before_ms.is_some())
    {
        " ORDER BY n.created_at_ms DESC LIMIT ?"
    } else {
        " ORDER BY n.rowid DESC LIMIT ?"
    };
    q.int(order, limit);
    q
}

/// Multi-term bounded `LIKE` scan (`%` and `_` escaped) used when FTS is stale or terms are
/// substring/non-indexed.
pub(crate) fn search_nodes_by_scan(
    conn: &Connection,
    terms: &[String],
    thread_id: Option<&str>,
    filter: &SearchNodesFilter,
    limit: i64,
) -> BistreResult<Vec<SearchHit>> {
    let q = build_scan_query(terms, thread_id, filter, limit);
    let terms_lower: Vec<String> = terms.iter().map(|t| t.to_lowercase()).collect();
    q.query(conn, |r| map_search_hit(r, &terms_lower))
}
