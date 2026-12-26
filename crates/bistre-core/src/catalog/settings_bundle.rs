//! Complete non-provider settings export, import, and reset (canonical v2 bundle).
//!
//! Portable export scope:
//! - Included: `AppSettings`, UI display prefs, default models, history limit, media options,
//!   assistants (greetings + tool overrides), prompt presets, projects, agent tool/MCP config,
//!   memories, app skills, and scheduled cron jobs.
//! - Intentionally excluded: provider credentials/URLs/advanced configs (covered by provider share
//!   codes), OS vault secrets, local workspace paths, and transient runtime tables (`agent_runs`,
//!   `run_steps`, `agent_run_chunks`, `steering_queue`, `workspace_checkpoints`, `background_tasks`,
//!   `engine_events_log`, `wallet_ledger`, `ota_state`).
//! - Any bundle version other than `BUNDLE_VERSION` (2) fails closed with
//!   `import_unsupported_version`.

use std::path::Path;

use bistre_protocol::{
    AppSettings, AssistantRecord, BistreError, BistreResult, CronJobRecord, DiagnosticKey,
    MemoryEntryRecord,
};
use bistre_storage::{SettingsBundleTxInput, StorageHandle};
use serde_json::{Value, json};

use crate::assistant_tools::{ASSISTANT_TOOLS_KV_PREFIX, AssistantToolOverrides};
use crate::catalog::settings_import_guard::bundle_requires_confirmation;
use crate::chat_extras::GREETING_KEY_PREFIX;
use crate::mcp::McpServerConfig;
use crate::net::is_windows_unc_path;
use crate::storage_files::MAX_IMPORT_JSON_BYTES;
use crate::tool_spill::{err_internal, err_invalid};

const BUNDLE_VERSION: u32 = 2;
const MAX_ASSISTANTS: usize = 200;
const MAX_MEMORIES: usize = 1_000;
pub(crate) const MAX_APP_SKILLS: usize = 200;
const MAX_SCHEDULES: usize = 200;
const MAX_MCP_SERVERS: usize = 100;

#[derive(Debug, Clone, Default)]
pub(crate) struct SettingsBundleV2 {
    pub(crate) version: u32,
    pub(crate) settings: AppSettings,
    pub(crate) ui_prefs: Option<Value>,
    pub(crate) default_models: Option<Value>,
    pub(crate) favorite_models: Option<Value>,
    pub(crate) history_message_limit: Option<String>,
    pub(crate) media_options: Option<Value>,
    pub(crate) assistants: Vec<ExportedAssistant>,
    pub(crate) prompt_presets: Option<Value>,
    pub(crate) agent: ExportedAgentSettings,
    pub(crate) memories: Vec<MemoryEntryRecord>,
    pub(crate) app_skills: Vec<ExportedAppSkill>,
    pub(crate) schedules: Vec<CronJobRecord>,
}

#[derive(Debug, Clone)]
pub(crate) struct ExportedAssistant {
    pub(crate) record: AssistantRecord,
    pub(crate) opening_message: String,
    pub(crate) tool_overrides: Option<AssistantToolOverrides>,
}

#[derive(Debug, Clone, Default)]
pub(crate) struct ExportedAgentSettings {
    pub(crate) web_search: Option<String>,
    pub(crate) tool_permissions: Option<Value>,
    pub(crate) mcp_servers: Vec<McpServerConfig>,
}

#[derive(Debug, Clone)]
pub(crate) struct ExportedAppSkill {
    pub(crate) slug: String,
    pub(crate) skill_md: String,
}

fn to_json_val<T: serde::Serialize>(v: &T) -> BistreResult<Value> {
    let raw = serde_json::to_string(v).map_err(|_| err_internal("export_settings_json"))?;
    serde_json::from_str(&raw).map_err(|_| err_internal("export_settings_json"))
}

fn from_json_val<T: serde::de::DeserializeOwned>(v: &Value) -> Option<T> {
    let Ok(raw) = serde_json::to_string(v) else {
        return None;
    };
    match serde_json::from_str(&raw) {
        Ok(val) => Some(val),
        Err(_) => None,
    }
}

