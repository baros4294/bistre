//! Complete non-provider settings export, import, and reset (v2 bundle + legacy v1 compatibility).
//!
//! Portable export scope (`A-175`):
//! - Included: `AppSettings`, UI display prefs, default models, history limit, media options,
//!   assistants (greetings + tool overrides), prompt presets, projects, agent tool/MCP config,
//!   memories, app skills, and scheduled cron jobs.
//! - Intentionally excluded: provider credentials/URLs/advanced configs (covered by provider share
//!   codes), OS vault secrets, local workspace paths, and transient runtime tables (`agent_runs`,
//!   `run_steps`, `agent_run_chunks`, `steering_queue`, `workspace_checkpoints`, `background_tasks`,
//!   `engine_events_log`, `wallet_ledger`, `ota_state`).
//! - Unsupported future bundle versions (`version > BUNDLE_VERSION`) fail closed with
//!   `import_unsupported_version`.

use std::collections::HashMap;
use std::path::Path;

use bistre_protocol::{
    AppSettings, AssistantRecord, BistreError, BistreResult, CronJobRecord, DiagnosticKey,
    MemoryEntryRecord, ProjectRecord, TrustPreset,
};
use bistre_storage::{SettingsBundleTxInput, StorageHandle};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::assistant_tools::{ASSISTANT_TOOLS_KV_PREFIX, AssistantToolOverrides};
use crate::chat_extras::GREETING_KEY_PREFIX;
use crate::mcp::McpServerConfig;
use crate::net::is_windows_unc_path;
use crate::storage_files::MAX_IMPORT_JSON_BYTES;

const BUNDLE_VERSION: u32 = 2;
const MAX_ASSISTANTS: usize = 200;
const MAX_PROJECTS: usize = 200;
const MAX_MEMORIES: usize = 1_000;
const MAX_APP_SKILLS: usize = 200;
const MAX_SKILL_MD_BYTES: usize = 256 * 1024;
const MAX_SCHEDULES: usize = 200;
const MAX_MCP_SERVERS: usize = 100;

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
struct SettingsBundleV2 {
    version: u32,
    settings: AppSettings,
    ui_prefs: Option<Value>,
    default_models: Option<Value>,
    history_message_limit: Option<String>,
    media_options: Option<Value>,
    assistants: Vec<ExportedAssistant>,
    prompt_presets: Option<Value>,
    projects: Vec<ProjectRecord>,
    agent: ExportedAgentSettings,
    memories: Vec<MemoryEntryRecord>,
    app_skills: Vec<ExportedAppSkill>,
    schedules: Vec<CronJobRecord>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct ExportedAssistant {
    #[serde(flatten)]
    record: AssistantRecord,
    #[serde(default)]
    opening_message: String,
    #[serde(default)]
    tool_overrides: Option<AssistantToolOverrides>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
struct ExportedAgentSettings {
    web_search: Option<String>,
    web_tools_enabled: Option<String>,
    tool_permissions: Option<Value>,
    mcp_servers: Vec<McpServerConfig>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct ExportedAppSkill {
    slug: String,
    skill_md: String,
}

fn read_json_kv(storage: &StorageHandle, key: &str) -> BistreResult<Option<Value>> {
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
        let mut tool_overrides =
            match crate::assistant_tools::load_assistant_tool_overrides(storage, &record.id) {
                Ok(ov) => ov,
                Err(err) => {
                    tracing::warn!(
                        key = err.key.as_key(),
                        assistant_id = %record.id,
                        "skipping corrupt assistant tool overrides on export"
                    );
                    None
                }
            };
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
    let projects = storage
        .list_projects()?
        .into_iter()
        .take(MAX_PROJECTS)
        .map(|mut p| {
            p.folder_path.clear();
            p
        })
        .collect();
    let mcp_servers = read_mcp_servers(storage)?
        .into_iter()
        .take(MAX_MCP_SERVERS)
        .map(scrub_exported_mcp_server)
        .collect();
    let agent = ExportedAgentSettings {
        web_search: storage.get_kv_meta("agent.web_search")?,
        web_tools_enabled: storage.get_kv_meta("agent.web_tools_enabled")?,
        tool_permissions: read_json_kv(storage, "agent.tool_permissions")?,
        mcp_servers,
    };
    let memories = storage
        .list_memory_entries(None)?
        .into_iter()
        .take(MAX_MEMORIES)
        .collect();
    let app_skills = storage.db_path().parent().map_or_default(|dir| {
        crate::skill_install::list_skill_sources(dir, MAX_APP_SKILLS, MAX_SKILL_MD_BYTES)
            .into_iter()
            .map(|(slug, skill_md)| ExportedAppSkill { slug, skill_md })
            .collect()
    });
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
        history_message_limit: storage.get_kv_meta("settings.history_message_limit")?,
        media_options: read_json_kv(storage, "settings.media_options")?,
        assistants,
        prompt_presets: read_json_kv(storage, "settings.prompt_presets")?,
        projects,
        agent,
        memories,
        app_skills,
        schedules,
    };
    serde_json::to_string_pretty(&bundle)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "export_settings_json"))
}

