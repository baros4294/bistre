//! Local prompt library repository (`impl StorageHandle`) backed by `prompt_templates`.

use bistre_protocol::{PromptScope, PromptTemplateRecord};
use rusqlite::{OptionalExtension, params};

use super::durability::immediate_tx;
use super::{
    BistreError, BistreResult, DiagnosticKey, StorageHandle, Uuid, map_sqlite_err, now_unix_ms,
};

const PROMPT_SELECT_BY_ID: &str = "SELECT id, title, body, tags_json, scope, is_builtin, is_hidden, usage_count, created_at_ms, updated_at_ms FROM prompt_templates WHERE id = ?1";

fn read_prompt_template(row: &rusqlite::Row<'_>) -> rusqlite::Result<PromptTemplateRecord> {
    let tags_raw: String = row.get(3)?;
    let scope_raw: String = row.get(4)?;
    let usage_raw: i64 = row.get(7)?;
    let tags = serde_json::from_str::<Vec<String>>(&tags_raw).unwrap_or_else(|err| {
        tracing::warn!(error = %err, "prompt_templates.tags_json malformed; defaulting to empty");
        Vec::new()
    });
    Ok(PromptTemplateRecord {
        id: row.get(0)?,
        title: row.get(1)?,
        body: row.get(2)?,
        tags,
        scope: PromptScope::parse(&scope_raw).unwrap_or(PromptScope::User),
        is_builtin: row.get::<_, i64>(5)? != 0,
        is_hidden: row.get::<_, i64>(6)? != 0,
        usage_count: u64::try_from(usage_raw.max(0)).unwrap_or(0),
        created_at_ms: row.get(8)?,
        updated_at_ms: row.get(9)?,
    })
}

fn encode_tags(tags: &[String]) -> BistreResult<String> {
    serde_json::to_string(tags).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::InternalError, "serialize_prompt_tags")
    })
}

fn query_is_builtin(tx: &rusqlite::Transaction<'_>, id: &str) -> BistreResult<Option<i64>> {
    tx.query_row(
        "SELECT is_builtin FROM prompt_templates WHERE id = ?1",
        params![id],
        |r| r.get(0),
    )
    .optional()
    .map_err(map_sqlite_err)
}

impl StorageHandle {
    /// Lists prompt templates, optionally filtered by `scope` and visibility (`include_hidden`).
    pub fn list_prompt_templates(
        &self,
        scope: Option<PromptScope>,
        include_hidden: bool,
    ) -> BistreResult<Vec<PromptTemplateRecord>> {
        let conn = self.open_reader()?;
        crate::query_all(
            &conn,
            "SELECT id, title, body, tags_json, scope, is_builtin, is_hidden, usage_count, created_at_ms, updated_at_ms
             FROM prompt_templates
             WHERE (?1 IS NULL OR scope = ?1) AND (?2 = 1 OR is_hidden = 0)
             ORDER BY is_hidden ASC, usage_count DESC, updated_at_ms DESC, title ASC",
            params![scope.map(PromptScope::as_str), i64::from(include_hidden)],
            read_prompt_template,
        )
    }

    /// Creates (empty `id`) or updates a custom prompt template. Built-in templates are read-only.
    pub fn save_prompt_template(
        &self,
        mut record: PromptTemplateRecord,
    ) -> BistreResult<PromptTemplateRecord> {
        let now = now_unix_ms();
        if record.id.trim().is_empty() {
            record.id = Uuid::now_v7().to_string();
            record.is_builtin = false;
        }
        record.updated_at_ms = now;
        let tags_json = encode_tags(&record.tags)?;
        self.write(move |conn| {
            let tx = immediate_tx(conn)?;
            if query_is_builtin(&tx, &record.id)? == Some(1) {
                return Err(BistreError::with_detail(DiagnosticKey::InvalidInput, "builtin_prompt_read_only"));
            }
            let created_ms = if record.created_at_ms > 0 { record.created_at_ms } else { now };
            let usage_i64 = i64::try_from(record.usage_count).unwrap_or(i64::MAX);
            tx.execute(
                "INSERT INTO prompt_templates (id, title, body, tags_json, scope, is_builtin, is_hidden, usage_count, created_at_ms, updated_at_ms)
                 VALUES (?1, ?2, ?3, ?4, ?5, 0, ?6, ?7, ?8, ?9)
                 ON CONFLICT(id) DO UPDATE SET title = excluded.title, body = excluded.body, tags_json = excluded.tags_json, scope = excluded.scope, is_hidden = excluded.is_hidden, updated_at_ms = excluded.updated_at_ms",
                params![record.id, record.title, record.body, tags_json, record.scope.as_str(), i64::from(record.is_hidden), usage_i64, created_ms, record.updated_at_ms],
            )
            .map_err(map_sqlite_err)?;
            let saved = tx.query_row(PROMPT_SELECT_BY_ID, params![record.id], read_prompt_template).map_err(map_sqlite_err)?;
            tx.commit().map_err(map_sqlite_err)?;
            Ok(saved)
        })
    }

