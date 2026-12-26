//! Full-text search over messages: the ranked word index (`nodes_fts`), the CJK unigram/bigram
//! index (`nodes_fts_cjk`), and the bounded `LIKE` scan fallback.

use std::collections::HashSet;
use std::sync::atomic::Ordering;

use rusqlite::{Connection, Transaction, params, params_from_iter, types::Value};

use bistre_protocol::{
    BistreResult, DiagnosticKey, NodeRole, SearchHit, SearchNodesFilter, build_search_snippet,
};

use crate::StorageHandle;
use crate::durability::{exec_batch, map_sqlite_err};

macro_rules! search_sql {
    ($fts:literal) => {
        concat!(
            "SELECT n.id, n.thread_id, n.role, n.content, n.created_at_ms, COALESCE(t.title, ''), COALESCE(t.workspace_id, '') ",
            "FROM (SELECT ", $fts, ".rowid AS hit_rowid FROM ", $fts, " WHERE ", $fts, " MATCH ?1 ORDER BY ", $fts,
            ".rank LIMIT ?2) h CROSS JOIN nodes n ON n.rowid = h.hit_rowid LEFT JOIN threads t ON t.id = n.thread_id"
        )
    };
    ($fts:literal, thread) => {
        concat!(
            "SELECT n.id, n.thread_id, n.role, n.content, n.created_at_ms, COALESCE(t.title, ''), COALESCE(t.workspace_id, '') ",
            "FROM (SELECT ", $fts, ".rowid AS hit_rowid FROM ", $fts, " CROSS JOIN nodes nf ON nf.rowid = ", $fts,
            ".rowid WHERE ", $fts, " MATCH ?1 AND nf.thread_id = ?2 ORDER BY ", $fts,
            ".rank LIMIT ?3) h CROSS JOIN nodes n ON n.rowid = h.hit_rowid LEFT JOIN threads t ON t.id = n.thread_id"
        )
    };
}

pub(crate) const SEARCH_IN_THREAD_SQL: &str = search_sql!("nodes_fts", thread);
pub(crate) const SEARCH_ALL_SQL: &str = search_sql!("nodes_fts");
pub(crate) const SEARCH_CJK_IN_THREAD_SQL: &str = search_sql!("nodes_fts_cjk", thread);
pub(crate) const SEARCH_CJK_ALL_SQL: &str = search_sql!("nodes_fts_cjk");

#[derive(Clone, Copy)]
enum FtsIndex {
    Word,
    Cjk,
}

pub(crate) const NODE_HIT_SELECT: &str = "SELECT n.id, n.thread_id, n.role, n.content, n.created_at_ms, COALESCE(t.title, ''), COALESCE(t.workspace_id, '') ";
const MAX_SEARCH_TERMS: usize = 16;

