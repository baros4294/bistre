//! Assistant persona catalog repository (`impl StorageHandle`).

use rusqlite::Connection;

use crate::catalog_repo::{clamp_sampling, trim_non_empty};
use crate::durability::{err_detail, not_found};
use crate::thread_repo::exec_cached;

use super::{
    AssistantPatch, AssistantRecord, BistreResult, DiagnosticKey, StorageHandle, ThreadMode, Uuid,
    now_unix_ms, opt_i64_to_u32, params,
};

macro_rules! assistant_select_sql {
    ($suffix:literal) => {
        concat!(
            "SELECT id, name, role_subtitle, system_prompt, default_mode, badge_code, icon_slug, default_provider_id, default_model_id, temperature_milli, max_output_tokens, top_p_milli, is_builtin, created_at_ms FROM assistants",
            $suffix
        )
    };
}

const LIST_ASSISTANTS_SQL: &str =
    assistant_select_sql!(" ORDER BY is_builtin DESC, created_at_ms ASC");
const ASSISTANT_BY_ID_SQL: &str = assistant_select_sql!(" WHERE id = ?1");

pub(crate) fn list_assistants_on(conn: &Connection) -> BistreResult<Vec<AssistantRecord>> {
    crate::query_all(conn, LIST_ASSISTANTS_SQL, [], map_assistant_row)
}

pub(crate) fn upsert_assistant_on(
    conn: &Connection,
    assistant: &AssistantRecord,
    now: i64,
) -> BistreResult<AssistantRecord> {
    let mut normalized = assistant.clone();
    normalized.id = trim_non_empty(&assistant.id, "empty_assistant_name")?;
    normalized.name = trim_non_empty(&assistant.name, "empty_assistant_name")?;
    normalized.badge_code = normalize_badge(&assistant.badge_code, &normalized.name);
    normalized.icon_slug = normalize_assistant_icon(&assistant.icon_slug)?;
    for field in [
        &mut normalized.role_subtitle,
        &mut normalized.system_prompt,
        &mut normalized.default_provider_id,
        &mut normalized.default_model_id,
    ] {
        field.truncate(field.trim_end().len());
        let leading = field.len().saturating_sub(field.trim_start().len());
        field.drain(..leading);
    }
    if normalized.created_at_ms <= 0 {
        normalized.created_at_ms = now;
    }
    exec_cached(
        conn,
        "INSERT INTO assistants ( id, name, role_subtitle, system_prompt, default_mode, badge_code, icon_slug, default_provider_id, default_model_id, temperature_milli, max_output_tokens, top_p_milli, is_builtin, created_at_ms ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14) ON CONFLICT(id) DO UPDATE SET name = excluded.name, role_subtitle = excluded.role_subtitle, system_prompt = excluded.system_prompt, default_mode = excluded.default_mode, badge_code = excluded.badge_code, icon_slug = excluded.icon_slug, default_provider_id = excluded.default_provider_id, default_model_id = excluded.default_model_id, temperature_milli = excluded.temperature_milli, max_output_tokens = excluded.max_output_tokens, top_p_milli = excluded.top_p_milli",
        params![
            normalized.id,
            normalized.name,
            normalized.role_subtitle,
            normalized.system_prompt,
            normalized.default_mode.as_str(),
            normalized.badge_code,
            normalized.icon_slug,
            normalized.default_provider_id,
            normalized.default_model_id,
            normalized.temperature_milli.map(i64::from),
            normalized.max_output_tokens.map(i64::from),
            normalized.top_p_milli.map(i64::from),
            i64::from(normalized.is_builtin),
            normalized.created_at_ms
        ],
    )?;
    Ok(normalized)
}

impl StorageHandle {
    /// Lists all assistants ordered built-in default first then creation time.
    pub fn list_assistants(&self) -> BistreResult<Vec<AssistantRecord>> {
        list_assistants_on(&*self.open_reader()?)
    }

    /// Loads one assistant persona by primary key without scanning other prompts.
    pub fn get_assistant(&self, id: &str) -> BistreResult<Option<AssistantRecord>> {
        let reader = self.open_reader()?;
        crate::query_opt(&reader, ASSISTANT_BY_ID_SQL, params![id], map_assistant_row)
    }

    /// Creates a new user-owned assistant persona persisted in SQLite.
    pub fn create_assistant(
        &self,
        name: &str,
        role_subtitle: &str,
        system_prompt: &str,
        default_mode: ThreadMode,
        badge_code: &str,
    ) -> BistreResult<AssistantRecord> {
        let now = now_unix_ms();
        let draft = AssistantRecord {
            id: format!("custom_{}", Uuid::now_v7()),
            name: name.to_owned(),
            role_subtitle: role_subtitle.to_owned(),
            system_prompt: system_prompt.to_owned(),
            default_mode,
            badge_code: badge_code.to_owned(),
            icon_slug: String::new(),
            default_provider_id: String::new(),
            default_model_id: String::new(),
            temperature_milli: None,
            max_output_tokens: None,
            top_p_milli: None,
            is_builtin: false,
            created_at_ms: now,
        };
        self.write(move |conn| upsert_assistant_on(conn, &draft, now))
    }

