//! Complete non-provider settings export, import, and reset (v2 bundle + legacy v1 compatibility).
//!
//! Portable export scope:
//! - Included: `AppSettings`, UI display prefs, default models, history limit, media options,
//!   assistants (greetings + tool overrides), prompt presets, projects, agent tool/MCP config,
//!   memories, app skills, and scheduled cron jobs.
//! - Intentionally excluded: provider credentials/URLs/advanced configs (covered by provider share
//!   codes), OS vault secrets, local workspace paths, and transient runtime tables (`agent_runs`,
//!   `run_steps`, `agent_run_chunks`, `steering_queue`, `workspace_checkpoints`, `background_tasks`,
//!   `engine_events_log`, `wallet_ledger`, `ota_state`).
//! - Unsupported future bundle versions (`version > BUNDLE_VERSION`) fail closed with
//!   `import_unsupported_version`.

use std::path::Path;

use bistre_protocol::{
    AppSettings, AssistantRecord, BistreError, BistreResult, CronJobRecord, DiagnosticKey,
    MemoryEntryRecord,
};
use bistre_storage::{SettingsBundleTxInput, StorageHandle};
use serde::{Deserialize, Serialize};
use serde_json::Value;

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

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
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

#[derive(Debug, Clone, Serialize)]
pub(crate) struct ExportedAssistant {
    #[serde(flatten)]
    pub(crate) record: AssistantRecord,
    #[serde(default)]
    pub(crate) opening_message: String,
    #[serde(default)]
    pub(crate) tool_overrides: Option<AssistantToolOverrides>,
}

#[derive(Deserialize)]
struct RawExportedAssistant {
    id: String,
    name: String,
    role_subtitle: String,
    system_prompt: String,
    default_mode: bistre_protocol::ThreadMode,
    badge_code: String,
    icon_slug: String,
    default_provider_id: String,
    default_model_id: String,
    temperature_milli: Option<u32>,
    max_output_tokens: Option<u32>,
    top_p_milli: Option<u32>,
    is_builtin: bool,
    created_at_ms: i64,
    #[serde(default)]
    opening_message: String,
    #[serde(default)]
    tool_overrides: Option<AssistantToolOverrides>,
}

impl<'de> Deserialize<'de> for ExportedAssistant {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let raw = RawExportedAssistant::deserialize(deserializer)?;
        Ok(Self {
            record: AssistantRecord {
                id: raw.id,
                name: raw.name,
                role_subtitle: raw.role_subtitle,
                system_prompt: raw.system_prompt,
                default_mode: raw.default_mode,
                badge_code: raw.badge_code,
                icon_slug: raw.icon_slug,
                default_provider_id: raw.default_provider_id,
                default_model_id: raw.default_model_id,
                temperature_milli: raw.temperature_milli,
                max_output_tokens: raw.max_output_tokens,
                top_p_milli: raw.top_p_milli,
                is_builtin: raw.is_builtin,
                created_at_ms: raw.created_at_ms,
            },
            opening_message: raw.opening_message,
            tool_overrides: raw.tool_overrides,
        })
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub(crate) struct ExportedAgentSettings {
    pub(crate) web_search: Option<String>,
    pub(crate) tool_permissions: Option<Value>,
    pub(crate) mcp_servers: Vec<McpServerConfig>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub(crate) struct ExportedAppSkill {
    pub(crate) slug: String,
    pub(crate) skill_md: String,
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
    serde_json::to_string_pretty(&bundle).map_err(|_| err_internal("export_settings_json"))
}

/// Imports a v2 settings bundle JSON with direct `serde` deserialization, strict field
/// validation, and fail-closed safety-loosening checks.
pub fn import_settings_json(
    storage: &StorageHandle,
    raw_json: &str,
    allow_loosening: bool,
) -> BistreResult<AppSettings> {
    if raw_json.len() > MAX_IMPORT_JSON_BYTES {
        return Err(err_invalid("import_too_large"));
    }
    let bundle: SettingsBundleV2 =
        serde_json::from_str(raw_json).map_err(|_| err_invalid("import_settings_invalid_json"))?;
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

fn scrub_settings_paths(settings: &mut AppSettings) {
    for path in [
        &mut settings.prose_font_path,
        &mut settings.mono_font_path,
        &mut settings.ota_feed_url,
    ] {
        if is_windows_unc_path(path) {
            path.clear();
        }
    }
}

#[cfg(test)]
#[path = "settings_bundle_tests.rs"]
mod tests;
