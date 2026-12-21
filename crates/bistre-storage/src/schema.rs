//! Connection configuration, Expand-Contract migrations, seeding, and schema DDL.

use super::{
    BistreError, BistreResult, CURRENT_SCHEMA_VERSION, CheckpointStats, Connection,
    DEFAULT_ASSISTANT_ID, DEFAULT_WORKSPACE_ID, DEFAULT_WORKSPACE_NAME, DiagnosticKey,
    KV_OPENROUTER_SEEDED_KEY, KV_PROVIDERS_SEEDED_KEY, OptionalExtension, Path, ProviderDialect,
    durability, harness, map_sqlite_err, now_unix_ms, params,
};

/// Runs one migration step inside `BEGIN IMMEDIATE`, re-checking `user_version`, verifying DB
/// integrity BEFORE bumping `user_version` and committing (`D3-01`, `D3-02`).
pub(crate) fn run_tx_migration(
    conn: &mut Connection,
    db_path: &Path,
    target: u32,
    code: &'static str,
    apply: impl FnOnce(&rusqlite::Transaction<'_>) -> BistreResult<()>,
) -> BistreResult<()> {
    let tx = conn
        .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
        .map_err(map_sqlite_err)?;
    let current: u32 = tx
        .pragma_query_value(None, "user_version", |row| row.get(0))
        .map_err(map_sqlite_err)?;
    if current >= target {
        return Ok(());
    }
    apply(&tx).map_err(|err| match durability::classify_storage_error(&err) {
        durability::StorageErrorKind::StorageDiskFull
        | durability::StorageErrorKind::StorageReadOnly
        | durability::StorageErrorKind::StorageCorrupt => err,
        _ => BistreError::with_detail(DiagnosticKey::StorageMigrationFailed, code),
    })?;
    // Verify integrity BEFORE persisting the bumped `user_version` (`D3-02`).
    durability::verify_db_integrity(&tx, db_path)?;
    tx.pragma_update(None, "user_version", target)
        .map_err(map_sqlite_err)?;
    tx.commit().map_err(map_sqlite_err)
}

fn apply_batch_step(
    conn: &mut Connection,
    db_path: &Path,
    target: u32,
    code: &'static str,
    sql: &str,
) -> BistreResult<()> {
    run_tx_migration(conn, db_path, target, code, |tx| {
        tx.execute_batch(sql).map_err(|err| {
            tracing::error!(error = %err, migration = code, "sqlite migration failed");
            map_sqlite_err(err)
        })
    })
}

/// Runs Expand-Contract migrations from the current `PRAGMA user_version` up to
/// [`CURRENT_SCHEMA_VERSION`]. Returns `Ok(true)` if any migration ran, `Ok(false)` if already current.
pub(crate) fn run_migrations(conn: &mut Connection, db_path: &Path) -> BistreResult<bool> {
    let initial_v: u32 = conn
        .pragma_query_value(None, "user_version", |row| row.get(0))
        .map_err(map_sqlite_err)?;
    if initial_v > CURRENT_SCHEMA_VERSION {
        return Err(durability::storage_downgrade_error(
            initial_v,
            CURRENT_SCHEMA_VERSION,
        ));
    }
    if initial_v == CURRENT_SCHEMA_VERSION {
        return Ok(false);
    }

    // Serialize pre-migration backup + migration steps via an advisory lock file (`D3-01`).
    let _mig_lock = crate::backup::acquire_migration_lock(db_path)?;
    let v: u32 = conn
        .pragma_query_value(None, "user_version", |row| row.get(0))
        .map_err(map_sqlite_err)?;
    if v > CURRENT_SCHEMA_VERSION {
        return Err(durability::storage_downgrade_error(
            v,
            CURRENT_SCHEMA_VERSION,
        ));
    }
    if v == CURRENT_SCHEMA_VERSION {
        return Ok(false);
    }

    // Create pre-migration snapshot strictly OUTSIDE any SQLite transaction (`D3-01`).
    crate::backup::backup_before_migration_unlocked(conn, db_path, v)?;

    apply_migrations_v1_to_v8(conn, db_path, v)?;
    apply_migrations_v9_to_current(conn, db_path, v)?;

    // Bound pre-migration backup retention after verified migration (`D3-04`, `A-121`).
    crate::backup::prune_pre_migration_backups(db_path, 1);
    Ok(true)
}

fn apply_migrations_v1_to_v8(conn: &mut Connection, db_path: &Path, v: u32) -> BistreResult<()> {
    if v < 1 {
        apply_batch_step(conn, db_path, 1, "v0_to_v1", SCHEMA_V1_SQL)?;
    }
    if v < 2 {
        run_tx_migration(conn, db_path, 2, "v1_to_v2", apply_v2_expand_tx)?;
    }
    if v < 3 {
        apply_batch_step(conn, db_path, 3, "v2_to_v3", SCHEMA_V3_EXPAND_SQL)?;
    }
    if v < 4 {
        run_tx_migration(conn, db_path, 4, "v3_to_v4", apply_v4_cleanup_tx)?;
    }
    if v < 5 {
        run_tx_migration(conn, db_path, 5, "v4_to_v5", apply_v5_expand_tx)?;
    }
    if v < 6 {
        apply_batch_step(conn, db_path, 6, "v5_to_v6", harness::SCHEMA_V6_EXPAND_SQL)?;
    }
    // v6 -> v7 (Story Studio) was retired in v19; fresh and v6 DBs advance directly to v8.
    if v < 8 {
        run_tx_migration(conn, db_path, 8, "v7_to_v8", apply_v8_expand_tx)?;
    }
    Ok(())
}

fn apply_migrations_v9_to_current(
    conn: &mut Connection,
    db_path: &Path,
    v: u32,
) -> BistreResult<()> {
    if v < 9 {
        apply_batch_step(conn, db_path, 9, "v8_to_v9", SCHEMA_V9_PERF_INDEXES_SQL)?;
    }
    if v < 10 {
        apply_batch_step(
            conn,
            db_path,
            10,
            "v9_to_v10",
            SCHEMA_V10_PRIVACY_AND_PARENT_SQL,
        )?;
    }
    if v < 11 {
        apply_batch_step(conn, db_path, 11, "v10_to_v11", SCHEMA_V11_TRIGRAM_SQL)?;
    }
    if v < 12 {
        run_tx_migration(conn, db_path, 12, "v11_to_v12", apply_v12_project_tx)?;
    }
    if v < 13 {
        run_tx_migration(conn, db_path, 13, "v12_to_v13", apply_v13_wallet_repair_tx)?;
    }
    if v < 14 {
        apply_batch_step(
            conn,
            db_path,
            14,
            "v13_to_v14",
            crate::bg_tasks::SCHEMA_V14_BG_TASKS_SQL,
        )?;
    }
    if v < 15 {
        apply_batch_step(
            conn,
            db_path,
            15,
            "v14_to_v15",
            crate::wal_maintenance::SCHEMA_V15_AGENT_RUN_CHUNKS_SQL,
        )?;
    }
    crate::schema_v16::apply_if_needed(conn, db_path, v)?;
    crate::schema_v17::apply_if_needed(conn, db_path, v)?;
    crate::schema_v18::apply_if_needed(conn, db_path, v)?;
    crate::schema_v19::apply_if_needed(conn, db_path)
}

fn apply_v2_expand_tx(tx: &rusqlite::Transaction<'_>) -> BistreResult<()> {
    add_column_if_missing(
        tx,
        "threads",
        "is_pinned",
        "ALTER TABLE threads ADD COLUMN is_pinned INTEGER NOT NULL DEFAULT 0",
    )?;
    add_column_if_missing(
        tx,
        "threads",
        "topic",
        "ALTER TABLE threads ADD COLUMN topic TEXT NOT NULL DEFAULT 'general'",
    )?;
    add_column_if_missing(
        tx,
        "threads",
        "assistant_id",
        "ALTER TABLE threads ADD COLUMN assistant_id TEXT NOT NULL DEFAULT 'bistre_archivist'",
    )?;
    tx.execute_batch(SCHEMA_V2_EXPAND_SQL).map_err(|err| {
        tracing::error!(error = %err, "sqlite migration v1_to_v2 failed");
        map_sqlite_err(err)
    })
}

/// FK-safe, PK-collision-safe v3->v4 assistant consolidation (`D3-03`): ensures
/// `default_assistant` exists first, reparents all child tables before deleting legacy builtins.
fn apply_v4_cleanup_tx(tx: &rusqlite::Transaction<'_>) -> BistreResult<()> {
    let legacy_exists: bool = tx
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM assistants WHERE is_builtin = 1
                AND id IN ('bistre_archivist', 'bistre_craftsman', 'bistre_scribe', 'bistre_linguist'))",
            [],
            |r| r.get(0),
        )
        .map_err(map_sqlite_err)?;
    if legacy_exists {
        let now = now_unix_ms();
        tx.execute(
            "INSERT OR IGNORE INTO assistants
                 (id, name, role_subtitle, system_prompt, default_mode, badge_code, is_builtin, created_at_ms)
             VALUES (?1, 'Default', '', '', 'chat', 'DF', 1,
                 COALESCE((SELECT created_at_ms FROM assistants WHERE id = 'bistre_archivist' LIMIT 1), ?2))",
            params![DEFAULT_ASSISTANT_ID, now],
        )
        .map_err(map_sqlite_err)?;
    }
    tx.execute(
        "UPDATE threads SET assistant_id = ?1
         WHERE assistant_id IN ('bistre_archivist', 'bistre_craftsman', 'bistre_scribe', 'bistre_linguist')",
        [DEFAULT_ASSISTANT_ID],
    )
    .map_err(map_sqlite_err)?;
    let has_cron_jobs: bool = tx
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'cron_jobs')",
            [],
            |r| r.get(0),
        )
        .map_err(map_sqlite_err)?;
    if has_cron_jobs {
        tx.execute(
            "UPDATE cron_jobs SET assistant_id = ?1
             WHERE assistant_id IN ('bistre_archivist', 'bistre_craftsman', 'bistre_scribe', 'bistre_linguist')",
            [DEFAULT_ASSISTANT_ID],
        )
        .map_err(map_sqlite_err)?;
    }
    tx.execute(
        "DELETE FROM assistants
         WHERE is_builtin = 1
           AND id IN ('bistre_archivist', 'bistre_craftsman', 'bistre_scribe', 'bistre_linguist')",
        [],
    )
    .map_err(map_sqlite_err)?;
    tx.execute(
        "UPDATE threads SET title = 'New chat'
         WHERE title = 'First Folio'
           AND NOT EXISTS (SELECT 1 FROM nodes WHERE nodes.thread_id = threads.id)",
        [],
    )
    .map_err(map_sqlite_err)?;
    Ok(())
}

