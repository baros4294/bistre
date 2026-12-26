//! Clean-sheet canonical SQLite Schema v1 initialization, seeding, and storage reclaim.

use rusqlite::Transaction;

use super::thread_repo::exec_cached;
use super::{
    BistreError, BistreResult, CURRENT_SCHEMA_VERSION, CheckpointStats, Connection,
    DEFAULT_ASSISTANT_ID, DiagnosticKey, KV_OPENROUTER_SEEDED_KEY, KV_PROVIDERS_SEEDED_KEY, Path,
    ProviderDialect, durability, map_sqlite_err, now_unix_ms, params, query_one,
};

fn map_migration_err(err: BistreError, code: &'static str) -> BistreError {
    match durability::classify_storage_error(&err) {
        durability::StorageErrorKind::StorageDiskFull
        | durability::StorageErrorKind::StorageReadOnly
        | durability::StorageErrorKind::StorageCorrupt => err,
        _ => BistreError::with_detail(DiagnosticKey::StorageMigrationFailed, code),
    }
}

fn apply_batch_tx(tx: &Transaction<'_>, code: &'static str, sql: &str) -> BistreResult<()> {
    tx.execute_batch(sql).map_err(|err| {
        tracing::error!(error = %err, migration = code, "sqlite schema initialization failed");
        map_migration_err(map_sqlite_err(err), code)
    })
}