pub fn prepare_query(query: &str, limit: u32, max: u32) -> Option<(String, Vec<String>, i64)> {
    let trimmed = strip_nul_bytes(query).trim().to_owned();
    let terms = split_mixed_terms(&trimmed);
    (!terms.is_empty()).then(|| (trimmed, terms, i64::from(limit.clamp(1, max))))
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
        if self.fts_stale.load(Ordering::Acquire) {
            return scan();
        }

        let needle = terms.first().map_or_else(String::new, |t| t.to_lowercase());
        if !trimmed.chars().any(is_cjk_char) {
            let sq = sanitize_fts_query(&trimmed);
            if !sq.is_empty() {
                let ctx = (thread_id, filter, &[][..]);
                match run_fts_query(conn, FtsIndex::Word, &sq, ctx, capped_limit, &needle) {
                    Ok(words) if !words.is_empty() => return Ok(words),
                    Ok(_) => {}
                    Err(e) => return self.or_scan_on_fts_corrupt(Err(e), scan),
                }
            }
        }
        self.or_scan_on_fts_corrupt(
            search_nodes_cjk_or_scan(conn, &terms, thread_id, filter, capped_limit, &needle),
            scan,
        )
    }

    /// Marks the FTS indexes stale in memory and persists `search.fts_stale = '1'` once.
    pub(crate) fn mark_fts_stale(&self) {
        if self.fts_stale.swap(true, Ordering::AcqRel) {
            return;
        }
        if let Err(err) = self.set_kv_meta("search.fts_stale".to_owned(), "1".to_owned()) {
            tracing::error!(
                key = err.key.as_key(),
                "search index corrupt: failed to persist search.fts_stale flag"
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

pub(crate) fn is_cjk_char(ch: char) -> bool {
    matches!(
        ch,
        '\u{1100}'..='\u{11FF}' | '\u{3000}'..='\u{30FF}' | '\u{3130}'..='\u{318F}'
            | '\u{3400}'..='\u{4DBF}' | '\u{4E00}'..='\u{9FFF}' | '\u{AC00}'..='\u{D7AF}'
            | '\u{F900}'..='\u{FAFF}' | '\u{FF65}'..='\u{FF9F}' | '\u{20000}'..='\u{2FA1F}'
    )
}

#[inline]
pub(crate) fn is_cjk_indexable_char(ch: char) -> bool {
    matches!(
        ch,
        '\u{3041}'..='\u{3096}'
            | '\u{30A1}'..='\u{30FA}'
            | '\u{3400}'..='\u{4DBF}'
            | '\u{4E00}'..='\u{9FFF}'
            | '\u{AC00}'..='\u{D7AF}'
            | '\u{F900}'..='\u{FAFF}'
            | '\u{20000}'..='\u{2FA1F}'
    ) || (is_cjk_char(ch) && ch.is_alphanumeric())
}

/// Extracts deduplicated CJK unigrams and adjacent bigrams from `text`, separated by spaces.
pub(crate) fn extract_cjk_tokens(text: &str) -> String {
    let Some(first_non_ascii) = text.bytes().position(|b| b >= 0x80) else {
        return String::new();
    };
    let Some(tail) = text.get(first_non_ascii..) else {
        return String::new();
    };
    let mut small_seen = [0_u64; 64];
    let mut small_len = 0_usize;
    let mut large_seen: Option<HashSet<u64>> = None;
    let mut out = String::new();
    let mut prev: Option<char> = None;
    let mut mark_seen = |key: u64| -> bool {
        if let Some(ref mut set) = large_seen {
            return set.insert(key);
        }
        if small_seen
            .get(..small_len)
            .is_some_and(|slice| slice.contains(&key))
        {
            return false;
        }
        if let Some(slot) = small_seen.get_mut(small_len) {
            *slot = key;
            small_len += 1;
            true
        } else {
            let mut set: HashSet<u64> = HashSet::with_capacity(128);
            set.extend(small_seen);
            let inserted = set.insert(key);
            large_seen = Some(set);
            inserted
        }
    };
    for ch in tail.chars() {
        if ch.is_ascii() || !is_cjk_indexable_char(ch) {
            prev = None;
            continue;
        }
        let uni_key = u64::from(u32::from(ch)) << 32;
        if mark_seen(uni_key) {
            if !out.is_empty() {
                out.push(' ');
            }
            out.push(ch);
        }
        if let Some(p) = prev {
            let bi_key = (u64::from(u32::from(p)) << 32) | u64::from(u32::from(ch));
            if mark_seen(bi_key) {
                out.extend([' ', p, ch]);
            }
        }
        prev = Some(ch);
    }
    out
}

/// Builds a quoted FTS5 `nodes_fts_cjk` query and residual exact-substring `LIKE` verification
/// terms for CJK / mixed queries. Returns `None` when no indexable CJK tokens exist.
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

/// Removes FTS5 word and CJK index entries for a single node `(thread_id, node_id)`.
pub(crate) fn delete_fts_for_single_node_in_tx(
    tx: &Transaction<'_>,
    thread_id: &str,
    node_id: &str,
    fts_active: bool,
    cjk_active: bool,
) -> BistreResult<()> {
    if fts_active {
        crate::thread_repo::exec_cached(
            tx,
            "INSERT INTO nodes_fts(nodes_fts, rowid, content) SELECT 'delete', rowid, content FROM nodes WHERE thread_id = ?1 AND id = ?2",
            params![thread_id, node_id],
        )?;
    }
    if cjk_active {
        crate::thread_repo::exec_cached(
            tx,
            "DELETE FROM nodes_fts_cjk WHERE rowid IN (SELECT rowid FROM nodes WHERE thread_id = ?1 AND id = ?2)",
            params![thread_id, node_id],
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

/// Splits queries on whitespace and Latin/CJK script boundaries (`"API設計"` -> `["API", "設計"]`).
pub(crate) fn split_mixed_terms(raw: &str) -> Vec<String> {
    let mut terms = Vec::new();
    for word in raw.split_whitespace() {
        let (mut cur, mut cur_cjk) = (String::new(), None);
        for ch in word.chars() {
            let cjk = is_cjk_char(ch);
            if cur_cjk.is_some_and(|p| p != cjk) && !cur.is_empty() {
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
        }
        if terms.len() >= MAX_SEARCH_TERMS {
            break;
        }
    }
    terms
}

fn search_nodes_cjk_or_scan(
    conn: &Connection,
    terms: &[String],
    thread_id: Option<&str>,
    filter: &SearchNodesFilter,
    limit: i64,
    needle: &str,
) -> BistreResult<Vec<SearchHit>> {
    if let Some((q, verify)) = build_cjk_fts_query(terms) {
        return run_fts_query(
            conn,
            FtsIndex::Cjk,
            &q,
            (thread_id, filter, &verify),
            limit,
            needle,
        );
    }
    search_nodes_by_scan(conn, terms, thread_id, filter, limit)
}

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

fn run_fts_query(
    conn: &Connection,
    index: FtsIndex,
    fts_query: &str,
    (thread_id, filter, short_terms): (Option<&str>, &SearchNodesFilter, &[&str]),
    limit: i64,
    needle_lower: &str,
) -> BistreResult<Vec<SearchHit>> {
    let (fts, in_thread_sql, all_sql) = match index {
        FtsIndex::Cjk => (
            "nodes_fts_cjk",
            SEARCH_CJK_IN_THREAD_SQL,
            SEARCH_CJK_ALL_SQL,
        ),
        FtsIndex::Word => ("nodes_fts", SEARCH_IN_THREAD_SQL, SEARCH_ALL_SQL),
    };
    let mapper = |row: &rusqlite::Row<'_>| map_search_hit(row, needle_lower, true);
    if short_terms.is_empty() && filter.is_empty() {
        return match thread_id {
            Some(tid) => {
                crate::query_all(conn, in_thread_sql, params![fts_query, tid, limit], mapper)
            }
            None => crate::query_all(conn, all_sql, params![fts_query, limit], mapper),
        };
    }
    let jt = filter
        .workspace_id
        .as_ref()
        .map_or("", |_| " CROSS JOIN threads tf ON tf.id = nf.thread_id");
    let mut q = SqlQuery::new(format!(
        "{NODE_HIT_SELECT}FROM (SELECT {fts}.rowid AS hit_rowid FROM {fts} \
         CROSS JOIN nodes nf ON nf.rowid = {fts}.rowid{jt} WHERE {fts} MATCH ?1"
    ));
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

fn append_node_filters(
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

pub fn escape_like_pattern(term: &str) -> String {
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

pub fn strip_nul_bytes(raw: &str) -> std::borrow::Cow<'_, str> {
    if raw.contains('\0') {
        raw.replace('\0', " ").into()
    } else {
        raw.into()
    }
}

fn join_fts_tokens(raw: &str, sep: &str) -> String {
    let cleaned = strip_nul_bytes(raw);
    let mut out = Vec::new();
    for word in cleaned.split_whitespace() {
        let mut parts = word
            .split(|c: char| !c.is_alphanumeric() && c != '_')
            .filter(|t| !t.is_empty())
            .peekable();
        while let Some(part) = parts.next() {
            if parts.peek().is_none() {
                out.push(format!("\"{part}\"*"));
            } else {
                out.push(format!("\"{part}\""));
            }
            if out.len() >= MAX_SEARCH_TERMS {
                return out.join(sep);
            }
        }
    }
    out.join(sep)
}

/// Quotes user terms safely for FTS5 MATCH so punctuation/operators never cause SQL errors.
pub fn sanitize_fts_query(raw: &str) -> String {
    join_fts_tokens(raw, " ")
}

/// Quotes user terms as a ranked BM25 `OR` FTS5 query for fallback recall.
pub fn sanitize_fts_or_query(raw: &str) -> String {
    join_fts_tokens(raw, " OR ")
}

pub(crate) fn build_scan_query(
    terms: &[String],
    thread_id: Option<&str>,
    filter: &SearchNodesFilter,
    limit: i64,
) -> SqlQuery {
    let mut q = SqlQuery::new(format!(
        "{NODE_HIT_SELECT}FROM nodes n LEFT JOIN threads t ON t.id = n.thread_id WHERE 1=1"
    ));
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
    let needle = terms.first().map_or_else(String::new, |t| t.to_lowercase());
    q.query(conn, |r| map_search_hit(r, &needle, false))
}

pub(crate) fn map_search_hit(
    row: &rusqlite::Row<'_>,
    needle_lower: &str,
    bracket_match: bool,
) -> rusqlite::Result<SearchHit> {
    let content: String = row.get(3)?;
    Ok(SearchHit {
        node_id: row.get(0)?,
        thread_id: row.get(1)?,
        thread_title: row.get(5)?,
        workspace_id: row.get(6)?,
        role: NodeRole::parse(&row.get::<_, String>(2)?),
        snippet: build_search_snippet(&content, needle_lower, bracket_match),
        created_at_ms: row.get(4)?,
    })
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