/// Idempotent v7->v8 migration (`D3-03`): checks `pragma_table_info('run_steps')` before `ALTER TABLE`.
fn apply_v8_expand_tx(tx: &rusqlite::Transaction<'_>) -> BistreResult<()> {
    tx.execute(
        "CREATE INDEX IF NOT EXISTS idx_threads_pinned_recent
         ON threads (updated_at_ms DESC) WHERE is_pinned = 1",
        [],
    )
    .map_err(map_sqlite_err)?;
    add_column_if_missing(
        tx,
        "run_steps",
        "result_overflow",
        "ALTER TABLE run_steps ADD COLUMN result_overflow BLOB",
    )
}

pub(crate) fn add_column_if_missing(
    conn: &Connection,
    table: &str,
    column: &str,
    alter_sql: &str,
) -> BistreResult<()> {
    if !table_has_column(conn, table, column)? {
        conn.execute(alter_sql, []).map_err(map_sqlite_err)?;
    }
    Ok(())
}

fn apply_v5_expand_tx(tx: &rusqlite::Transaction<'_>) -> BistreResult<()> {
    let alters: [(&str, &str, &str); 17] = [
        (
            "providers",
            "icon_slug",
            "ALTER TABLE providers ADD COLUMN icon_slug TEXT NOT NULL DEFAULT ''",
        ),
        (
            "providers",
            "custom_icon_path",
            "ALTER TABLE providers ADD COLUMN custom_icon_path TEXT NOT NULL DEFAULT ''",
        ),
        (
            "assistants",
            "icon_slug",
            "ALTER TABLE assistants ADD COLUMN icon_slug TEXT NOT NULL DEFAULT ''",
        ),
        (
            "assistants",
            "default_provider_id",
            "ALTER TABLE assistants ADD COLUMN default_provider_id TEXT NOT NULL DEFAULT ''",
        ),
        (
            "assistants",
            "default_model_id",
            "ALTER TABLE assistants ADD COLUMN default_model_id TEXT NOT NULL DEFAULT ''",
        ),
        (
            "assistants",
            "temperature_milli",
            "ALTER TABLE assistants ADD COLUMN temperature_milli INTEGER",
        ),
        (
            "assistants",
            "max_output_tokens",
            "ALTER TABLE assistants ADD COLUMN max_output_tokens INTEGER",
        ),
        (
            "assistants",
            "top_p_milli",
            "ALTER TABLE assistants ADD COLUMN top_p_milli INTEGER",
        ),
        (
            "threads",
            "provider_id_override",
            "ALTER TABLE threads ADD COLUMN provider_id_override TEXT",
        ),
        (
            "threads",
            "model_id_override",
            "ALTER TABLE threads ADD COLUMN model_id_override TEXT",
        ),
        (
            "threads",
            "system_prompt_override",
            "ALTER TABLE threads ADD COLUMN system_prompt_override TEXT",
        ),
        (
            "threads",
            "temperature_milli",
            "ALTER TABLE threads ADD COLUMN temperature_milli INTEGER",
        ),
        (
            "threads",
            "max_output_tokens",
            "ALTER TABLE threads ADD COLUMN max_output_tokens INTEGER",
        ),
        (
            "threads",
            "top_p_milli",
            "ALTER TABLE threads ADD COLUMN top_p_milli INTEGER",
        ),
        (
            "wallet_ledger",
            "input_tokens",
            "ALTER TABLE wallet_ledger ADD COLUMN input_tokens INTEGER NOT NULL DEFAULT 0",
        ),
        (
            "wallet_ledger",
            "output_tokens",
            "ALTER TABLE wallet_ledger ADD COLUMN output_tokens INTEGER NOT NULL DEFAULT 0",
        ),
        (
            "wallet_ledger",
            "purpose",
            "ALTER TABLE wallet_ledger ADD COLUMN purpose TEXT NOT NULL DEFAULT 'chat'",
        ),
    ];

    for (table, column, sql) in alters {
        add_column_if_missing(tx, table, column, sql)?;
    }
    tx.execute_batch(
        "UPDATE providers SET icon_slug = 'openai' WHERE dialect = 'openai' AND icon_slug = '';
         UPDATE providers SET icon_slug = 'gemini' WHERE dialect = 'google_gemini' AND icon_slug = '';
         UPDATE providers SET icon_slug = 'anthropic' WHERE dialect = 'anthropic' AND icon_slug = '';",
    )
    .map_err(map_sqlite_err)
}