pub(crate) fn check_schema_version(conn: &Connection) -> BistreResult<Option<u32>> {
    let v: u32 = conn
        .pragma_query_value(None, "user_version", |row| row.get(0))
        .map_err(map_sqlite_err)?;
    if v > CURRENT_SCHEMA_VERSION {
        return Err(durability::storage_downgrade_error(
            v,
            CURRENT_SCHEMA_VERSION,
        ));
    }
    Ok((v < CURRENT_SCHEMA_VERSION).then_some(v))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum MigrationOutcome {
    AlreadyCurrent,
    FreshSeeded,
    MigratedNonEmpty,
}

/// Initializes a fresh (`user_version = 0`) database to canonical Schema v1 in one atomic
/// `BEGIN IMMEDIATE` transaction before committing `user_version = 1`.
pub(crate) fn run_migrations(
    conn: &mut Connection,
    db_path: &Path,
    staged: bool,
) -> BistreResult<MigrationOutcome> {
    if check_schema_version(conn)?.is_none() {
        return Ok(MigrationOutcome::AlreadyCurrent);
    }
    let _mig_lock = (!staged)
        .then(|| crate::backup::acquire_migration_lock(db_path))
        .transpose()?;
    if check_schema_version(conn)?.is_none() {
        return Ok(MigrationOutcome::AlreadyCurrent);
    }

    let tx = durability::immediate_tx(conn)?;
    let tx_v: u32 = tx
        .pragma_query_value(None, "user_version", |row| row.get(0))
        .map_err(map_sqlite_err)?;
    if tx_v >= CURRENT_SCHEMA_VERSION {
        return Ok(MigrationOutcome::AlreadyCurrent);
    }
    crate::fail_point_bail!("migration_between_steps");
    let is_empty_db =
        !query_one::<bool, _, _>(&tx, "SELECT EXISTS(SELECT 1 FROM sqlite_master)", [], |r| {
            r.get(0)
        })?;
    if is_empty_db {
        tx.pragma_update(None, "secure_delete", "OFF")
            .map_err(map_sqlite_err)?;
    }
    apply_batch_tx(&tx, "v0_to_v1", SCHEMA_V1_SQL)?;
    if is_empty_db {
        tx.pragma_update(None, "secure_delete", "ON")
            .map_err(map_sqlite_err)?;
    } else {
        durability::verify_db_integrity(&tx, db_path)?;
    }
    let fresh_seeded = is_empty_db && !staged;
    if fresh_seeded {
        seed_fresh_db_in_tx(&tx)?;
    }
    tx.pragma_update(None, "user_version", CURRENT_SCHEMA_VERSION)
        .map_err(map_sqlite_err)?;
    tx.commit().map_err(map_sqlite_err)?;
    Ok(if fresh_seeded {
        MigrationOutcome::FreshSeeded
    } else {
        MigrationOutcome::MigratedNonEmpty
    })
}

/// Seeds default assistant, starter providers, and FTS5 `secure-delete = 1` in one batched SQL
/// pass inside the initial fresh-database transaction.
fn seed_fresh_db_in_tx(tx: &Transaction<'_>) -> BistreResult<()> {
    const FRESH_SEED_SQL: &str = "\
INSERT INTO providers (id, name, dialect, base_url, default_model, key_hint, is_enabled, is_builtin, use_server_state_cache, icon_slug, custom_icon_path, created_at_ms, updated_at_ms) VALUES \
('openai', 'OpenAI', 'openai', 'https://api.openai.com/v1', '', '', 1, 1, 0, 'openai', '', 1, 1), \
('google_gemini', 'Google Gemini', 'google_gemini', 'https://generativelanguage.googleapis.com/v1beta', '', '', 1, 1, 0, 'google_gemini', '', 2, 2), \
('anthropic', 'Anthropic', 'anthropic', 'https://api.anthropic.com/v1', '', '', 1, 1, 0, 'anthropic', '', 3, 3), \
('openrouter', 'OpenRouter', 'custom_openai', 'https://openrouter.ai/api/v1', '', '', 1, 1, 0, 'openrouter', '', 4, 4); \
INSERT INTO kv_meta (key, value) VALUES ('providers_seeded_v1', '1'), ('providers_seeded_openrouter', '1'); \
INSERT INTO nodes_fts(nodes_fts, rank) VALUES('secure-delete', 1), ('pgsz', 512), ('automerge', 2); \
INSERT INTO nodes_fts_cjk(nodes_fts_cjk, rank) VALUES('secure-delete', 1), ('pgsz', 512), ('automerge', 2); \
INSERT INTO memory_entries_fts(memory_entries_fts, rank) VALUES('secure-delete', 1);";
    let now = now_unix_ms();
    exec_cached(
        tx,
        "INSERT INTO assistants (id, name, role_subtitle, system_prompt, default_mode, badge_code, is_builtin, created_at_ms) VALUES (?1, 'Default', '', '', 'chat', 'DF', 1, ?2)",
        params![DEFAULT_ASSISTANT_ID, now],
    )?;
    tx.execute_batch(FRESH_SEED_SQL).map_err(map_sqlite_err)
}

/// Seeds a single neutral Default assistant strictly when a fresh install has zero assistants.
pub(crate) fn ensure_default_assistant_if_empty(conn: &Connection) -> BistreResult<()> {
    if query_one::<bool, _, _>(conn, "SELECT EXISTS(SELECT 1 FROM assistants)", [], |r| {
        r.get(0)
    })? {
        return Ok(());
    }
    exec_cached(
        conn,
        "INSERT INTO assistants (id, name, role_subtitle, system_prompt, default_mode, badge_code, is_builtin, created_at_ms) VALUES (?1, 'Default', '', '', 'chat', 'DF', 1, ?2)",
        params![DEFAULT_ASSISTANT_ID, now_unix_ms()],
    )
    .map(|_| ())
}

/// Seeds the starter providers strictly once per database. Once seeded, users may freely delete
/// any provider and it is never forced back on restart.
pub(crate) fn seed_builtin_providers_once(conn: &Connection) -> BistreResult<()> {
    let native = [
        ("openai", "OpenAI", ProviderDialect::OpenAi),
        (
            "google_gemini",
            "Google Gemini",
            ProviderDialect::GoogleGemini,
        ),
        ("anthropic", "Anthropic", ProviderDialect::Anthropic),
    ]
    .map(|(id, name, d)| (id, name, d, d.default_base_url(), d.default_icon_slug()));
    let openrouter = [(
        "openrouter",
        "OpenRouter",
        ProviderDialect::CustomOpenAi,
        bistre_protocol::dialect::OPENROUTER_BASE_URL,
        "openrouter",
    )];
    for (key, first_ts, group) in [
        (KV_PROVIDERS_SEEDED_KEY, 1, native.as_slice()),
        (KV_OPENROUTER_SEEDED_KEY, 4, openrouter.as_slice()),
    ] {
        if crate::boot_snapshot::get_kv_meta_on(conn, key)?.is_some() {
            continue;
        }
        for (ts, (id, name, d, url, icon)) in (first_ts..).zip(group) {
            exec_cached(
                conn,
                "INSERT OR IGNORE INTO providers (id, name, dialect, base_url, default_model, key_hint, is_enabled, is_builtin, use_server_state_cache, icon_slug, custom_icon_path, created_at_ms, updated_at_ms) VALUES (?1, ?2, ?3, ?4, '', '', 1, 1, 0, ?5, '', ?6, ?6)",
                params![id, name, d.as_str(), url, icon, ts],
            )?;
        }
        crate::boot_snapshot::set_kv_meta_on(conn, key, "1")?;
    }
    Ok(())
}

/// Runs `PRAGMA optimize` BEFORE `PRAGMA wal_checkpoint(TRUNCATE)` so stats writes
/// are folded into the final checkpoint rather than re-populating `-wal`.
pub(crate) fn run_reclaim_storage(conn: &Connection) -> BistreResult<CheckpointStats> {
    conn.execute_batch("PRAGMA optimize;")
        .map_err(map_sqlite_err)?;
    durability::checkpoint_truncate_checked_with_pool(conn, 8, None)
}

/// Drops all FTS5 sync triggers during corruption fallback.
pub(crate) const DROP_SEARCH_TRIGGERS_SQL: &str = "DROP TRIGGER IF EXISTS nodes_ai; DROP TRIGGER IF EXISTS nodes_ad; DROP TRIGGER IF EXISTS nodes_au; DROP TRIGGER IF EXISTS nodes_cjk_ad; DROP TRIGGER IF EXISTS memory_entries_ai; DROP TRIGGER IF EXISTS memory_entries_ad; DROP TRIGGER IF EXISTS memory_entries_au;";

/// Recreates all FTS5 sync triggers after rebuilding FTS5 indexes.
pub(crate) const CREATE_SEARCH_TRIGGERS_SQL: &str = "CREATE TRIGGER IF NOT EXISTS nodes_ai AFTER INSERT ON nodes BEGIN INSERT INTO nodes_fts(rowid, content) VALUES (new.rowid, new.content); END; CREATE TRIGGER IF NOT EXISTS nodes_ad AFTER DELETE ON nodes BEGIN INSERT INTO nodes_fts(nodes_fts, rowid, content) VALUES('delete', old.rowid, old.content); END; CREATE TRIGGER IF NOT EXISTS nodes_au AFTER UPDATE OF content ON nodes WHEN OLD.content IS NOT NEW.content BEGIN INSERT INTO nodes_fts(nodes_fts, rowid, content) VALUES('delete', old.rowid, old.content); INSERT INTO nodes_fts(rowid, content) VALUES (new.rowid, new.content); END; CREATE TRIGGER IF NOT EXISTS nodes_cjk_ad AFTER DELETE ON nodes BEGIN DELETE FROM nodes_fts_cjk WHERE rowid = old.rowid; END; CREATE TRIGGER IF NOT EXISTS memory_entries_ai AFTER INSERT ON memory_entries BEGIN INSERT INTO memory_entries_fts(rowid, key, content) VALUES (new.rowid, new.key, new.content); END; CREATE TRIGGER IF NOT EXISTS memory_entries_ad AFTER DELETE ON memory_entries BEGIN INSERT INTO memory_entries_fts(memory_entries_fts, rowid, key, content) VALUES('delete', old.rowid, old.key, old.content); END; CREATE TRIGGER IF NOT EXISTS memory_entries_au AFTER UPDATE OF key, content ON memory_entries WHEN OLD.key IS NOT NEW.key OR OLD.content IS NOT NEW.content BEGIN INSERT INTO memory_entries_fts(memory_entries_fts, rowid, key, content) VALUES('delete', old.rowid, old.key, old.content); INSERT INTO memory_entries_fts(rowid, key, content) VALUES (new.rowid, new.key, new.content); END;";

/// Unified, single-table scrubbable Schema v1 DDL.
pub(crate) const SCHEMA_V1_SQL: &str = r#"
CREATE VIRTUAL TABLE IF NOT EXISTS nodes_fts USING fts5(content, content='nodes', content_rowid='rowid', tokenize='unicode61 tokenchars ''_''');
CREATE VIRTUAL TABLE IF NOT EXISTS nodes_fts_cjk USING fts5(content, content='', contentless_delete=1, tokenize='unicode61', detail=none);
CREATE VIRTUAL TABLE IF NOT EXISTS memory_entries_fts USING fts5(key, content, content='memory_entries', content_rowid='rowid', tokenize='unicode61');

CREATE TABLE IF NOT EXISTS threads (
    id TEXT PRIMARY KEY,
    workspace_id TEXT NOT NULL DEFAULT '00000000-0000-7000-8000-000000000001',
    title TEXT NOT NULL,
    mode TEXT NOT NULL,
    topic TEXT NOT NULL DEFAULT 'general',
    assistant_id TEXT NOT NULL DEFAULT 'default_assistant',
    is_pinned INTEGER NOT NULL DEFAULT 0,
    active_head_node_id TEXT,
    provider_id_override TEXT,
    model_id_override TEXT,
    system_prompt_override TEXT,
    temperature_milli INTEGER,
    max_output_tokens INTEGER,
    top_p_milli INTEGER,
    created_at_ms INTEGER NOT NULL,
    updated_at_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_threads_workspace_updated ON threads (workspace_id, updated_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_threads_pinned_updated ON threads (is_pinned DESC, updated_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_threads_ws_pinned_updated ON threads (workspace_id, is_pinned DESC, updated_at_ms DESC);

CREATE TABLE IF NOT EXISTS nodes (
    rowid INTEGER PRIMARY KEY,
    id TEXT NOT NULL,
    thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
    parent_id TEXT,
    kind TEXT NOT NULL DEFAULT 'message',
    role TEXT NOT NULL DEFAULT '',
    content TEXT NOT NULL DEFAULT '',
    provider_meta_json TEXT,
    payload_json TEXT,
    created_at_ms INTEGER NOT NULL,
    UNIQUE (thread_id, id),
    FOREIGN KEY (thread_id, parent_id) REFERENCES nodes(thread_id, id)
);
CREATE INDEX IF NOT EXISTS idx_nodes_thread_parent ON nodes (thread_id, parent_id);
CREATE INDEX IF NOT EXISTS idx_nodes_thread_rowid ON nodes (thread_id, rowid);
CREATE INDEX IF NOT EXISTS idx_nodes_thread_kind ON nodes (thread_id, kind, created_at_ms ASC);
CREATE INDEX IF NOT EXISTS idx_nodes_created_at ON nodes (created_at_ms);
CREATE INDEX IF NOT EXISTS idx_nodes_role_created_at ON nodes (role, created_at_ms);
CREATE INDEX IF NOT EXISTS idx_nodes_attachments_thread_rowid
    ON nodes (thread_id, rowid DESC)
    WHERE instr(provider_meta_json, '"attachments"') > 0;
CREATE INDEX IF NOT EXISTS idx_nodes_grounding_thread_rowid
    ON nodes (thread_id, rowid ASC)
    WHERE (role = 'assistant' AND instr(provider_meta_json, '"grounding"') > 0)
       OR (role = 'tool' AND (instr(provider_meta_json, '"web_fetch"') > 0 OR instr(provider_meta_json, '"web_search"') > 0));

CREATE TABLE IF NOT EXISTS dag_edges (
    thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
    child_id TEXT NOT NULL,
    parent_id TEXT NOT NULL,
    ord INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (thread_id, child_id, ord),
    FOREIGN KEY (thread_id, child_id) REFERENCES nodes(thread_id, id) ON DELETE CASCADE,
    FOREIGN KEY (thread_id, parent_id) REFERENCES nodes(thread_id, id),
    CHECK (child_id != parent_id)
);
CREATE INDEX IF NOT EXISTS idx_dag_edges_parent ON dag_edges (thread_id, parent_id);

CREATE TABLE IF NOT EXISTS dag_refs (
    thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
    ref_name TEXT NOT NULL,
    head_node_id TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL,
    PRIMARY KEY (thread_id, ref_name),
    FOREIGN KEY (thread_id, head_node_id) REFERENCES nodes(thread_id, id)
);

CREATE TABLE IF NOT EXISTS todo_items (
    id TEXT PRIMARY KEY,
    thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
    title TEXT NOT NULL,
    details TEXT NOT NULL DEFAULT '',
    status TEXT NOT NULL DEFAULT 'pending',
    priority INTEGER NOT NULL DEFAULT 0,
    position INTEGER NOT NULL DEFAULT 0,
    created_at_node_id TEXT,
    completed_at_node_id TEXT,
    proof_links_json TEXT NOT NULL DEFAULT '[]',
    created_at_ms INTEGER NOT NULL,
    updated_at_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_todo_items_thread_pos ON todo_items (thread_id, position ASC, created_at_ms ASC);
CREATE INDEX IF NOT EXISTS idx_todo_items_created_anchor ON todo_items (created_at_node_id) WHERE created_at_node_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_todo_items_completed_anchor ON todo_items (completed_at_node_id) WHERE completed_at_node_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS drafts (
    thread_id TEXT PRIMARY KEY REFERENCES threads(id) ON DELETE CASCADE,
    text TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS assistants (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    role_subtitle TEXT NOT NULL,
    system_prompt TEXT NOT NULL,
    default_mode TEXT NOT NULL,
    badge_code TEXT NOT NULL,
    is_builtin INTEGER NOT NULL DEFAULT 0,
    icon_slug TEXT NOT NULL DEFAULT '',
    default_provider_id TEXT NOT NULL DEFAULT '',
    default_model_id TEXT NOT NULL DEFAULT '',
    temperature_milli INTEGER,
    max_output_tokens INTEGER,
    top_p_milli INTEGER,
    created_at_ms INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS providers (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    dialect TEXT NOT NULL,
    base_url TEXT NOT NULL,
    default_model TEXT NOT NULL DEFAULT '',
    key_hint TEXT NOT NULL DEFAULT '',
    is_enabled INTEGER NOT NULL DEFAULT 1,
    is_builtin INTEGER NOT NULL DEFAULT 0,
    use_server_state_cache INTEGER NOT NULL DEFAULT 0,
    icon_slug TEXT NOT NULL DEFAULT '',
    custom_icon_path TEXT NOT NULL DEFAULT '',
    created_at_ms INTEGER NOT NULL,
    updated_at_ms INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS wallet_ledger (
    id TEXT PRIMARY KEY,
    thread_id TEXT,
    job_id TEXT,
    provider_id TEXT NOT NULL,
    model_id TEXT NOT NULL,
    cost_micros INTEGER NOT NULL,
    status TEXT NOT NULL,
    input_tokens INTEGER NOT NULL DEFAULT 0,
    output_tokens INTEGER NOT NULL DEFAULT 0,
    purpose TEXT NOT NULL DEFAULT 'chat',
    created_at_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_wallet_ledger_job ON wallet_ledger (job_id) WHERE job_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_wallet_ledger_reserved ON wallet_ledger (status) WHERE status = 'reserved';
CREATE INDEX IF NOT EXISTS idx_wallet_ledger_thread_cost ON wallet_ledger (thread_id, cost_micros);
CREATE INDEX IF NOT EXISTS idx_wallet_ledger_created_cost ON wallet_ledger (created_at_ms DESC, cost_micros);

CREATE TABLE IF NOT EXISTS ota_state (
    slot TEXT PRIMARY KEY,
    active_version TEXT NOT NULL,
    last_healthy_version TEXT,
    boot_attempts INTEGER NOT NULL DEFAULT 0,
    updated_at_ms INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS kv_meta (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS agent_runs (
    id TEXT PRIMARY KEY,
    thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
    parent_run_id TEXT,
    root_node_id TEXT,
    mode TEXT NOT NULL DEFAULT 'chat',
    status TEXT NOT NULL DEFAULT 'running',
    step_index INTEGER NOT NULL DEFAULT 0,
    max_steps INTEGER NOT NULL DEFAULT 40,
    unattended_policy TEXT NOT NULL DEFAULT 'pause_and_notify',
    worktree_path TEXT,
    retry_after_ms INTEGER,
    last_heartbeat_ms INTEGER NOT NULL,
    partial_text_buffer TEXT NOT NULL DEFAULT '',
    partial_thinking_buffer TEXT NOT NULL DEFAULT '',
    cost_micros INTEGER NOT NULL DEFAULT 0,
    error_key TEXT,
    created_at_ms INTEGER NOT NULL,
    updated_at_ms INTEGER NOT NULL,
    spawn_depth INTEGER NOT NULL DEFAULT 0,
    sub_run_id TEXT,
    worktree_owner TEXT CHECK (worktree_owner IS NULL OR worktree_owner IN ('cron', 'subagent')),
    held_by TEXT CHECK (held_by IS NULL OR held_by IN ('user', 'parent', 'system')),
    stop_reason TEXT,
    base_commit_sha TEXT,
    conflict_diff TEXT,
    profile_name TEXT
);
CREATE INDEX IF NOT EXISTS idx_agent_runs_status_updated ON agent_runs (status, updated_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_agent_runs_thread_updated ON agent_runs (thread_id, updated_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_agent_runs_thread_status ON agent_runs (thread_id, status, created_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_agent_runs_updated ON agent_runs (updated_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_agent_runs_sub_run_id ON agent_runs (sub_run_id) WHERE sub_run_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS agent_run_chunks (
    run_id TEXT NOT NULL REFERENCES agent_runs(id) ON DELETE CASCADE,
    kind TEXT NOT NULL DEFAULT 'text',
    seq INTEGER NOT NULL,
    chunk TEXT NOT NULL,
    created_at_ms INTEGER NOT NULL,
    PRIMARY KEY (run_id, kind, seq)
);

CREATE TABLE IF NOT EXISTS run_steps (
    id TEXT PRIMARY KEY,
    run_id TEXT NOT NULL REFERENCES agent_runs(id) ON DELETE CASCADE,
    step_index INTEGER NOT NULL,
    kind TEXT NOT NULL,
    tool_name TEXT NOT NULL DEFAULT '',
    risk_tier INTEGER NOT NULL DEFAULT 0,
    idempotency_key TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'pending',
    input_json TEXT NOT NULL DEFAULT '{}',
    output_json TEXT NOT NULL DEFAULT '{}',
    result_overflow BLOB,
    duration_ms INTEGER NOT NULL DEFAULT 0,
    created_at_ms INTEGER NOT NULL,
    completed_at_ms INTEGER
);
CREATE INDEX IF NOT EXISTS idx_run_steps_run_idx ON run_steps (run_id, step_index ASC, created_at_ms ASC);

CREATE TABLE IF NOT EXISTS steering_queue (
    id TEXT PRIMARY KEY,
    thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
    run_id TEXT,
    content TEXT NOT NULL,
    attachments_json TEXT NOT NULL DEFAULT '[]',
    status TEXT NOT NULL DEFAULT 'pending',
    lane TEXT NOT NULL DEFAULT 'follow_up',
    created_at_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_steering_queue_thread_status_lane ON steering_queue (thread_id, status, lane, created_at_ms ASC);

CREATE TABLE IF NOT EXISTS workspace_checkpoints (
    id TEXT PRIMARY KEY,
    thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
    run_id TEXT,
    node_id TEXT,
    file_path TEXT NOT NULL,
    before_blake3 TEXT NOT NULL,
    after_blake3 TEXT NOT NULL DEFAULT '',
    pre_image_blob BLOB NOT NULL,
    created_at_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_workspace_checkpoints_thread ON workspace_checkpoints (thread_id, created_at_ms DESC);

CREATE TABLE IF NOT EXISTS attachments (
    id TEXT PRIMARY KEY,
    thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
    node_id TEXT,
    kind TEXT NOT NULL,
    filename TEXT NOT NULL,
    mime_type TEXT NOT NULL,
    byte_len INTEGER NOT NULL,
    sha256 TEXT NOT NULL,
    storage_rel_path TEXT NOT NULL,
    extracted_text TEXT NOT NULL DEFAULT '',
    created_at_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_attachments_thread_node ON attachments (thread_id, node_id, created_at_ms ASC);

CREATE TABLE IF NOT EXISTS memory_entries (
    id TEXT PRIMARY KEY,
    scope TEXT NOT NULL DEFAULT 'global',
    scope_id TEXT NOT NULL DEFAULT '',
    key TEXT NOT NULL,
    content TEXT NOT NULL,
    source_thread_id TEXT,
    pinned INTEGER NOT NULL DEFAULT 0,
    updated_at_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_memory_entries_scope_pinned ON memory_entries (scope, scope_id, pinned DESC, updated_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_memory_entries_pinned_updated ON memory_entries (pinned DESC, updated_at_ms DESC);

CREATE TABLE IF NOT EXISTS cron_jobs (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    workspace_id TEXT NOT NULL,
    assistant_id TEXT NOT NULL,
    schedule_expr TEXT NOT NULL,
    prompt TEXT NOT NULL,
    mode TEXT NOT NULL DEFAULT 'code',
    unattended_policy TEXT NOT NULL DEFAULT 'deny_tier2_and_continue',
    use_worktree INTEGER NOT NULL DEFAULT 1,
    enabled INTEGER NOT NULL DEFAULT 1,
    next_run_ms INTEGER NOT NULL DEFAULT 0,
    last_run_id TEXT,
    last_status TEXT NOT NULL DEFAULT 'idle'
);
CREATE INDEX IF NOT EXISTS idx_cron_jobs_enabled_next ON cron_jobs (enabled, next_run_ms ASC);

CREATE TABLE IF NOT EXISTS engine_events_log (
    cursor INTEGER PRIMARY KEY AUTOINCREMENT,
    thread_id TEXT,
    event_json TEXT NOT NULL,
    created_at_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_engine_events_log_thread ON engine_events_log (thread_id, cursor ASC);

CREATE TABLE IF NOT EXISTS background_tasks (
    id TEXT PRIMARY KEY,
    thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
    run_id TEXT,
    label TEXT NOT NULL DEFAULT '',
    command TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'running',
    is_daemon INTEGER NOT NULL DEFAULT 0,
    exit_code INTEGER,
    output_tail TEXT NOT NULL DEFAULT '',
    output_overflow_path TEXT,
    started_at_ms INTEGER NOT NULL,
    finished_at_ms INTEGER
);
CREATE INDEX IF NOT EXISTS idx_bg_tasks_thread_started ON background_tasks (thread_id, started_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_bg_tasks_status ON background_tasks (status, started_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_bg_tasks_started ON background_tasks (started_at_ms DESC);

CREATE TABLE IF NOT EXISTS pending_remote_deletions (
    id TEXT PRIMARY KEY NOT NULL,
    provider_id TEXT NOT NULL,
    file_id TEXT NOT NULL,
    attempts INTEGER NOT NULL DEFAULT 0,
    next_retry_at_ms INTEGER NOT NULL,
    created_at_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_pending_remote_deletions_due ON pending_remote_deletions (next_retry_at_ms, attempts);
CREATE UNIQUE INDEX IF NOT EXISTS idx_pending_remote_deletions_provider_file ON pending_remote_deletions (provider_id, file_id);

CREATE TABLE IF NOT EXISTS tool_execution_intents (
    run_id TEXT NOT NULL REFERENCES agent_runs(id) ON DELETE CASCADE,
    tool_call_id TEXT NOT NULL,
    idempotency_key TEXT NOT NULL,
    replay_safe INTEGER NOT NULL DEFAULT 0,
    state TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL,
    PRIMARY KEY (run_id, tool_call_id)
);
CREATE INDEX IF NOT EXISTS idx_tool_execution_intents_state ON tool_execution_intents (state, updated_at_ms);

CREATE TABLE IF NOT EXISTS subagent_transcript_nodes (
    rowid INTEGER PRIMARY KEY,
    id TEXT UNIQUE NOT NULL,
    sub_run_id TEXT NOT NULL REFERENCES agent_runs(id) ON DELETE CASCADE,
    thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
    role TEXT NOT NULL,
    content TEXT NOT NULL,
    provider_meta_json TEXT,
    created_at_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_subagent_transcript_run ON subagent_transcript_nodes (sub_run_id, rowid ASC);
CREATE INDEX IF NOT EXISTS idx_subagent_transcript_thread ON subagent_transcript_nodes (thread_id, rowid ASC);

CREATE TABLE IF NOT EXISTS subagent_mailbox (
    id TEXT PRIMARY KEY,
    sub_run_id TEXT NOT NULL REFERENCES agent_runs(id) ON DELETE CASCADE,
    seq INTEGER NOT NULL,
    sender TEXT NOT NULL CHECK (sender IN ('user', 'parent')),
    delivery_mode TEXT NOT NULL CHECK (delivery_mode IN ('next_step', 'interrupt', 'continue')),
    content TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    consumed_at INTEGER,
    consumed_by_step INTEGER,
    UNIQUE (sub_run_id, seq)
);
CREATE INDEX IF NOT EXISTS idx_subagent_mailbox_pending ON subagent_mailbox (sub_run_id, consumed_at, seq ASC);

CREATE TABLE IF NOT EXISTS prompt_templates (
    id TEXT PRIMARY KEY,
    title TEXT NOT NULL,
    body TEXT NOT NULL,
    tags_json TEXT NOT NULL DEFAULT '[]',
    scope TEXT NOT NULL CHECK(scope IN ('user', 'system')),
    is_builtin INTEGER NOT NULL DEFAULT 0,
    is_hidden INTEGER NOT NULL DEFAULT 0,
    usage_count INTEGER NOT NULL DEFAULT 0,
    created_at_ms INTEGER NOT NULL,
    updated_at_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_prompt_templates_scope_updated ON prompt_templates (scope, is_hidden, updated_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_prompt_templates_usage ON prompt_templates (scope, usage_count DESC, updated_at_ms DESC);

CREATE TRIGGER IF NOT EXISTS nodes_ai AFTER INSERT ON nodes BEGIN INSERT INTO nodes_fts(rowid, content) VALUES (new.rowid, new.content); END;
CREATE TRIGGER IF NOT EXISTS nodes_ad AFTER DELETE ON nodes BEGIN INSERT INTO nodes_fts(nodes_fts, rowid, content) VALUES('delete', old.rowid, old.content); END;
CREATE TRIGGER IF NOT EXISTS nodes_au AFTER UPDATE OF content ON nodes WHEN OLD.content IS NOT NEW.content BEGIN INSERT INTO nodes_fts(nodes_fts, rowid, content) VALUES('delete', old.rowid, old.content); INSERT INTO nodes_fts(rowid, content) VALUES (new.rowid, new.content); END;
CREATE TRIGGER IF NOT EXISTS nodes_cjk_ad AFTER DELETE ON nodes BEGIN DELETE FROM nodes_fts_cjk WHERE rowid = old.rowid; END;
CREATE TRIGGER IF NOT EXISTS memory_entries_ai AFTER INSERT ON memory_entries BEGIN INSERT INTO memory_entries_fts(rowid, key, content) VALUES (new.rowid, new.key, new.content); END;
CREATE TRIGGER IF NOT EXISTS memory_entries_ad AFTER DELETE ON memory_entries BEGIN INSERT INTO memory_entries_fts(memory_entries_fts, rowid, key, content) VALUES('delete', old.rowid, old.key, old.content); END;
CREATE TRIGGER IF NOT EXISTS memory_entries_au AFTER UPDATE OF key, content ON memory_entries WHEN OLD.key IS NOT NEW.key OR OLD.content IS NOT NEW.content BEGIN INSERT INTO memory_entries_fts(memory_entries_fts, rowid, key, content) VALUES('delete', old.rowid, old.key, old.content); INSERT INTO memory_entries_fts(rowid, key, content) VALUES (new.rowid, new.key, new.content); END;
"#;
