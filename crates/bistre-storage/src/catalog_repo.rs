//! Provider and assistant catalog repository (`impl StorageHandle`).

use rusqlite::Connection;

use crate::thread_repo::exec_cached;

use super::{
    AppSettings, AssistantPatch, AssistantRecord, BistreError, BistreResult, DEFAULT_ASSISTANT_ID,
    DEFAULT_TOPIC, DEFAULT_WORKSPACE_ID, DiagnosticKey, KV_APP_SETTINGS_KEY, ProviderDialect,
    ProviderPatch, ProviderProfile, StorageHandle, ThreadMode, Uuid, now_unix_ms, opt_i64_to_u32,
    params,
};

const PROVIDER_SELECT: &str = "SELECT id, name, dialect, base_url, default_model, key_hint, is_enabled, is_builtin, use_server_state_cache, icon_slug, custom_icon_path, created_at_ms, updated_at_ms FROM providers";
const ASSISTANT_SELECT: &str = "SELECT id, name, role_subtitle, system_prompt, default_mode, badge_code, icon_slug, default_provider_id, default_model_id, temperature_milli, max_output_tokens, top_p_milli, is_builtin, created_at_ms FROM assistants";

pub(crate) fn list_providers_on(conn: &Connection) -> BistreResult<Vec<ProviderProfile>> {
    crate::query_all(
        conn,
        &format!("{PROVIDER_SELECT} ORDER BY created_at_ms ASC"),
        [],
        map_provider_row,
    )
}