/// Imports either a v2 settings bundle or legacy v1 flat `AppSettings` JSON with strict field
/// validation and fail-closed safety-loosening checks.
pub(crate) fn import_settings_json(
    storage: &StorageHandle,
    raw_json: &str,
    allow_loosening: bool,
) -> BistreResult<AppSettings> {
    if raw_json.len() > MAX_IMPORT_JSON_BYTES {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "import_too_large",
        ));
    }
    let invalid =
        || BistreError::with_detail(DiagnosticKey::InvalidInput, "import_settings_invalid_json");
    let mut value: Value = serde_json::from_str(raw_json).map_err(|_| invalid())?;
    let Some(obj) = value.as_object_mut() else {
        return Err(invalid());
    };
    if obj.contains_key("version") {
        // Older v2 bundles may carry removed worldbook/card keys; ignore them cleanly.
        obj.remove("worldbook_and_cards");
        import_v2_bundle(storage, value, allow_loosening)
    } else {
        import_v1_flat(storage, value, allow_loosening)
    }
}

fn import_v1_flat(
    storage: &StorageHandle,
    value: Value,
    allow_loosening: bool,
) -> BistreResult<AppSettings> {
    let invalid =
        || BistreError::with_detail(DiagnosticKey::InvalidInput, "import_settings_invalid_json");
    let known = serde_json::to_value(AppSettings::default()).map_err(|_| invalid())?;
    let (Some(fields), Some(known_fields)) = (value.as_object(), known.as_object()) else {
        return Err(invalid());
    };
    if fields.keys().any(|k| !known_fields.contains_key(k)) {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "import_unknown_field",
        ));
    }
    let mut incoming: AppSettings = serde_json::from_value(value).map_err(|_| invalid())?;
    let loosens = storage
        .load_settings()
        .map_or(true, |current| loosens_app_safety(&current, &incoming));
    if loosens && !allow_loosening {
        return Err(BistreError::new(DiagnosticKey::ImportLoosensSafety));
    }
    scrub_settings_paths(&mut incoming);
    storage.save_settings(incoming)
}

