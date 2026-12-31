//! Canonical Schema v1 `sqlite_master` audit for quarantined database restores.

use std::collections::BTreeMap;
use std::sync::OnceLock;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use rusqlite::Connection;

use crate::durability::{err_detail, fts_table_exists, map_sqlite_err, storage_downgrade_error};
use crate::schema::SCHEMA_V1_SQL;
use crate::{CURRENT_SCHEMA_VERSION, query_all};

const SQLITE_STAT1_SQL: &str = "CREATE TABLE sqlite_stat1(tbl,idx,stat)";

#[derive(Debug, Clone, PartialEq, Eq)]
struct SchemaMasterEntry {
    obj_type: String,
    name: String,
    tbl_name: String,
    sql: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct CanonicalEntry {
    tbl_name: String,
    sql: Option<String>,
}

type CanonicalMap = BTreeMap<(String, String), CanonicalEntry>;

static CANONICAL_SCHEMA_V1: OnceLock<Result<CanonicalMap, String>> = OnceLock::new();

fn invalid_schema_err(detail: &'static str) -> BistreError {
    err_detail(DiagnosticKey::InvalidInput, detail)
}

fn normalize_sql(sql: Option<String>) -> Option<String> {
    sql.map(|raw| raw.trim().to_owned())
}

fn read_sqlite_master(conn: &Connection) -> BistreResult<Vec<SchemaMasterEntry>> {
    query_all(
        conn,
        "SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY type, name",
        [],
        |row| {
            Ok(SchemaMasterEntry {
                obj_type: row.get::<_, String>(0)?,
                name: row.get::<_, String>(1)?,
                tbl_name: row.get::<_, String>(2)?,
                sql: normalize_sql(row.get::<_, Option<String>>(3)?),
            })
        },
    )
}

fn build_canonical_schema_v1() -> Result<CanonicalMap, String> {
    let conn = Connection::open_in_memory().map_err(|err| err.to_string())?;
    conn.execute_batch(SCHEMA_V1_SQL)
        .map_err(|err| err.to_string())?;
    let rows = read_sqlite_master(&conn).map_err(|err| err.to_string())?;
    let mut map = BTreeMap::new();
    for entry in rows {
        map.insert(
            (entry.obj_type, entry.name),
            CanonicalEntry {
                tbl_name: entry.tbl_name,
                sql: entry.sql,
            },
        );
    }
    Ok(map)
}

fn canonical_schema_v1() -> BistreResult<&'static CanonicalMap> {
    match CANONICAL_SCHEMA_V1.get_or_init(build_canonical_schema_v1) {
        Ok(map) => Ok(map),
        Err(err) => {
            tracing::error!(error = %err, "failed to initialize canonical Schema v1 reference");
            Err(err_detail(
                DiagnosticKey::InternalError,
                "canonical_schema_init",
            ))
        }
    }
}

fn is_allowed_sqlite_stat1(entry: &SchemaMasterEntry) -> bool {
    entry.obj_type == "table"
        && entry.name == "sqlite_stat1"
        && entry.tbl_name == "sqlite_stat1"
        && entry.sql.as_deref() == Some(SQLITE_STAT1_SQL)
}

/// Audits `user_version`, required core tables, and every `sqlite_master` object on a
/// quarantined read-only connection against the dynamically derived canonical Schema v1 catalog.
pub(crate) fn audit_staged_schema(conn: &Connection) -> BistreResult<()> {
    let user_version: u32 = conn
        .pragma_query_value(None, "user_version", |row| row.get(0))
        .map_err(map_sqlite_err)?;
    if user_version > CURRENT_SCHEMA_VERSION {
        return Err(storage_downgrade_error(
            user_version,
            CURRENT_SCHEMA_VERSION,
        ));
    }
    if user_version == 0
        || !["threads", "nodes", "kv_meta"]
            .into_iter()
            .try_fold(true, |acc, t| {
                BistreResult::Ok(acc && fts_table_exists(conn, t)?)
            })?
    {
        return Err(invalid_schema_err("restore_not_bistre_db"));
    }

    let canonical = canonical_schema_v1()?;
    let actual_rows = read_sqlite_master(conn)?;
    for entry in actual_rows {
        if entry.obj_type == "view" {
            return Err(invalid_schema_err("restore_schema_unexpected_view"));
        }
        if is_allowed_sqlite_stat1(&entry) {
            continue;
        }
        let Some(expected) = canonical.get(&(entry.obj_type.clone(), entry.name.clone())) else {
            return Err(invalid_schema_err("restore_schema_unexpected_object"));
        };
        if entry.tbl_name != expected.tbl_name || entry.sql != expected.sql {
            return Err(invalid_schema_err("restore_schema_definition_mismatch"));
        }
    }
    Ok(())
}