pub(crate) fn list_assistants_on(conn: &Connection) -> BistreResult<Vec<AssistantRecord>> {
    crate::query_all(
        conn,
        &format!("{ASSISTANT_SELECT} ORDER BY is_builtin DESC, created_at_ms ASC"),
        [],
        map_assistant_row,
    )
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
    /// Lists all configured provider profiles (fully user-manageable & deletable).
    pub fn list_providers(&self) -> BistreResult<Vec<ProviderProfile>> {
        list_providers_on(&*self.open_reader()?)
    }

    /// Fetches a single provider profile by ID.
    pub fn get_provider(&self, provider_id: &str) -> BistreResult<Option<ProviderProfile>> {
        crate::query_opt(
            &*self.open_reader()?,
            &format!("{PROVIDER_SELECT} WHERE id = ?1"),
            [provider_id],
            map_provider_row,
        )
    }

    /// Creates a provider profile of any supported dialect (`OpenAi`, `GoogleGemini`, `Anthropic`, `CustomOpenAi`).
    pub fn create_provider(
        &self,
        name: &str,
        dialect: ProviderDialect,
        base_url: &str,
        default_model: &str,
        icon_slug: &str,
        custom_icon_path: &str,
    ) -> BistreResult<ProviderProfile> {
        let now = now_unix_ms();
        let profile = ProviderProfile {
            id: format!("{}_{}", dialect.as_str(), Uuid::now_v7()),
            name: trim_non_empty(name, "empty_provider_name")?,
            dialect,
            base_url: normalize_base_url(base_url)?,
            default_model: default_model.trim().to_owned(),
            key_hint: String::new(),
            has_api_key: false,
            is_enabled: true,
            is_builtin: false,
            use_server_state_cache: false,
            icon_slug: if icon_slug.trim().is_empty() {
                dialect.default_icon_slug().to_owned()
            } else {
                icon_slug.trim().to_lowercase()
            },
            custom_icon_path: custom_icon_path.trim().to_owned(),
            created_at_ms: now,
            updated_at_ms: now,
        };
        self.write(move |conn| {
            exec_cached(
                conn,
                "INSERT INTO providers (id, name, dialect, base_url, default_model, key_hint, is_enabled, is_builtin, use_server_state_cache, icon_slug, custom_icon_path, created_at_ms, updated_at_ms) VALUES (?1, ?2, ?3, ?4, ?5, '', 1, 0, 0, ?6, ?7, ?8, ?8)",
                params![profile.id, profile.name, profile.dialect.as_str(), profile.base_url, profile.default_model, profile.icon_slug, profile.custom_icon_path, now],
            )?;
            Ok(profile)
        })
    }

    /// Atomically updates mutable fields of a provider profile.
    pub fn update_provider(
        &self,
        provider_id: String,
        patch: ProviderPatch,
    ) -> BistreResult<ProviderProfile> {
        let now = now_unix_ms();
        self.write_tx(move |tx| {
            let existing = crate::query_opt(
                tx,
                &format!("{PROVIDER_SELECT} WHERE id = ?1"),
                [&provider_id],
                map_provider_row,
            )?
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;

            let updated = apply_provider_patch(existing, patch, now)?;
            exec_cached(
                tx,
                "UPDATE providers SET name = ?1, base_url = ?2, default_model = ?3, key_hint = ?4, is_enabled = ?5, use_server_state_cache = ?6, icon_slug = ?7, custom_icon_path = ?8, updated_at_ms = ?9 WHERE id = ?10",
                params![updated.name, updated.base_url, updated.default_model, updated.key_hint, i64::from(updated.is_enabled), i64::from(updated.use_server_state_cache), updated.icon_slug, updated.custom_icon_path, now, provider_id],
            )?;
            Ok(updated)
        })
    }

    /// Deletes ANY provider profile cleanly (nothing is forcibly locked against user deletion).
    pub fn delete_provider(&self, provider_id: String) -> BistreResult<()> {
        self.write(move |conn| {
            if exec_cached(conn, "DELETE FROM providers WHERE id = ?1", [&provider_id])? == 0 {
                return Err(BistreError::new(DiagnosticKey::StorageNotFound));
            }
            Ok(())
        })
    }

    /// Lists all assistants ordered built-in default first then creation time.
    pub fn list_assistants(&self) -> BistreResult<Vec<AssistantRecord>> {
        list_assistants_on(&*self.open_reader()?)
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
            let existing = crate::query_opt(
                tx,
                &format!("{ASSISTANT_SELECT} WHERE id = ?1"),
                [&assistant_id],
                map_assistant_row,
            )?
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;

            let updated = apply_assistant_patch(existing, patch)?;
            upsert_assistant_on(tx, &updated, updated.created_at_ms)
        })
    }

    /// Deletes an assistant while keeping at least one remaining assistant and repointing any threads.
    pub fn delete_assistant(&self, assistant_id: String) -> BistreResult<()> {
        self.write_tx(move |tx| {
            let last_err = || {
                BistreError::with_detail(DiagnosticKey::InvalidInput, "cannot_delete_last_assistant")
            };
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
                return Err(BistreError::new(DiagnosticKey::StorageNotFound));
            }
            Ok(())
        })
    }

    /// Resets all non-provider user settings to factory defaults in one transaction while
    /// keeping chat history and configured provider profiles/keys intact.
    pub fn reset_user_settings_tables(&self) -> BistreResult<AppSettings> {
        let mut defaults = AppSettings::default();
        match self.load_settings() {
            Ok(current) => {
                defaults.active_provider_id = current.active_provider_id;
                defaults.active_model_id = current.active_model_id;
            }
            Err(err) => {
                tracing::warn!(
                    key = err.key.as_key(),
                    "corrupt settings row cleared during user settings reset"
                );
            }
        }
        let encoded = serde_json::to_string(&defaults).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InternalError, "serialize_settings")
        })?;
        self.write_node_change_tx(move |tx| {
            const EXACT_KEYS: &[&str] = &[
                "settings.ui_prefs",
                "settings.default_models",
                "settings.history_message_limit",
                "settings.media_options",
                "settings.prompt_presets",
                "agent.web_search",
                "agent.tool_permissions",
                "agent.mcp_servers",
                "agent.workspace_root",
                "agent.workspace_folders",
                "user.avatar_path",
            ];
            for key in EXACT_KEYS {
                exec_cached(tx, "DELETE FROM kv_meta WHERE key = ?1", [key])?;
            }
            for pattern in [
                "assistant_greeting:%",
                "assistant.tools:%",
                "mcp.tools_cache:%",
                "mcp.http_era:%",
            ] {
                exec_cached(tx, "DELETE FROM kv_meta WHERE key LIKE ?1", [pattern])?;
            }
            exec_cached(
                tx,
                "UPDATE threads SET assistant_id = ?1",
                [DEFAULT_ASSISTANT_ID],
            )?;
            exec_cached(tx, "DELETE FROM assistants", [])?;
            crate::schema::ensure_default_assistant_if_empty(tx)?;
            exec_cached(
                tx,
                "UPDATE threads SET workspace_id = ?1",
                [DEFAULT_WORKSPACE_ID],
            )?;
            exec_cached(
                tx,
                "DELETE FROM workspaces WHERE id != ?1",
                [DEFAULT_WORKSPACE_ID],
            )?;
            for table in ["memory_entries", "cron_jobs"] {
                exec_cached(tx, &format!("DELETE FROM {table}"), [])?;
            }
            crate::upsert_kv_meta_on(tx, KV_APP_SETTINGS_KEY, &encoded)?;
            Ok(defaults.clone())
        })
    }
}