fn import_v2_bundle(
    storage: &StorageHandle,
    value: Value,
    allow_loosening: bool,
) -> BistreResult<AppSettings> {
    let bundle: SettingsBundleV2 = serde_json::from_value(value).map_err(|err| {
        let msg = err.to_string();
        if msg.contains("unknown field") {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "import_unknown_field")
        } else {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "import_settings_invalid_json")
        }
    })?;
    if bundle.version != BUNDLE_VERSION {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "import_unsupported_version",
        ));
    }
    if bundle.assistants.len() > MAX_ASSISTANTS
        || bundle.projects.len() > MAX_PROJECTS
        || bundle.memories.len() > MAX_MEMORIES
        || bundle.app_skills.len() > MAX_APP_SKILLS
        || bundle.schedules.len() > MAX_SCHEDULES
        || bundle.agent.mcp_servers.len() > MAX_MCP_SERVERS
    {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "import_too_large",
        ));
    }

    let current_settings = storage.load_settings();
    let loosens = match &current_settings {
        Err(_) => true,
        Ok(current) => bundle_loosens_safety(storage, current, &bundle),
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
    push_optional_json_kv(&mut kv_sets, "settings.ui_prefs", bundle.ui_prefs.as_ref())?;
    push_optional_json_kv(
        &mut kv_sets,
        "settings.default_models",
        bundle.default_models.as_ref(),
    )?;
    if let Some(limit) = bundle.history_message_limit {
        kv_sets.push(("settings.history_message_limit".to_owned(), limit));
    }
    push_optional_json_kv(
        &mut kv_sets,
        "settings.media_options",
        bundle.media_options.as_ref(),
    )?;
    push_optional_json_kv(
        &mut kv_sets,
        "settings.prompt_presets",
        bundle.prompt_presets.as_ref(),
    )?;
    collect_agent_kv(storage, bundle.agent, &mut kv_sets)?;
    let assistants = collect_assistants_and_kv(bundle.assistants, &mut kv_sets, &mut kv_deletes)?;
    let projects: Vec<ProjectRecord> = bundle
        .projects
        .into_iter()
        .map(|mut p| {
            p.folder_path.clear();
            p
        })
        .collect();

    // Commit every SQLite mutation in one atomic `BEGIN IMMEDIATE` transaction (`D3-05`).
    let saved = storage.import_settings_bundle_atomic(SettingsBundleTxInput {
        settings: incoming,
        kv_sets,
        kv_deletes,
        assistants,
        projects,
        memories: bundle.memories,
        cron_jobs: bundle.schedules,
    })?;

    if let Some(data_dir) = storage.db_path().parent() {
        for skill in bundle.app_skills {
            if skill.skill_md.len() <= MAX_SKILL_MD_BYTES && !skill.skill_md.trim().is_empty() {
                let _installed = crate::skill_install::install_skill_markdown(
                    data_dir,
                    &skill.slug,
                    &skill.skill_md,
                )?;
            }
        }
    }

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
    let encoded = serde_json::to_string(val)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "serialize_kv"))?;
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
    if let Some(legacy) = agent.web_tools_enabled {
        kv_sets.push(("agent.web_tools_enabled".to_owned(), legacy));
    }
    push_optional_json_kv(
        kv_sets,
        "agent.tool_permissions",
        agent.tool_permissions.as_ref(),
    )?;
    if !agent.mcp_servers.is_empty() {
        let existing_enabled: HashMap<String, McpServerConfig> = read_mcp_servers(storage)?
            .into_iter()
            .filter(|s| s.enabled)
            .map(|s| (s.id.clone(), s))
            .collect();
        let merged: Vec<McpServerConfig> = agent
            .mcp_servers
            .into_iter()
            .map(|mut srv| {
                let identical_existing = existing_enabled.get(&srv.id).is_some_and(|cur| {
                    cur.transport == srv.transport
                        && cur.command == srv.command
                        && cur.args == srv.args
                        && cur.url == srv.url
                });
                if !identical_existing {
                    srv.enabled = false;
                }
                srv
            })
            .collect();
        let encoded = serde_json::to_string(&merged)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "serialize_mcp"))?;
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
                let encoded = serde_json::to_string(&ov).map_err(|_| {
                    BistreError::with_detail(
                        DiagnosticKey::InternalError,
                        "serialize_assistant_tools",
                    )
                })?;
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
    data_dir: &Path,
) -> BistreResult<AppSettings> {
    let reset = storage.reset_user_settings_tables()?;
    crate::skill_install::clear_all_app_skills(data_dir)?;
    Ok(reset)
}

fn read_mcp_servers(storage: &StorageHandle) -> BistreResult<Vec<McpServerConfig>> {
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
    if is_windows_unc_path(&settings.prose_font_path) {
        settings.prose_font_path.clear();
    }
    if is_windows_unc_path(&settings.mono_font_path) {
        settings.mono_font_path.clear();
    }
    if is_windows_unc_path(&settings.ota_feed_url) {
        settings.ota_feed_url.clear();
    }
}

const fn trust_looseness(preset: TrustPreset) -> u8 {
    match preset {
        TrustPreset::Off => 0,
        TrustPreset::Strict => 1,
        TrustPreset::GuidedCraft => 2,
        TrustPreset::UnchainedSandbox => 3,
    }
}

fn perm_looseness(raw: &str) -> u8 {
    match raw.trim().to_ascii_lowercase().as_str() {
        "off" | "deny" | "disabled" => 0,
        "allow" | "auto" | "on" => 2,
        _ => 1,
    }
}