/// v11 -> v12 (additive, N-1 readable): a project's instructions live on its `workspaces`
/// row; an older app ignores the column.
fn apply_v12_project_tx(tx: &rusqlite::Transaction<'_>) -> BistreResult<()> {
    add_column_if_missing(
        tx,
        "workspaces",
        "instructions",
        "ALTER TABLE workspaces ADD COLUMN instructions TEXT NOT NULL DEFAULT ''",
    )
}

/// v12 -> v13 (additive, N-1 readable): repairs databases upgraded past v5 before
/// `wallet_ledger.purpose` was introduced in `apply_v5_expand_tx`, ensuring every
/// additive wallet and project column exists.
fn apply_v13_wallet_repair_tx(tx: &rusqlite::Transaction<'_>) -> BistreResult<()> {
    for (table, column, sql) in [
        (
            "wallet_ledger",
            "input_tokens",
            "ALTER TABLE wallet_ledger ADD COLUMN input_tokens INTEGER NOT NULL DEFAULT 0",
        ),
        (
            "wallet_ledger",
            "output_tokens",
            "ALTER TABLE wallet_ledger ADD COLUMN output_tokens INTEGER NOT NULL DEFAULT 0",
        ),
        (
            "wallet_ledger",
            "purpose",
            "ALTER TABLE wallet_ledger ADD COLUMN purpose TEXT NOT NULL DEFAULT 'chat'",
        ),
        (
            "workspaces",
            "instructions",
            "ALTER TABLE workspaces ADD COLUMN instructions TEXT NOT NULL DEFAULT ''",
        ),
    ] {
        add_column_if_missing(tx, table, column, sql)?;
    }
    Ok(())
}