    /// Updates mutable fields of an assistant persisted in SQLite.
    pub fn update_assistant(
        &self,
        assistant_id: String,
        patch: AssistantPatch,
    ) -> BistreResult<AssistantRecord> {
        self.write_tx(move |tx| {
            let existing =
                crate::query_opt(tx, ASSISTANT_BY_ID_SQL, [&assistant_id], map_assistant_row)?
                    .ok_or_else(not_found)?;
            let updated = apply_assistant_patch(existing, patch)?;
            upsert_assistant_on(tx, &updated, updated.created_at_ms)
        })
    }

    /// Deletes an assistant while keeping at least one remaining assistant and repointing any threads.
    pub fn delete_assistant(&self, assistant_id: String) -> BistreResult<()> {
        self.write_tx(move |tx| {
            let last_err =
                || err_detail(DiagnosticKey::InvalidInput, "cannot_delete_last_assistant");
            if crate::query_one(tx, "SELECT COUNT(*) FROM assistants", [], |r| {
                r.get::<_, i64>(0)
            })? <= 1
            {
                return Err(last_err());
            }
            let fallback_id: String = crate::query_opt(
                tx,
                "SELECT id FROM assistants WHERE id != ?1 ORDER BY is_builtin DESC, created_at_ms ASC LIMIT 1",
                [&assistant_id],
                |r| r.get(0),
            )?
            .ok_or_else(last_err)?;

            exec_cached(
                tx,
                "UPDATE threads SET assistant_id = ?1 WHERE assistant_id = ?2",
                params![fallback_id, assistant_id],
            )?;
            if exec_cached(tx, "DELETE FROM assistants WHERE id = ?1", [&assistant_id])? == 0 {
                return Err(not_found());
            }
            Ok(())
        })
    }
}

pub(crate) fn map_assistant_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<AssistantRecord> {
    Ok(AssistantRecord {
        id: row.get(0)?,
        name: row.get(1)?,
        role_subtitle: row.get(2)?,
        system_prompt: row.get(3)?,
        default_mode: crate::query_util::parse_sql_enum(
            4,
            &row.get::<_, String>(4)?,
            ThreadMode::try_parse,
            "thread_mode",
        )?,
        badge_code: row.get(5)?,
        icon_slug: row.get(6)?,
        default_provider_id: row.get(7)?,
        default_model_id: row.get(8)?,
        temperature_milli: opt_i64_to_u32(row.get(9)?),
        max_output_tokens: opt_i64_to_u32(row.get(10)?),
        top_p_milli: opt_i64_to_u32(row.get(11)?),
        is_builtin: row.get::<_, i64>(12)? != 0,
        created_at_ms: row.get(13)?,
    })
}

pub(crate) fn normalize_badge(badge_code: &str, name: &str) -> String {
    let trimmed = badge_code.trim();
    if !trimmed.is_empty() {
        return trimmed.chars().take(3).collect::<String>().to_uppercase();
    }
    name.chars().take(2).collect::<String>().to_uppercase()
}

/// Normalizes an assistant `icon_slug`: `emoji:<grapheme>` preserves exact UTF-8 bytes
/// (capped at 32 bytes, rejecting empty or control characters); other slugs trim and lowercase.
pub(crate) fn normalize_assistant_icon(raw: &str) -> BistreResult<String> {
    const MAX_EMOJI_BYTES: usize = 32;
    let trimmed = raw.trim();
    if let Some(rest) = trimmed.strip_prefix("emoji:") {
        let emoji = rest.trim();
        if emoji.is_empty() || emoji.len() > MAX_EMOJI_BYTES || emoji.chars().any(char::is_control)
        {
            return Err(err_detail(
                DiagnosticKey::InvalidInput,
                "invalid_assistant_icon",
            ));
        }
        return Ok(format!("emoji:{emoji}"));
    }
    Ok(trimmed.to_lowercase())
}

fn apply_assistant_patch(
    mut a: AssistantRecord,
    patch: AssistantPatch,
) -> BistreResult<AssistantRecord> {
    if let Some(raw) = patch.name.as_deref() {
        a.name = trim_non_empty(raw, "empty_assistant_name")?;
    }
    if let Some(raw) = patch.badge_code.as_deref() {
        a.badge_code = normalize_badge(raw, &a.name);
    }
    if let Some(raw) = patch.icon_slug.as_deref() {
        a.icon_slug = normalize_assistant_icon(raw)?;
    }
    if let Some(v) = patch.default_mode {
        a.default_mode = v;
    }
    for (dst, src) in [
        (&mut a.role_subtitle, patch.role_subtitle),
        (&mut a.system_prompt, patch.system_prompt),
        (&mut a.default_provider_id, patch.default_provider_id),
        (&mut a.default_model_id, patch.default_model_id),
    ] {
        if let Some(s) = src {
            s.trim().clone_into(dst);
        }
    }
    clamp_sampling(
        (
            &mut a.temperature_milli,
            &mut a.max_output_tokens,
            &mut a.top_p_milli,
        ),
        (
            patch.temperature_milli,
            patch.max_output_tokens,
            patch.top_p_milli,
        ),
    );
    Ok(a)
}