fn loosens_app_safety(current: &AppSettings, incoming: &AppSettings) -> bool {
    let looser_trust =
        trust_looseness(incoming.trust_preset) > trust_looseness(current.trust_preset);
    let looser_cap = match (
        current.wallet_daily_ceiling_micros,
        incoming.wallet_daily_ceiling_micros,
    ) {
        (Some(_), None) => true,
        (Some(cur), Some(new)) => new > cur,
        (None, _) => false,
    };
    looser_trust || looser_cap
}

fn parse_perm_map(val: Option<&Value>) -> HashMap<String, u8> {
    let mut out = HashMap::new();
    let Some(Value::Object(map)) = val else {
        return out;
    };
    for (k, v) in map {
        if let Some(s) = v.as_str() {
            out.insert(k.clone(), perm_looseness(s));
        }
    }
    out
}

fn bundle_loosens_safety(
    storage: &StorageHandle,
    current: &AppSettings,
    bundle: &SettingsBundleV2,
) -> bool {
    if loosens_app_safety(current, &bundle.settings) {
        return true;
    }
    // Check if computerUseEnabled is turned on from off.
    let incoming_cu = bundle
        .ui_prefs
        .as_ref()
        .and_then(|v| v.get("computerUseEnabled"))
        .and_then(Value::as_bool)
        .unwrap_or(false);
    if incoming_cu {
        let current_cu = match read_json_kv(storage, "settings.ui_prefs") {
            Ok(val) => val
                .and_then(|v| v.get("computerUseEnabled").and_then(Value::as_bool))
                .unwrap_or(false),
            Err(_) => return true,
        };
        if !current_cu {
            return true;
        }
    }
    // Check global tool permissions promotions.
    let current_perms = match read_json_kv(storage, "agent.tool_permissions") {
        Ok(val) => parse_perm_map(val.as_ref()),
        Err(_) => return true,
    };
    let incoming_perms = parse_perm_map(bundle.agent.tool_permissions.as_ref());
    for (k, inc_rank) in &incoming_perms {
        let cur_rank = current_perms.get(k).copied().unwrap_or(1);
        if *inc_rank > cur_rank {
            return true;
        }
    }
    // Check per-assistant tool overrides.
    for asst in &bundle.assistants {
        let Some(ov) = asst.tool_overrides.as_ref() else {
            continue;
        };
        if let Some(preset) = ov.trust_preset
            && trust_looseness(preset) > trust_looseness(current.trust_preset)
        {
            return true;
        }
        for (k, v) in &ov.tool_permissions {
            let cur_rank = current_perms.get(k).copied().unwrap_or(1);
            if perm_looseness(v) > cur_rank {
                return true;
            }
        }
    }
    // Check MCP server execution-surface modifications on enabled servers.
    if !bundle.agent.mcp_servers.is_empty() {
        let Ok(existing_mcp) = read_mcp_servers(storage) else {
            return true;
        };
        let by_id: HashMap<String, McpServerConfig> = existing_mcp
            .into_iter()
            .map(|s| (s.id.clone(), s))
            .collect();
        for inc in &bundle.agent.mcp_servers {
            if !inc.enabled {
                continue;
            }
            let identical = by_id.get(&inc.id).is_some_and(|cur| {
                cur.enabled
                    && cur.transport == inc.transport
                    && cur.command == inc.command
                    && cur.args == inc.args
                    && cur.url == inc.url
            });
            if !identical {
                return true;
            }
        }
    }
    // Check newly enabled or modified scheduled tasks.
    if bundle.schedules.iter().any(|j| j.enabled) {
        let Ok(existing_jobs) = storage.list_cron_jobs() else {
            return true;
        };
        let existing_by_id: HashMap<&str, &CronJobRecord> =
            existing_jobs.iter().map(|j| (j.id.as_str(), j)).collect();
        for inc in &bundle.schedules {
            if !inc.enabled {
                continue;
            }
            let identical = existing_by_id.get(inc.id.as_str()).is_some_and(|cur| {
                cur.enabled
                    && cur.schedule_expr == inc.schedule_expr
                    && cur.prompt == inc.prompt
                    && cur.workspace_id == inc.workspace_id
            });
            if !identical {
                return true;
            }
        }
    }
    // Check newly added or modified app skills.
    if !bundle.app_skills.is_empty() {
        let existing_skills: HashMap<String, String> =
            storage.db_path().parent().map_or_default(|dir| {
                crate::skill_install::list_skill_sources(dir, MAX_APP_SKILLS, MAX_SKILL_MD_BYTES)
                    .into_iter()
                    .collect()
            });
        for skill in &bundle.app_skills {
            if existing_skills.get(&skill.slug) != Some(&skill.skill_md) {
                return true;
            }
        }
    }
    false
}