pub(crate) fn table_has_column(conn: &Connection, table: &str, column: &str) -> BistreResult<bool> {
    let sql = format!("PRAGMA table_info({table})");
    let mut stmt = conn.prepare(&sql).map_err(map_sqlite_err)?;
    let cols = stmt
        .query_map([], |row| row.get::<_, String>(1))
        .map_err(map_sqlite_err)?;
    for col in cols {
        if col.map_err(map_sqlite_err)? == column {
            return Ok(true);
        }
    }
    Ok(false)
}

pub(crate) fn ensure_default_workspace(conn: &Connection) -> BistreResult<()> {
    let now = now_unix_ms();
    conn.execute(
        "INSERT OR IGNORE INTO workspaces (id, name, root_path, created_at_ms)
         VALUES (?1, ?2, NULL, ?3)",
        params![DEFAULT_WORKSPACE_ID, DEFAULT_WORKSPACE_NAME, now],
    )
    .map_err(map_sqlite_err)?;
    Ok(())
}

/// Seeds a single neutral Default assistant strictly when a fresh install has zero assistants.
pub(crate) fn ensure_default_assistant_if_empty(conn: &Connection) -> BistreResult<()> {
    let existing_count: i64 = conn
        .query_row("SELECT COUNT(*) FROM assistants", [], |r| r.get(0))
        .map_err(map_sqlite_err)?;
    if existing_count > 0 {
        return Ok(());
    }
    let now = now_unix_ms();
    conn.execute(
        "INSERT INTO assistants (id, name, role_subtitle, system_prompt, default_mode, badge_code, is_builtin, created_at_ms)
         VALUES (?1, 'Default', '', '', 'chat', 'DF', 1, ?2)",
        params![DEFAULT_ASSISTANT_ID, now],
    )
    .map_err(map_sqlite_err)?;
    Ok(())
}