pub(crate) fn map_provider_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<ProviderProfile> {
    let dialect = ProviderDialect::parse(&row.get::<_, String>(2)?);
    let key_hint: String = row.get(5)?;
    let icon_slug_raw: String = row.get(9)?;
    let icon_slug = if icon_slug_raw.trim().is_empty() {
        dialect.default_icon_slug().to_owned()
    } else {
        icon_slug_raw
    };
    Ok(ProviderProfile {
        id: row.get(0)?,
        name: row.get(1)?,
        dialect,
        base_url: row.get(3)?,
        default_model: row.get(4)?,
        has_api_key: !key_hint.is_empty(),
        key_hint,
        is_enabled: row.get::<_, i64>(6)? != 0,
        is_builtin: row.get::<_, i64>(7)? != 0,
        use_server_state_cache: row.get::<_, i64>(8)? != 0,
        icon_slug,
        custom_icon_path: row.get(10)?,
        created_at_ms: row.get(11)?,
        updated_at_ms: row.get(12)?,
    })
}

pub(crate) fn normalize_base_url(raw: &str) -> BistreResult<String> {
    let trimmed = raw.trim().trim_end_matches('/');
    if trimmed.is_empty() || (!trimmed.starts_with("https://") && !trimmed.starts_with("http://")) {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "invalid_provider_url",
        ));
    }
    Ok(trimmed.to_owned())
}

pub(crate) fn map_assistant_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<AssistantRecord> {
    Ok(AssistantRecord {
        id: row.get(0)?,
        name: row.get(1)?,
        role_subtitle: row.get(2)?,
        system_prompt: row.get(3)?,
        default_mode: ThreadMode::parse(&row.get::<_, String>(4)?),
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

pub(crate) fn normalize_topic(raw: Option<&str>) -> String {
    match raw.map(str::trim) {
        Some(t) if !t.is_empty() => t.to_lowercase(),
        _ => DEFAULT_TOPIC.to_owned(),
    }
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
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "invalid_assistant_icon",
            ));
        }
        return Ok(format!("emoji:{emoji}"));
    }
    Ok(trimmed.to_lowercase())
}

fn trim_non_empty(raw: &str, detail: &'static str) -> BistreResult<String> {
    let trimmed = raw.trim();
    (!trimmed.is_empty())
        .then(|| trimmed.to_owned())
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InvalidInput, detail))
}

fn apply_provider_patch(
    existing: ProviderProfile,
    patch: ProviderPatch,
    now: i64,
) -> BistreResult<ProviderProfile> {
    let name = patch.name.as_deref().map_or(Ok(existing.name), |r| {
        trim_non_empty(r, "empty_provider_name")
    })?;
    let base_url = patch
        .base_url
        .as_deref()
        .map_or(Ok(existing.base_url), normalize_base_url)?;
    Ok(ProviderProfile {
        name,
        base_url,
        default_model: patch
            .default_model
            .map_or(existing.default_model, |m| m.trim().to_owned()),
        key_hint: patch.key_hint.unwrap_or(existing.key_hint),
        is_enabled: patch.is_enabled.unwrap_or(existing.is_enabled),
        use_server_state_cache: patch
            .use_server_state_cache
            .unwrap_or(existing.use_server_state_cache),
        icon_slug: patch
            .icon_slug
            .map_or(existing.icon_slug, |s| s.trim().to_lowercase()),
        custom_icon_path: patch
            .custom_icon_path
            .map_or(existing.custom_icon_path, |s| s.trim().to_owned()),
        updated_at_ms: now,
        ..existing
    })
}

fn apply_assistant_patch(
    existing: AssistantRecord,
    patch: AssistantPatch,
) -> BistreResult<AssistantRecord> {
    let name = patch.name.as_deref().map_or(Ok(existing.name), |r| {
        trim_non_empty(r, "empty_assistant_name")
    })?;
    let badge_code = patch
        .badge_code
        .map_or(existing.badge_code, |r| normalize_badge(&r, &name));
    let icon_slug = patch
        .icon_slug
        .as_deref()
        .map_or(Ok(existing.icon_slug), normalize_assistant_icon)?;
    Ok(AssistantRecord {
        name,
        role_subtitle: patch
            .role_subtitle
            .map_or(existing.role_subtitle, |s| s.trim().to_owned()),
        system_prompt: patch
            .system_prompt
            .map_or(existing.system_prompt, |p| p.trim().to_owned()),
        default_mode: patch.default_mode.unwrap_or(existing.default_mode),
        badge_code,
        icon_slug,
        default_provider_id: patch
            .default_provider_id
            .map_or(existing.default_provider_id, |s| s.trim().to_owned()),
        default_model_id: patch
            .default_model_id
            .map_or(existing.default_model_id, |s| s.trim().to_owned()),
        temperature_milli: patch
            .temperature_milli
            .unwrap_or(existing.temperature_milli)
            .map(|v| v.clamp(0, 2000)),
        max_output_tokens: patch
            .max_output_tokens
            .unwrap_or(existing.max_output_tokens)
            .map(|v| v.clamp(1, 1_000_000)),
        top_p_milli: patch
            .top_p_milli
            .unwrap_or(existing.top_p_milli)
            .map(|v| v.clamp(0, 1000)),
        ..existing
    })
}