fn scrub_exported_mcp_server(mut srv: McpServerConfig) -> McpServerConfig {
    if let Ok(mut parsed) = reqwest::Url::parse(srv.url.trim()) {
        if (!parsed.username().is_empty() || parsed.password().is_some())
            && (parsed.set_username("redacted").is_err() || parsed.set_password(None).is_err())
        {
            srv.url.clear();
            return srv;
        }
        if parsed.query().is_some() {
            let pairs: Vec<(String, String)> = parsed
                .query_pairs()
                .filter(|(k, _)| {
                    let lower = k.to_ascii_lowercase();
                    !["key", "token", "secret", "auth", "password", "sig"]
                        .iter()
                        .any(|tok| lower.contains(tok))
                })
                .map(|(k, v)| (k.into_owned(), v.into_owned()))
                .collect();
            parsed.query_pairs_mut().clear().extend_pairs(pairs);
        }
        srv.url = parsed.to_string();
    }
    let mut redact_next = false;
    for arg in &mut srv.args {
        if redact_next {
            "[REDACTED]".clone_into(arg);
            redact_next = false;
            continue;
        }
        let lower = arg.to_ascii_lowercase();
        if lower == "--api-key" || lower == "--token" || lower == "-k" {
            redact_next = true;
        } else if lower.starts_with("--api-key=")
            || lower.starts_with("--token=")
            || lower.contains("bearer ")
        {
            "[REDACTED]".clone_into(arg);
        }
    }
    srv
}

#[cfg(test)]
mod tests {
    use super::*;
    use bistre_protocol::{MoneyMicros, ThreadMode};