/// One starter provider: id, name, API format, base URL, icon.
type StarterProvider = (
    &'static str,
    &'static str,
    ProviderDialect,
    &'static str,
    &'static str,
);

/// Seeds the starter providers, each group strictly once per database: a group added in a later
/// version (`OpenRouter`) arrives once on an existing database too. Once seeded, users may freely
/// delete any provider and it is never forced back on restart.
pub(crate) fn seed_builtin_providers_once(conn: &Connection) -> BistreResult<()> {
    const fn native(id: &'static str, name: &'static str, d: ProviderDialect) -> StarterProvider {
        (id, name, d, d.default_base_url(), d.default_icon_slug())
    }
    const BIG_THREE: [StarterProvider; 3] = [
        native("openai", "OpenAI", ProviderDialect::OpenAi),
        native(
            "google_gemini",
            "Google Gemini",
            ProviderDialect::GoogleGemini,
        ),
        native("anthropic", "Anthropic", ProviderDialect::Anthropic),
    ];
    const OPENROUTER: [StarterProvider; 1] = [(
        "openrouter",
        "OpenRouter",
        ProviderDialect::CustomOpenAi,
        bistre_protocol::dialect::OPENROUTER_BASE_URL,
        "openrouter",
    )];
    seed_group_once(conn, KV_PROVIDERS_SEEDED_KEY, 1, &BIG_THREE)?;
    seed_group_once(
        conn,
        KV_OPENROUTER_SEEDED_KEY,
        i64::try_from(BIG_THREE.len())
            .unwrap_or(i64::MAX)
            .saturating_add(1),
        &OPENROUTER,
    )
}

