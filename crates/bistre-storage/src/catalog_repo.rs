//! Provider and assistant catalog repository (`impl StorageHandle`).

use rusqlite::Connection;

pub(crate) use crate::assistant_repo::{list_assistants_on, upsert_assistant_on};
use crate::durability::{err_detail, exec_batch, not_found};
use crate::thread_repo::exec_cached;

use super::{
    AppSettings, BistreResult, DEFAULT_ASSISTANT_ID, DEFAULT_TOPIC, DEFAULT_WORKSPACE_ID,
    DiagnosticKey, KV_APP_SETTINGS_KEY, ProviderDialect, ProviderPatch, ProviderProfile,
    StorageHandle, Uuid, now_unix_ms, params,
};

pub(crate) type SamplingRefs<'a> = (
    &'a mut Option<u32>,
    &'a mut Option<u32>,
    &'a mut Option<u32>,
);
pub(crate) type SamplingPatch = (
    Option<Option<u32>>,
    Option<Option<u32>>,
    Option<Option<u32>>,
);

pub(crate) fn clamp_sampling((t, m, p): SamplingRefs<'_>, (st, sm, sp): SamplingPatch) {
    *t = st.unwrap_or(*t).map(|v| v.clamp(0, 2000));
    *m = sm.unwrap_or(*m).map(|v| v.clamp(1, 1_000_000));
    *p = sp.unwrap_or(*p).map(|v| v.clamp(0, 1000));
}

macro_rules! provider_select_sql {
    ($suffix:literal) => {
        concat!(
            "SELECT id, name, dialect, base_url, default_model, key_hint, is_enabled, is_builtin, use_server_state_cache, icon_slug, custom_icon_path, created_at_ms, updated_at_ms FROM providers",
            $suffix
        )
    };
}

const LIST_PROVIDERS_SQL: &str = provider_select_sql!(" ORDER BY created_at_ms ASC");
const PROVIDER_BY_ID_SQL: &str = provider_select_sql!(" WHERE id = ?1");

pub(crate) fn list_providers_on(conn: &Connection) -> BistreResult<Vec<ProviderProfile>> {
    crate::query_all(conn, LIST_PROVIDERS_SQL, [], map_provider_row)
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
            PROVIDER_BY_ID_SQL,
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
            let existing =
                crate::query_opt(tx, PROVIDER_BY_ID_SQL, [&provider_id], map_provider_row)?
                    .ok_or_else(not_found)?;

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
        if self.write_exec("DELETE FROM providers WHERE id = ?1", [provider_id])? == 0 {
            return Err(not_found());
        }
        Ok(())
    }

    /// Resets all non-provider user settings to factory defaults in one transaction while
    /// keeping chat history and configured provider profiles/keys intact.
    pub fn reset_user_settings_tables(&self) -> BistreResult<AppSettings> {
        const RESET_SQL: &str = "DELETE FROM kv_meta WHERE key IN ('settings.ui_prefs','settings.default_models','settings.history_message_limit','settings.media_options','agent.web_search','agent.tool_permissions','agent.mcp_servers','agent.workspace_root','agent.workspace_folders','user.avatar_path') OR key LIKE 'assistant_greeting:%' OR key LIKE 'assistant.tools:%' OR key LIKE 'mcp.tools_cache:%' OR key LIKE 'mcp.http_era:%'; DELETE FROM memory_entries; DELETE FROM cron_jobs;";
        let mut defaults = AppSettings::default();
        match self.load_settings() {
            Ok(cur) => {
                defaults.active_provider_id = cur.active_provider_id;
                defaults.active_model_id = cur.active_model_id;
            }
            Err(err) => tracing::warn!(key = err.key.as_key(), "corrupt settings cleared on reset"),
        }
        let encoded = serde_json::to_string(&defaults)
            .map_err(|_| err_detail(DiagnosticKey::InternalError, "serialize_settings"))?;
        let shared = std::sync::Arc::clone(&self.shared);
        self.write_node_change_tx(move |tx| {
            exec_batch(tx, RESET_SQL)?;
            crate::search::clear_memory_cjk_in_tx(tx, shared.fts_active())?;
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
        return Err(err_detail(
            DiagnosticKey::InvalidInput,
            "invalid_provider_url",
        ));
    }
    Ok(trimmed.to_owned())
}

pub(crate) fn normalize_topic(raw: Option<&str>) -> String {
    match raw.map(str::trim) {
        Some(t) if !t.is_empty() => t.to_lowercase(),
        _ => DEFAULT_TOPIC.to_owned(),
    }
}

pub(crate) fn trim_non_empty(raw: &str, detail: &'static str) -> BistreResult<String> {
    let trimmed = raw.trim();
    (!trimmed.is_empty())
        .then(|| trimmed.to_owned())
        .ok_or_else(|| err_detail(DiagnosticKey::InvalidInput, detail))
}

fn apply_provider_patch(
    mut p: ProviderProfile,
    patch: ProviderPatch,
    now: i64,
) -> BistreResult<ProviderProfile> {
    if let Some(raw) = patch.name.as_deref() {
        p.name = trim_non_empty(raw, "empty_provider_name")?;
    }
    if let Some(raw) = patch.base_url.as_deref() {
        p.base_url = normalize_base_url(raw)?;
    }
    if let Some(m) = patch.default_model {
        m.trim().clone_into(&mut p.default_model);
    }
    if let Some(k) = patch.key_hint {
        p.key_hint = k;
    }
    if let Some(v) = patch.is_enabled {
        p.is_enabled = v;
    }
    if let Some(v) = patch.use_server_state_cache {
        p.use_server_state_cache = v;
    }
    if let Some(s) = patch.icon_slug {
        p.icon_slug = s.trim().to_lowercase();
    }
    if let Some(s) = patch.custom_icon_path {
        s.trim().clone_into(&mut p.custom_icon_path);
    }
    p.updated_at_ms = now;
    Ok(p)
}