    #[test]
    fn v2_bundle_round_trips_all_non_provider_settings_and_excludes_providers()
    -> Result<(), Box<dyn std::error::Error>> {
        let src_dir = tempfile::tempdir()?;
        let src = StorageHandle::open(src_dir.path().join("bistre.sqlite"))?;
        let mut s = src.load_settings()?;
        s.user_display_name = "Alice".to_owned();
        s.active_provider_id = "prov_secret".to_owned();
        s.active_model_id = "secret-model".to_owned();
        src.save_settings(s)?;

        let asst = src.create_assistant(
            "Coder",
            "Rust helper",
            "Write concise Rust.",
            ThreadMode::Act,
            "CD",
        )?;
        src.set_kv_meta(
            format!("{GREETING_KEY_PREFIX}{}", asst.id),
            "Ready to build.".to_owned(),
        )?;
        src.set_kv_meta(
            format!("{ASSISTANT_TOOLS_KV_PREFIX}{}", asst.id),
            serde_json::to_string(&AssistantToolOverrides {
                trust_preset: Some(TrustPreset::GuidedCraft),
                web_search_endpoint: Some("duckduckgo".to_owned()),
                tool_permissions: HashMap::from([("read".to_owned(), "allow".to_owned())]),
                workspace_root: Some("/local/only".to_owned()),
            })?,
        )?;
        for (k, v) in [
            ("settings.ui_prefs", r#"{"enterToSend":false}"#),
            (
                "settings.prompt_presets",
                r#"[{"id":"p1","name":"Brief","body":"Be brief."}]"#,
            ),
            ("agent.web_search", "duckduckgo"),
            ("provider.adv:prov_secret", r#"{"providerTools":true}"#),
        ] {
            src.set_kv_meta(k.to_owned(), v.to_owned())?;
        }
        let _proj = src.save_project(ProjectRecord {
            id: String::new(),
            name: "Bistre".to_owned(),
            folder_path: "/local/repo".to_owned(),
            instructions: "Keep files small.".to_owned(),
            created_at_ms: 0,
        })?;
        let _mem = src.upsert_memory_entry(
            None,
            "global".to_owned(),
            String::new(),
            "style".to_owned(),
            "Plain prose".to_owned(),
            None,
            true,
        )?;
        let _skill = crate::skill_install::install_skill_markdown(
            src_dir.path(),
            "audit",
            "---\nname: audit\ndescription: Checks code\n---\nRun checks.",
        )?;

        let json = export_settings_json(&src)?;
        assert!(
            !json.contains("prov_secret"),
            "provider ids and provider advanced configs must never be exported"
        );
        assert!(
            !json.contains("/local/repo") && !json.contains("/local/only"),
            "device-local workspace folders must not be exported"
        );

        let dst_dir = tempfile::tempdir()?;
        let dst = StorageHandle::open(dst_dir.path().join("bistre.sqlite"))?;
        let mut dst_init = dst.load_settings()?;
        dst_init.active_provider_id = "local_prov".to_owned();
        dst_init.active_model_id = "local_model".to_owned();
        dst.save_settings(dst_init)?;

        let imported = import_settings_json(&dst, &json, true)?;
        assert_eq!(imported.user_display_name, "Alice");
        assert_eq!(imported.active_provider_id, "local_prov");
        assert_eq!(imported.active_model_id, "local_model");

        let dst_assts = dst.list_assistants()?;
        let found = dst_assts
            .iter()
            .find(|a| a.id == asst.id)
            .ok_or("missing")?;
        assert_eq!(found.system_prompt, "Write concise Rust.");
        assert_eq!(
            dst.get_kv_meta(&format!("{GREETING_KEY_PREFIX}{}", asst.id))?
                .as_deref(),
            Some("Ready to build.")
        );
        let ov = crate::assistant_tools::load_assistant_tool_overrides(&dst, &asst.id)?
            .ok_or("assistant tool override missing")?;
        assert_eq!(ov.web_search_endpoint.as_deref(), Some("duckduckgo"));
        assert_eq!(ov.workspace_root, None);
        let projects = dst.list_projects()?;
        assert_eq!(projects.len(), 1);
        let instr = projects.first().map(|p| p.instructions.as_str());
        assert_eq!(instr, Some("Keep files small."));
        assert_eq!(dst.list_memory_entries(None)?.len(), 1);
        assert_eq!(crate::skill_install::list(dst_dir.path()).len(), 1);

        // Reset restores defaults while preserving local active provider selection.
        let reset = reset_user_settings(&dst, dst_dir.path())?;
        assert_eq!(reset.user_display_name, "");
        assert_eq!(reset.active_provider_id, "local_prov");
        assert_eq!(dst.list_projects()?.len(), 0);
        assert_eq!(dst.list_memory_entries(None)?.len(), 0);
        assert_eq!(crate::skill_install::list(dst_dir.path()).len(), 0);
        Ok(())
    }

    #[test]
    fn import_rejects_assistant_override_loosening_without_confirmation()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
        let mut cur = storage.load_settings()?;
        cur.trust_preset = TrustPreset::Strict;
        cur.wallet_daily_ceiling_micros = Some(MoneyMicros::from_micros(5_000_000));
        storage.save_settings(cur.clone())?;

        let bundle = SettingsBundleV2 {
            version: BUNDLE_VERSION,
            settings: cur,
            assistants: vec![ExportedAssistant {
                record: AssistantRecord {
                    id: "custom_1".to_owned(),
                    name: "Loose".to_owned(),
                    role_subtitle: String::new(),
                    system_prompt: String::new(),
                    default_mode: ThreadMode::Act,
                    badge_code: "LO".to_owned(),
                    icon_slug: String::new(),
                    default_provider_id: String::new(),
                    default_model_id: String::new(),
                    temperature_milli: None,
                    max_output_tokens: None,
                    top_p_milli: None,
                    is_builtin: false,
                    created_at_ms: 1,
                },
                opening_message: String::new(),
                tool_overrides: Some(AssistantToolOverrides {
                    trust_preset: Some(TrustPreset::UnchainedSandbox),
                    ..AssistantToolOverrides::default()
                }),
            }],
            ..SettingsBundleV2::default()
        };
        let raw = serde_json::to_string(&bundle)?;
        let res = import_settings_json(&storage, &raw, false);
        let err_key = res.err().map(|e| e.key);
        assert_eq!(err_key, Some(DiagnosticKey::ImportLoosensSafety));
        assert!(import_settings_json(&storage, &raw, true).is_ok());
        Ok(())
    }
}