/// Inserts `group` unless `seeded_key` says it was seeded before; `first_ts` orders the rows.
fn seed_group_once(
    conn: &Connection,
    seeded_key: &str,
    first_ts: i64,
    group: &[StarterProvider],
) -> BistreResult<()> {
    let already_seeded: Option<String> = conn
        .query_row(
            "SELECT value FROM kv_meta WHERE key = ?1",
            [seeded_key],
            |r| r.get(0),
        )
        .optional()
        .map_err(map_sqlite_err)?;
    if already_seeded.is_some() {
        return Ok(());
    }
    for (ts, (id, name, dialect, base_url, icon)) in (first_ts..).zip(group) {
        conn.execute(
            "INSERT OR IGNORE INTO providers (id, name, dialect, base_url, default_model, key_hint,
                                              is_enabled, is_builtin, use_server_state_cache,
                                              icon_slug, custom_icon_path, created_at_ms, updated_at_ms)
             VALUES (?1, ?2, ?3, ?4, '', '', 1, 1, 0, ?5, '', ?6, ?6)",
            params![id, name, dialect.as_str(), base_url, icon, ts],
        )
        .map_err(map_sqlite_err)?;
    }
    conn.execute(
        "INSERT OR REPLACE INTO kv_meta (key, value) VALUES (?1, '1')",
        [seeded_key],
    )
    .map_err(map_sqlite_err)?;
    Ok(())
}

/// Runs `PRAGMA optimize` BEFORE `PRAGMA wal_checkpoint(TRUNCATE)` (`A-121`) so stats writes
/// are folded into the final checkpoint rather than re-populating `-wal`.
pub(crate) fn run_reclaim_storage(conn: &Connection) -> BistreResult<CheckpointStats> {
    conn.execute_batch("PRAGMA optimize;")
        .map_err(map_sqlite_err)?;
    durability::checkpoint_truncate_checked(conn, 8)
}

