//! High-risk settings-bundle confirmation policy (`D1-04`) and MCP export scrubbing.
//!
//! Any import that loosens safety, modifies `ota_feed_url`, introduces or alters prompt/memory/
//! project/web-search/tool-approval/MCP/schedule/skill execution surfaces, or carries
//! `provider.overrides:*` / approval keys requires explicit `allow_loosening = true` confirmation.

use std::collections::HashMap;

use bistre_protocol::{AppSettings, CronJobRecord, MemoryEntryRecord, ProjectRecord, TrustPreset};
use bistre_storage::StorageHandle;
use serde_json::Value;

use crate::catalog::settings_bundle::{
    ExportedAssistant, MAX_APP_SKILLS, MAX_SKILL_MD_BYTES, SettingsBundleV2, read_json_kv,
    read_mcp_servers,
};
use crate::chat_extras::GREETING_KEY_PREFIX;
use crate::mcp::McpServerConfig;
use crate::process_util::is_blocked_overlay_env_key;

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

/// Returns `true` when `incoming` loosens trust preset, relaxes the daily wallet cap, disables
/// `Private requests`, or changes `ota_feed_url` (`D1-04`, `D4-01`).
pub(crate) fn loosens_app_safety(current: &AppSettings, incoming: &AppSettings) -> bool {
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
    let looser_privacy = current.provider_stateless_default && !incoming.provider_stateless_default;
    let ota_changed = incoming.ota_feed_url.trim() != current.ota_feed_url.trim();
    looser_trust || looser_cap || looser_privacy || ota_changed
}

/// Returns `true` when importing `bundle` modifies any high-risk safety or execution surface and
/// therefore requires explicit confirmation (`allow_loosening == true`) (`D1-04`).
pub(crate) fn bundle_requires_confirmation(
    storage: &StorageHandle,
    current: &AppSettings,
    bundle: &SettingsBundleV2,
) -> bool {
    loosens_app_safety(current, &bundle.settings)
        || ui_prefs_enables_high_risk(storage, bundle.ui_prefs.as_ref())
        || tool_permissions_changed_or_loosened(storage, bundle.agent.tool_permissions.as_ref())
        || web_search_changed(
            storage,
            bundle.agent.web_search.as_deref(),
            bundle.agent.web_tools_enabled.as_deref(),
        )
        || assistants_changed(storage, current, &bundle.assistants)
        || projects_changed(storage, &bundle.projects)
        || memories_changed(storage, &bundle.memories)
        || mcp_servers_changed(storage, &bundle.agent.mcp_servers)
        || schedules_changed(storage, &bundle.schedules)
        || skills_changed(storage, bundle)
}

fn contains_high_risk_json_key(val: &Value) -> bool {
    let Some(obj) = val.as_object() else {
        return false;
    };
    obj.keys().any(|k| {
        k.starts_with("provider.overrides:")
            || k.starts_with("provider.adv:")
            || k.starts_with("mcp.")
            || matches!(
                k.as_str(),
                "ota_feed_url"
                    | "agent.web_search"
                    | "agent.trust_preset"
                    | "trust_preset"
                    | "agent.tool_permissions"
                    | "tool_approvals"
                    | "shell_allowlist"
                    | "mcp_servers"
            )
    })
}

fn ui_prefs_enables_high_risk(storage: &StorageHandle, ui_prefs: Option<&Value>) -> bool {
    let Some(prefs) = ui_prefs else {
        return false;
    };
    if contains_high_risk_json_key(prefs) {
        return true;
    }
    let incoming_cu = prefs
        .get("computerUseEnabled")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    if !incoming_cu {
        return false;
    }
    match read_json_kv(storage, "settings.ui_prefs") {
        Ok(val) => !val
            .and_then(|v| v.get("computerUseEnabled").and_then(Value::as_bool))
            .unwrap_or(false),
        Err(_) => true,
    }
}

fn tool_permissions_changed_or_loosened(
    storage: &StorageHandle,
    incoming_val: Option<&Value>,
) -> bool {
    let Some(val) = incoming_val else {
        return false;
    };
    let Ok(current_val) = read_json_kv(storage, "agent.tool_permissions") else {
        return true;
    };
    if current_val.as_ref() != Some(val) {
        return true;
    }
    let current_perms = parse_perm_map(current_val.as_ref());
    let incoming_perms = parse_perm_map(Some(val));
    incoming_perms
        .iter()
        .any(|(k, inc_rank)| *inc_rank > current_perms.get(k).copied().unwrap_or(1))
}

fn web_search_changed(
    storage: &StorageHandle,
    incoming_search: Option<&str>,
    incoming_legacy: Option<&str>,
) -> bool {
    if let Some(ep) = incoming_search {
        let Ok(cur) = storage.get_kv_meta("agent.web_search") else {
            return true;
        };
        if cur.as_deref().map(str::trim) != Some(ep.trim()) {
            return true;
        }
    }
    if let Some(leg) = incoming_legacy {
        let Ok(cur) = storage.get_kv_meta("agent.web_tools_enabled") else {
            return true;
        };
        if cur.as_deref() != Some(leg) {
            return true;
        }
    }
    false
}