fn bundle_to_value(b: &SettingsBundleV2) -> BistreResult<Value> {
    let mut assistants = Vec::with_capacity(b.assistants.len());
    for a in &b.assistants {
        let mut obj = match to_json_val(&a.record)? {
            Value::Object(m) => m,
            _ => serde_json::Map::new(),
        };
        obj.insert(
            "opening_message".to_owned(),
            Value::String(a.opening_message.clone()),
        );
        obj.insert(
            "tool_overrides".to_owned(),
            match &a.tool_overrides {
                Some(ov) => to_json_val(ov)?,
                None => Value::Null,
            },
        );
        assistants.push(Value::Object(obj));
    }
    let app_skills: Vec<Value> = b
        .app_skills
        .iter()
        .map(|s| json!({ "slug": s.slug, "skill_md": s.skill_md }))
        .collect();
    Ok(json!({
        "version": b.version,
        "settings": to_json_val(&b.settings)?,
        "ui_prefs": b.ui_prefs,
        "default_models": b.default_models,
        "favorite_models": b.favorite_models,
        "history_message_limit": b.history_message_limit,
        "media_options": b.media_options,
        "assistants": assistants,
        "prompt_presets": b.prompt_presets,
        "agent": {
            "web_search": b.agent.web_search,
            "tool_permissions": b.agent.tool_permissions,
            "mcp_servers": to_json_val(&b.agent.mcp_servers)?,
        },
        "memories": to_json_val(&b.memories)?,
        "app_skills": app_skills,
        "schedules": to_json_val(&b.schedules)?,
    }))
}

fn opt_non_null(m: &serde_json::Map<String, Value>, k: &str) -> Option<Value> {
    m.get(k).filter(|v| !v.is_null()).cloned()
}

fn parse_bundle_v2(raw_json: &str) -> Option<SettingsBundleV2> {
    let Ok(val) = serde_json::from_str::<Value>(raw_json) else {
        return None;
    };
    let m = val.as_object()?;
    let version = match m.get("version") {
        None => 0,
        Some(v) => match u32::try_from(v.as_u64()?) {
            Ok(n) => n,
            Err(_) => return None,
        },
    };
    let settings = match m.get("settings") {
        None => AppSettings::default(),
        Some(v) => from_json_val(v)?,
    };
    let history_message_limit = match m.get("history_message_limit") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) => Some(s.clone()),
        Some(_) => return None,
    };
    let mut assistants = Vec::new();
    if let Some(arr) = m.get("assistants") {
        for item in arr.as_array()? {
            let obj = item.as_object()?;
            let record: AssistantRecord = from_json_val(item)?;
            let opening_message = match obj.get("opening_message") {
                None => String::new(),
                Some(Value::String(s)) => s.clone(),
                Some(_) => return None,
            };
            let tool_overrides = match obj.get("tool_overrides") {
                None | Some(Value::Null) => None,
                Some(v) => Some(from_json_val(v)?),
            };
            assistants.push(ExportedAssistant {
                record,
                opening_message,
                tool_overrides,
            });
        }
    }
    let agent = match m.get("agent") {
        None => ExportedAgentSettings::default(),
        Some(v) => {
            let am = v.as_object()?;
            let web_search = match am.get("web_search") {
                None | Some(Value::Null) => None,
                Some(Value::String(s)) => Some(s.clone()),
                Some(_) => return None,
            };
            let mcp_servers = match am.get("mcp_servers") {
                None => Vec::new(),
                Some(ms) => from_json_val(ms)?,
            };
            ExportedAgentSettings {
                web_search,
                tool_permissions: opt_non_null(am, "tool_permissions"),
                mcp_servers,
            }
        }
    };
    let memories = match m.get("memories") {
        None => Vec::new(),
        Some(v) => from_json_val(v)?,
    };
    let mut app_skills = Vec::new();
    if let Some(arr) = m.get("app_skills") {
        for item in arr.as_array()? {
            let sm = item.as_object()?;
            app_skills.push(ExportedAppSkill {
                slug: sm.get("slug")?.as_str()?.to_owned(),
                skill_md: sm.get("skill_md")?.as_str()?.to_owned(),
            });
        }
    }
    let schedules = match m.get("schedules") {
        None => Vec::new(),
        Some(v) => from_json_val(v)?,
    };
    Some(SettingsBundleV2 {
        version,
        settings,
        ui_prefs: opt_non_null(m, "ui_prefs"),
        default_models: opt_non_null(m, "default_models"),
        favorite_models: opt_non_null(m, "favorite_models"),
        history_message_limit,
        media_options: opt_non_null(m, "media_options"),
        assistants,
        prompt_presets: opt_non_null(m, "prompt_presets"),
        agent,
        memories,
        app_skills,
        schedules,
    })
}

