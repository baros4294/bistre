//! Clean-sheet canonical SQLite Schema v1 initialization, seeding, and storage reclaim.

mod ddl;

use rusqlite::Transaction;

use crate::thread_repo::exec_cached;
use crate::{
    BistreError, BistreResult, CURRENT_SCHEMA_VERSION, CheckpointStats, Connection,
    DEFAULT_ASSISTANT_ID, DiagnosticKey, KV_OPENROUTER_SEEDED_KEY, KV_PROVIDERS_SEEDED_KEY, Path,
    ProviderDialect, durability, map_sqlite_err, now_unix_ms, params, query_one,
};

pub(crate) use ddl::{
    CREATE_SEARCH_TRIGGERS_SQL, DROP_SEARCH_TRIGGERS_SQL, MIGRATION_V1_TO_V2_DROP_SQL,
    SCHEMA_V1_SQL,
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

fn table_has_column(tx: &Transaction<'_>, table: &str, col: &str) -> BistreResult<bool> {
    let mut stmt = tx
        .prepare(&format!("PRAGMA table_info({table})"))
        .map_err(map_sqlite_err)?;
    let names = stmt
        .query_map([], |r| r.get::<_, String>(1))
        .map_err(map_sqlite_err)?;
    for name in names {
        if name.map_err(map_sqlite_err)? == col {
            return Ok(true);
        }
    }
    Ok(false)
}

fn migrate_v1_to_v2(tx: &Transaction<'_>) -> BistreResult<()> {
    apply_batch_tx(tx, "v1_to_v2", MIGRATION_V1_TO_V2_DROP_SQL)?;
    if table_has_column(tx, "agent_runs", "sub_run_id")? {
        apply_batch_tx(
            tx,
            "v1_to_v2_drop_sub_run_id",
            "ALTER TABLE agent_runs DROP COLUMN sub_run_id;",
        )?;
    }
    Ok(())
}

/// Initializes a fresh (`user_version = 0`) database or applies forward migrations up to
/// `CURRENT_SCHEMA_VERSION` in one atomic `BEGIN IMMEDIATE` transaction.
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
    if tx_v == 0 {
        apply_batch_tx(&tx, "v0_to_v2", SCHEMA_V1_SQL)?;
    }
    if tx_v == 1 {
        migrate_v1_to_v2(&tx)?;
    }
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

/// Seeds default assistant, starter providers, and FTS5 page/delete configuration in one batched
/// SQL pass inside the initial fresh-database transaction.
fn seed_fresh_db_in_tx(tx: &Transaction<'_>) -> BistreResult<()> {
    const FRESH_SEED_SQL: &str = "\
INSERT INTO providers (id, name, dialect, base_url, default_model, key_hint, is_enabled, is_builtin, use_server_state_cache, icon_slug, custom_icon_path, created_at_ms, updated_at_ms) VALUES \
('openai', 'OpenAI', 'openai', 'https://api.openai.com/v1', '', '', 1, 1, 0, 'openai', '', 1, 1), \
('google_gemini', 'Google Gemini', 'google_gemini', 'https://generativelanguage.googleapis.com/v1beta', '', '', 1, 1, 0, 'google_gemini', '', 2, 2), \
('anthropic', 'Anthropic', 'anthropic', 'https://api.anthropic.com/v1', '', '', 1, 1, 0, 'anthropic', '', 3, 3), \
('openrouter', 'OpenRouter', 'custom_openai', 'https://openrouter.ai/api/v1', '', '', 1, 1, 0, 'openrouter', '', 4, 4); \
INSERT INTO kv_meta (key, value) VALUES ('providers_seeded_v1', '1'), ('providers_seeded_openrouter', '1'); \
INSERT INTO nodes_fts(nodes_fts, rank) VALUES('pgsz', 4096); \
INSERT INTO nodes_fts_cjk(nodes_fts_cjk, rank) VALUES('pgsz', 4096); \
INSERT INTO memory_entries_fts(memory_entries_fts, rank) VALUES('secure-delete', 1); \
INSERT INTO memory_entries_fts_cjk(memory_entries_fts_cjk, rank) VALUES('secure-delete', 1);";
    let now = now_unix_ms();
    exec_cached(
        tx,
        "INSERT INTO assistants (id, name, role_subtitle, system_prompt, default_mode, badge_code, is_builtin, created_at_ms) VALUES (?1, 'Default', '', '', 'act', 'DF', 1, ?2)",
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
        "INSERT INTO assistants (id, name, role_subtitle, system_prompt, default_mode, badge_code, is_builtin, created_at_ms) VALUES (?1, 'Default', '', '', 'act', 'DF', 1, ?2)",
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