fn assistants_changed(
    storage: &StorageHandle,
    current: &AppSettings,
    incoming: &[ExportedAssistant],
) -> bool {
    if incoming.is_empty() {
        return false;
    }
    let Ok(existing_list) = storage.list_assistants() else {
        return true;
    };
    let by_id: HashMap<&str, &bistre_protocol::AssistantRecord> =
        existing_list.iter().map(|a| (a.id.as_str(), a)).collect();
    let Ok(current_perms_val) = read_json_kv(storage, "agent.tool_permissions") else {
        return true;
    };
    let current_perms = parse_perm_map(current_perms_val.as_ref());
    for item in incoming {
        if let Some(ov) = item.tool_overrides.as_ref() {
            if let Some(preset) = ov.trust_preset
                && trust_looseness(preset) > trust_looseness(current.trust_preset)
            {
                return true;
            }
            if ov
                .tool_permissions
                .iter()
                .any(|(k, v)| perm_looseness(v) > current_perms.get(k).copied().unwrap_or(1))
            {
                return true;
            }
        }
        let Some(cur) = by_id.get(item.record.id.as_str()) else {
            return true;
        };
        let cur_greeting = match storage.get_kv_meta(&format!("{GREETING_KEY_PREFIX}{}", cur.id)) {
            Ok(g) => g.unwrap_or_default(),
            Err(_) => return true,
        };
        let Ok(cur_ov) = crate::assistant_tools::load_assistant_tool_overrides(storage, &cur.id)
        else {
            return true;
        };
        if cur.system_prompt != item.record.system_prompt
            || cur.name != item.record.name
            || cur_greeting.trim() != item.opening_message.trim()
            || cur_ov != item.tool_overrides
        {
            return true;
        }
    }
    false
}

fn projects_changed(storage: &StorageHandle, incoming: &[ProjectRecord]) -> bool {
    if incoming.is_empty() {
        return false;
    }
    let Ok(existing) = storage.list_projects() else {
        return true;
    };
    let by_id: HashMap<&str, &ProjectRecord> =
        existing.iter().map(|p| (p.id.as_str(), p)).collect();
    incoming.iter().any(|inc| {
        by_id
            .get(inc.id.as_str())
            .is_none_or(|cur| cur.name != inc.name || cur.instructions != inc.instructions)
    })
}

fn memories_changed(storage: &StorageHandle, incoming: &[MemoryEntryRecord]) -> bool {
    if incoming.is_empty() {
        return false;
    }
    let Ok(existing) = storage.list_memory_entries(None) else {
        return true;
    };
    let by_id: HashMap<&str, &MemoryEntryRecord> =
        existing.iter().map(|m| (m.id.as_str(), m)).collect();
    incoming.iter().any(|inc| {
        by_id.get(inc.id.as_str()).is_none_or(|cur| {
            cur.key != inc.key || cur.content != inc.content || cur.scope != inc.scope
        })
    })
}

fn mcp_servers_changed(storage: &StorageHandle, incoming: &[McpServerConfig]) -> bool {
    if incoming.is_empty() {
        return false;
    }
    let Ok(existing_mcp) = read_mcp_servers(storage) else {
        return true;
    };
    let by_id: HashMap<String, McpServerConfig> = existing_mcp
        .into_iter()
        .map(|s| (s.id.clone(), s))
        .collect();
    incoming.iter().any(|inc| {
        by_id.get(&inc.id).is_none_or(|cur| {
            cur.enabled != inc.enabled
                || cur.transport != inc.transport
                || cur.command != inc.command
                || cur.args != inc.args
                || cur.url != inc.url
                || cur.env != inc.env
        })
    })
}

fn schedules_changed(storage: &StorageHandle, incoming: &[CronJobRecord]) -> bool {
    if incoming.is_empty() {
        return false;
    }
    let Ok(existing_jobs) = storage.list_cron_jobs() else {
        return true;
    };
    let by_id: HashMap<&str, &CronJobRecord> =
        existing_jobs.iter().map(|j| (j.id.as_str(), j)).collect();
    incoming.iter().any(|inc| {
        inc.enabled
            && by_id.get(inc.id.as_str()).is_none_or(|cur| {
                !cur.enabled
                    || cur.schedule_expr != inc.schedule_expr
                    || cur.prompt != inc.prompt
                    || cur.workspace_id != inc.workspace_id
            })
    })
}

fn skills_changed(storage: &StorageHandle, bundle: &SettingsBundleV2) -> bool {
    if bundle.app_skills.is_empty() {
        return false;
    }
    let existing_skills: HashMap<String, String> =
        storage.db_path().parent().map_or_default(|dir| {
            crate::skill_install::list_skill_sources(dir, MAX_APP_SKILLS, MAX_SKILL_MD_BYTES)
                .into_iter()
                .collect()
        });
    bundle
        .app_skills
        .iter()
        .any(|skill| existing_skills.get(&skill.slug) != Some(&skill.skill_md))
}

/// Scrubs credentials from exported MCP server URLs, CLI flags, and `env` overlay maps.
pub(crate) fn scrub_exported_mcp_server(mut srv: McpServerConfig) -> McpServerConfig {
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
                .filter(|(k, _)| !is_sensitive_name(k))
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
    srv.env
        .retain(|k, _| !is_blocked_overlay_env_key(k) && !is_sensitive_name(k));
    srv
}

fn is_sensitive_name(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    [
        "key",
        "token",
        "secret",
        "auth",
        "password",
        "passphrase",
        "sig",
    ]
    .iter()
    .any(|tok| lower.contains(tok))
}