#[cfg(test)]
impl serde::Serialize for SettingsBundleV2 {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let val = bundle_to_value(self).map_err(serde::ser::Error::custom)?;
        val.serialize(serializer)
    }
}

#[cfg(test)]
impl<'de> serde::Deserialize<'de> for SettingsBundleV2 {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let val = Value::deserialize(deserializer)?;
        let raw = serde_json::to_string(&val).map_err(serde::de::Error::custom)?;
        parse_bundle_v2(&raw).ok_or_else(|| serde::de::Error::custom("invalid settings bundle"))
    }
}

pub(crate) fn read_json_kv(storage: &StorageHandle, key: &str) -> BistreResult<Option<Value>> {
    let Some(raw) = storage.get_kv_meta(key)?.filter(|s| !s.trim().is_empty()) else {
        return Ok(None);
    };
    match serde_json::from_str::<Value>(&raw) {
        Ok(val) => Ok(Some(val)),
        Err(_) => Ok(None),
    }
}

fn export_assistants(storage: &StorageHandle) -> BistreResult<Vec<ExportedAssistant>> {
    let mut assistants = Vec::new();
    for record in storage.list_assistants()?.into_iter().take(MAX_ASSISTANTS) {
        let opening_message = storage
            .get_kv_meta(&format!("{GREETING_KEY_PREFIX}{}", record.id))?
            .unwrap_or_default();
        let mut tool_overrides = crate::events::ok_or_warn(
            crate::assistant_tools::load_assistant_tool_overrides(storage, &record.id),
            "skipping corrupt assistant tool overrides on export",
        )
        .flatten();
        if let Some(ov) = tool_overrides.as_mut() {
            ov.workspace_root = None;
        }
        assistants.push(ExportedAssistant {
            record,
            opening_message,
            tool_overrides,
        });
    }
    Ok(assistants)
}

/// Exports every non-provider user setting as a portable v2 JSON bundle (zero secrets or provider rows).
pub(crate) fn export_settings_json(storage: &StorageHandle) -> BistreResult<String> {
    let mut settings = storage.load_settings()?;
    // Provider selection belongs to provider setup; keep portable fields clean.
    settings.active_provider_id.clear();
    settings.active_model_id.clear();
    scrub_settings_paths(&mut settings);

    let assistants = export_assistants(storage)?;
    let mcp_servers = read_mcp_servers(storage)?
        .into_iter()
        .take(MAX_MCP_SERVERS)
        .map(crate::mcp::mcp_engine::scrub_mcp_server_for_export)
        .collect();
    let agent = ExportedAgentSettings {
        web_search: storage.get_kv_meta("agent.web_search")?,
        tool_permissions: read_json_kv(storage, "agent.tool_permissions")?,
        mcp_servers,
    };
    let memories = storage
        .list_memory_entries(None)?
        .into_iter()
        .take(MAX_MEMORIES)
        .collect();
    let app_skills = Vec::new();
    let schedules = storage
        .list_cron_jobs()?
        .into_iter()
        .take(MAX_SCHEDULES)
        .collect();

    let bundle = SettingsBundleV2 {
        version: BUNDLE_VERSION,
        settings,
        ui_prefs: read_json_kv(storage, "settings.ui_prefs")?,
        default_models: read_json_kv(storage, "settings.default_models")?,
        favorite_models: read_json_kv(storage, "settings.favorite_models")?,
        history_message_limit: storage.get_kv_meta("settings.history_message_limit")?,
        media_options: read_json_kv(storage, "settings.media_options")?,
        assistants,
        prompt_presets: read_json_kv(storage, "settings.prompt_presets")?,
        agent,
        memories,
        app_skills,
        schedules,
    };
    let val = bundle_to_value(&bundle)?;
    serde_json::to_string_pretty(&val).map_err(|_| err_internal("export_settings_json"))
}

/// Imports a v2 settings bundle JSON with strict field validation and fail-closed
/// safety-loosening checks.
pub fn import_settings_json(
    storage: &StorageHandle,
    raw_json: &str,
    allow_loosening: bool,
) -> BistreResult<AppSettings> {
    if raw_json.len() > MAX_IMPORT_JSON_BYTES {
        return Err(err_invalid("import_too_large"));
    }
    let bundle =
        parse_bundle_v2(raw_json).ok_or_else(|| err_invalid("import_settings_invalid_json"))?;
    import_v2_bundle(storage, bundle, allow_loosening)
}