pub(crate) const SCHEMA_V1_SQL: &str = r"
CREATE TABLE IF NOT EXISTS workspaces (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    root_path TEXT,
    created_at_ms INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS threads (
    id TEXT PRIMARY KEY,
    workspace_id TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
    title TEXT NOT NULL,
    mode TEXT NOT NULL,
    active_head_node_id TEXT,
    created_at_ms INTEGER NOT NULL,
    updated_at_ms INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_threads_workspace_updated
    ON threads (workspace_id, updated_at_ms DESC);

CREATE TABLE IF NOT EXISTS nodes (
    rowid INTEGER PRIMARY KEY,
    id TEXT UNIQUE NOT NULL,
    thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
    parent_id TEXT REFERENCES nodes(id),
    role TEXT NOT NULL,
    content TEXT NOT NULL,
    provider_meta_json TEXT,
    created_at_ms INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_nodes_thread_parent
    ON nodes (thread_id, parent_id);

CREATE TABLE IF NOT EXISTS drafts (
    thread_id TEXT PRIMARY KEY REFERENCES threads(id) ON DELETE CASCADE,
    text TEXT NOT NULL,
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
    created_at_ms INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_wallet_ledger_created
    ON wallet_ledger (created_at_ms DESC);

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

CREATE VIRTUAL TABLE IF NOT EXISTS nodes_fts USING fts5(
    content,
    content='nodes',
    content_rowid='rowid',
    tokenize='unicode61'
);

CREATE TRIGGER IF NOT EXISTS nodes_ai AFTER INSERT ON nodes BEGIN
    INSERT INTO nodes_fts(rowid, content) VALUES (new.rowid, new.content);
END;

CREATE TRIGGER IF NOT EXISTS nodes_ad AFTER DELETE ON nodes BEGIN
    INSERT INTO nodes_fts(nodes_fts, rowid, content) VALUES('delete', old.rowid, old.content);
END;

CREATE TRIGGER IF NOT EXISTS nodes_au AFTER UPDATE OF content ON nodes BEGIN
    INSERT INTO nodes_fts(nodes_fts, rowid, content) VALUES('delete', old.rowid, old.content);
    INSERT INTO nodes_fts(rowid, content) VALUES (new.rowid, new.content);
END;
";

pub(crate) const SCHEMA_V2_EXPAND_SQL: &str = r"
CREATE TABLE IF NOT EXISTS assistants (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    role_subtitle TEXT NOT NULL,
    system_prompt TEXT NOT NULL,
    default_mode TEXT NOT NULL,
    badge_code TEXT NOT NULL,
    is_builtin INTEGER NOT NULL DEFAULT 0,
    created_at_ms INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_threads_pinned_updated
    ON threads (is_pinned DESC, updated_at_ms DESC);
";

pub(crate) const SCHEMA_V3_EXPAND_SQL: &str = r"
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
    created_at_ms INTEGER NOT NULL,
    updated_at_ms INTEGER NOT NULL
);
";

/// Additive performance indexes (v8 -> v9, N-1 readable): eliminates temp B-tree sorts on
/// `list_nodes` / `list_threads` and full table scans on `wallet_ledger` job dedupe and startup cleanup.
pub(crate) const SCHEMA_V9_PERF_INDEXES_SQL: &str = r"
CREATE INDEX IF NOT EXISTS idx_nodes_thread_rowid
    ON nodes (thread_id, rowid);

CREATE INDEX IF NOT EXISTS idx_threads_ws_pinned_updated
    ON threads (workspace_id, is_pinned DESC, updated_at_ms DESC);

CREATE INDEX IF NOT EXISTS idx_wallet_ledger_job
    ON wallet_ledger (job_id) WHERE job_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_wallet_ledger_reserved
    ON wallet_ledger (status) WHERE status = 'reserved';
";

/// v9 -> v10 (N-1 readable: only derived data is removed, one index is added).
/// - The event log is a replay buffer and v0.1.2 rows held message bodies; it is cleared
///   once (new rows keep ids only), with the run journals of chats deleted before v10.
/// - `nodes(parent_id)` serves the foreign-key child lookup every node delete runs, so a
///   long chat deletes in linear time; `agent_runs(thread_id)` serves the chat delete cascade.
pub(crate) const SCHEMA_V10_PRIVACY_AND_PARENT_SQL: &str = r"
DELETE FROM engine_events_log;
DELETE FROM run_steps WHERE run_id IN (SELECT id FROM agent_runs WHERE thread_id NOT IN (SELECT id FROM threads));
DELETE FROM agent_runs WHERE thread_id NOT IN (SELECT id FROM threads);
CREATE INDEX IF NOT EXISTS idx_nodes_parent ON nodes (parent_id);
CREATE INDEX IF NOT EXISTS idx_agent_runs_thread ON agent_runs (thread_id);
";

/// Every FTS trigger (word and trigram index). Dropped together when an index is corrupt and
/// recreated together by `rebuild_search_index`.
pub(crate) const SEARCH_TRIGGERS_SQL: &str = r"
CREATE TRIGGER IF NOT EXISTS nodes_ai AFTER INSERT ON nodes BEGIN
    INSERT INTO nodes_fts(rowid, content) VALUES (new.rowid, new.content);
END;
CREATE TRIGGER IF NOT EXISTS nodes_ad AFTER DELETE ON nodes BEGIN
    INSERT INTO nodes_fts(nodes_fts, rowid, content) VALUES('delete', old.rowid, old.content);
END;
CREATE TRIGGER IF NOT EXISTS nodes_au AFTER UPDATE OF content ON nodes WHEN OLD.content IS NOT NEW.content BEGIN
    INSERT INTO nodes_fts(nodes_fts, rowid, content) VALUES('delete', old.rowid, old.content);
    INSERT INTO nodes_fts(rowid, content) VALUES (new.rowid, new.content);
END;
CREATE TRIGGER IF NOT EXISTS nodes_tri_ai AFTER INSERT ON nodes BEGIN
    INSERT INTO nodes_fts_tri(rowid, content) VALUES (new.rowid, new.content);
END;
CREATE TRIGGER IF NOT EXISTS nodes_tri_ad AFTER DELETE ON nodes BEGIN
    INSERT INTO nodes_fts_tri(nodes_fts_tri, rowid, content) VALUES('delete', old.rowid, old.content);
END;
CREATE TRIGGER IF NOT EXISTS nodes_tri_au AFTER UPDATE OF content ON nodes WHEN OLD.content IS NOT NEW.content BEGIN
    INSERT INTO nodes_fts_tri(nodes_fts_tri, rowid, content) VALUES('delete', old.rowid, old.content);
    INSERT INTO nodes_fts_tri(rowid, content) VALUES (new.rowid, new.content);
END;
";

/// Drops every FTS trigger (corruption recovery).
pub(crate) const DROP_SEARCH_TRIGGERS_SQL: &str = r"
DROP TRIGGER IF EXISTS nodes_ai;
DROP TRIGGER IF EXISTS nodes_ad;
DROP TRIGGER IF EXISTS nodes_au;
DROP TRIGGER IF EXISTS nodes_tri_ai;
DROP TRIGGER IF EXISTS nodes_tri_ad;
DROP TRIGGER IF EXISTS nodes_tri_au;
";

/// v10 -> v11 (additive): a trigram index beside the word index, so CJK text (no spaces
/// between words) and mid-word substrings are searchable. Built once from `nodes`; a stale
/// word index leaves its triggers dropped until `rebuild_search_index`.
pub(crate) const SCHEMA_V11_TRIGRAM_SQL: &str = r"
CREATE VIRTUAL TABLE IF NOT EXISTS nodes_fts_tri USING fts5(
    content,
    content='nodes',
    content_rowid='rowid',
    tokenize='trigram'
);
CREATE TRIGGER IF NOT EXISTS nodes_tri_ai AFTER INSERT ON nodes BEGIN
    INSERT INTO nodes_fts_tri(rowid, content) VALUES (new.rowid, new.content);
END;
CREATE TRIGGER IF NOT EXISTS nodes_tri_ad AFTER DELETE ON nodes BEGIN
    INSERT INTO nodes_fts_tri(nodes_fts_tri, rowid, content) VALUES('delete', old.rowid, old.content);
END;
CREATE TRIGGER IF NOT EXISTS nodes_tri_au AFTER UPDATE OF content ON nodes BEGIN
    INSERT INTO nodes_fts_tri(nodes_fts_tri, rowid, content) VALUES('delete', old.rowid, old.content);
    INSERT INTO nodes_fts_tri(rowid, content) VALUES (new.rowid, new.content);
END;
INSERT INTO nodes_fts_tri(nodes_fts_tri) VALUES('rebuild');
";