    /// Deletes a custom prompt template. Built-in templates cannot be deleted (use hide instead).
    pub fn delete_prompt_template(&self, id: String) -> BistreResult<()> {
        self.write(move |conn| {
            let tx = immediate_tx(conn)?;
            match query_is_builtin(&tx, &id)? {
                None => return Err(BistreError::new(DiagnosticKey::StorageNotFound)),
                Some(1) => {
                    return Err(BistreError::with_detail(
                        DiagnosticKey::InvalidInput,
                        "builtin_prompt_cannot_delete",
                    ));
                }
                Some(_) => {}
            }
            tx.execute("DELETE FROM prompt_templates WHERE id = ?1", params![id])
                .map_err(map_sqlite_err)?;
            tx.commit().map_err(map_sqlite_err)
        })
    }

    /// Hides or unhides a prompt template (primarily used to hide/restore built-in starter prompts).
    pub fn set_prompt_template_hidden(
        &self,
        id: String,
        is_hidden: bool,
    ) -> BistreResult<PromptTemplateRecord> {
        let now = now_unix_ms();
        self.write(move |conn| {
            let tx = immediate_tx(conn)?;
            let updated = tx
                .execute(
                    "UPDATE prompt_templates SET is_hidden = ?2, updated_at_ms = ?3 WHERE id = ?1",
                    params![id, i64::from(is_hidden), now],
                )
                .map_err(map_sqlite_err)?;
            if updated == 0 {
                return Err(BistreError::new(DiagnosticKey::StorageNotFound));
            }
            let saved = tx
                .query_row(PROMPT_SELECT_BY_ID, params![id], read_prompt_template)
                .map_err(map_sqlite_err)?;
            tx.commit().map_err(map_sqlite_err)?;
            Ok(saved)
        })
    }

    /// Increments `usage_count` and touches `updated_at_ms` when a prompt template is inserted.
    pub fn increment_prompt_template_usage(&self, id: String) -> BistreResult<()> {
        let now = now_unix_ms();
        self.write(move |conn| {
            conn.execute(
                "UPDATE prompt_templates SET usage_count = usage_count + 1, updated_at_ms = ?2 WHERE id = ?1",
                params![id, now],
            )
            .map_err(map_sqlite_err)?;
            Ok(())
        })
    }

    /// Imports validated custom prompt templates in one transaction, returning how many were saved.
    pub fn import_prompt_templates_batch(
        &self,
        items: Vec<PromptTemplateRecord>,
    ) -> BistreResult<u32> {
        let now = now_unix_ms();
        let encoded: Vec<(PromptTemplateRecord, String)> = items
            .into_iter()
            .map(|rec| Ok((rec.clone(), encode_tags(&rec.tags)?)))
            .collect::<BistreResult<_>>()?;
        self.write(move |conn| {
            let tx = immediate_tx(conn)?;
            let mut imported = 0_u32;
            for (mut rec, tags_json) in encoded {
                if rec.id.trim().is_empty() || query_is_builtin(&tx, &rec.id)? == Some(1) {
                    rec.id = Uuid::now_v7().to_string();
                }
                let created_ms = if rec.created_at_ms > 0 { rec.created_at_ms } else { now };
                let updated_ms = if rec.updated_at_ms > 0 { rec.updated_at_ms } else { now };
                tx.execute(
                    "INSERT INTO prompt_templates (id, title, body, tags_json, scope, is_builtin, is_hidden, usage_count, created_at_ms, updated_at_ms)
                     VALUES (?1, ?2, ?3, ?4, ?5, 0, 0, 0, ?6, ?7)
                     ON CONFLICT(id) DO UPDATE SET title = excluded.title, body = excluded.body, tags_json = excluded.tags_json, scope = excluded.scope, updated_at_ms = excluded.updated_at_ms",
                    params![rec.id, rec.title, rec.body, tags_json, rec.scope.as_str(), created_ms, updated_ms],
                )
                .map_err(map_sqlite_err)?;
                imported = imported.saturating_add(1);
            }
            tx.commit().map_err(map_sqlite_err)?;
            Ok(imported)
        })
    }
}