fn import_v2_bundle(
    storage: &StorageHandle,
    bundle: SettingsBundleV2,
    allow_loosening: bool,
) -> BistreResult<AppSettings> {
    if bundle.version != BUNDLE_VERSION {
        return Err(err_invalid("import_unsupported_version"));
    }
    if bundle.assistants.len() > MAX_ASSISTANTS
        || bundle.memories.len() > MAX_MEMORIES
        || bundle.app_skills.len() > MAX_APP_SKILLS
        || bundle.schedules.len() > MAX_SCHEDULES
        || bundle.agent.mcp_servers.len() > MAX_MCP_SERVERS
    {
        return Err(err_invalid("import_too_large"));
    }

    let current_settings = storage.load_settings();
    let loosens = match &current_settings {
        Err(_) => true,
        Ok(current) => bundle_requires_confirmation(storage, current, &bundle),
    };
    if loosens && !allow_loosening {
        return Err(BistreError::new(DiagnosticKey::ImportLoosensSafety));
    }

    let mut incoming = bundle.settings;
    // Preserve local provider/model selection if the bundle left them blank.
    if let Ok(current) = &current_settings {
        if incoming.active_provider_id.trim().is_empty() {
            incoming
                .active_provider_id
                .clone_from(&current.active_provider_id);
        }
        if incoming.active_model_id.trim().is_empty() {
            incoming
                .active_model_id
                .clone_from(&current.active_model_id);
        }
    }
    scrub_settings_paths(&mut incoming);

    let mut kv_sets: Vec<(String, String)> = Vec::new();
    let mut kv_deletes: Vec<String> = Vec::new();
    for (key, val) in [
        ("settings.ui_prefs", bundle.ui_prefs.as_ref()),
        ("settings.default_models", bundle.default_models.as_ref()),
        ("settings.favorite_models", bundle.favorite_models.as_ref()),
        ("settings.media_options", bundle.media_options.as_ref()),
        ("settings.prompt_presets", bundle.prompt_presets.as_ref()),
    ] {
        push_optional_json_kv(&mut kv_sets, key, val)?;
    }
    if let Some(limit) = bundle.history_message_limit {
        kv_sets.push(("settings.history_message_limit".to_owned(), limit));
    }
    collect_agent_kv(storage, bundle.agent, &mut kv_sets)?;
    let assistants = collect_assistants_and_kv(bundle.assistants, &mut kv_sets, &mut kv_deletes)?;

    // Commit every SQLite mutation in one atomic `BEGIN IMMEDIATE` transaction (`D3-05`).
    let saved = storage.import_settings_bundle_atomic(SettingsBundleTxInput {
        settings: incoming,
        kv_sets,
        kv_deletes,
        assistants,
        memories: bundle.memories,
        cron_jobs: bundle.schedules,
    })?;

    Ok(saved)
}

fn push_optional_json_kv(
    kv_sets: &mut Vec<(String, String)>,
    key: &str,
    value: Option<&Value>,
) -> BistreResult<()> {
    let Some(val) = value else {
        return Ok(());
    };
    let encoded = serde_json::to_string(val).map_err(|_| err_internal("serialize_kv"))?;
    kv_sets.push((key.to_owned(), encoded));
    Ok(())
}

fn collect_agent_kv(
    storage: &StorageHandle,
    agent: ExportedAgentSettings,
    kv_sets: &mut Vec<(String, String)>,
) -> BistreResult<()> {
    if let Some(ep) = agent.web_search {
        kv_sets.push(("agent.web_search".to_owned(), ep.trim().to_owned()));
    }
    push_optional_json_kv(
        kv_sets,
        "agent.tool_permissions",
        agent.tool_permissions.as_ref(),
    )?;
    if !agent.mcp_servers.is_empty() {
        let merged = crate::mcp::mcp_engine::merge_imported_mcp_servers(
            read_mcp_servers(storage)?,
            agent.mcp_servers,
        );
        let encoded = serde_json::to_string(&merged).map_err(|_| err_internal("serialize_mcp"))?;
        kv_sets.push(("agent.mcp_servers".to_owned(), encoded));
    }
    Ok(())
}

fn collect_assistants_and_kv(
    assistants: Vec<ExportedAssistant>,
    kv_sets: &mut Vec<(String, String)>,
    kv_deletes: &mut Vec<String>,
) -> BistreResult<Vec<AssistantRecord>> {
    let mut records = Vec::with_capacity(assistants.len());
    for item in assistants {
        let id = item.record.id.trim().to_owned();
        let greeting_key = format!("{GREETING_KEY_PREFIX}{id}");
        let clean_greeting = item.opening_message.trim().to_owned();
        if clean_greeting.is_empty() {
            kv_deletes.push(greeting_key);
        } else {
            kv_sets.push((greeting_key, clean_greeting));
        }
        let tools_key = format!("{ASSISTANT_TOOLS_KV_PREFIX}{id}");
        if let Some(mut ov) = item.tool_overrides {
            ov.workspace_root = None;
            if ov.is_empty() {
                kv_deletes.push(tools_key);
            } else {
                let encoded = serde_json::to_string(&ov)
                    .map_err(|_| err_internal("serialize_assistant_tools"))?;
                kv_sets.push((tools_key, encoded));
            }
        }
        records.push(item.record);
    }
    Ok(records)
}

/// Resets all non-provider user settings and installed app skills back to defaults while
/// preserving chat history and configured provider profiles/keys.
pub(crate) fn reset_user_settings(
    storage: &StorageHandle,
    _data_dir: &Path,
) -> BistreResult<AppSettings> {
    let reset = storage.reset_user_settings_tables()?;
    storage.delete_kv_meta("settings.favorite_models".to_owned())?;
    storage.delete_kv_meta("settings.recent_models".to_owned())?;
    Ok(reset)
}

pub(crate) fn read_mcp_servers(storage: &StorageHandle) -> BistreResult<Vec<McpServerConfig>> {
    let Some(raw) = storage.get_kv_meta("agent.mcp_servers")? else {
        return Ok(Vec::new());
    };
    match serde_json::from_str::<Vec<McpServerConfig>>(&raw) {
        Ok(servers) => Ok(servers),
        Err(err) => {
            tracing::warn!(
                key = DiagnosticKey::InternalError.as_key(),
                error = %err,
                "stored agent.mcp_servers is invalid JSON"
            );
            Ok(Vec::new())
        }
    }
}

#[expect(
    clippy::unneeded_field_pattern,
    reason = "Exhaustively classify every AppSettings field so adding a new field forces compile-time path-scrubbing review."
)]
fn scrub_settings_paths(settings: &mut AppSettings) {
    // Exhaustively destructure `AppSettings` (without `..`) so adding any new field forces
    // a compile-time decision on whether it holds a local path or URL to scrub.
    let AppSettings {
        prose_font_path,
        mono_font_path,
        ota_feed_url,
        user_avatar_path,
        theme: _,
        locale: _,
        trust_preset: _,
        wallet_daily_ceiling_micros: _,
        provider_stateless_default: _,
        font_size_px: _,
        line_height_bps: _,
        reading_width_px: _,
        prose_font_family: _,
        mono_font_family: _,
        accent_preset: _,
        custom_accent_hex: _,
        sidebar_open: _,
        send_on_enter: _,
        reduce_motion_override: _,
        show_token_metrics: _,
        active_provider_id: _,
        active_model_id: _,
        ota_channel: _,
        ota_auto_check: _,
        window_bounds_json: _,
        custom_shortcuts_json: _,
        keep_awake_while_running: _,
        windows_keep_awake_on_battery: _,
        daemon_keep_alive_when_active: _,
        unattended_policy: _,
        reasoning_effort: _,
        termux_bridge_enabled: _,
        code_wrap_mode: _,
        pricing_auto_refresh: _,
        user_display_name: _,
        auto_compact_at_percent: _,
        persistent_mode: _,
        android_keep_ready: _,
        disabled_thinking_levels: _,
        prompt_presets_json: _,
        mask_window_title_and_notifications: _,
    } = settings;

    for path in [
        prose_font_path,
        mono_font_path,
        ota_feed_url,
        user_avatar_path,
    ] {
        if is_windows_unc_path(path) {
            path.clear();
        }
    }
}

#[cfg(test)]
#[path = "settings_bundle_tests.rs"]
mod tests;
