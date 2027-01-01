//! High-risk settings-bundle confirmation policy (`D1-04`) and MCP export scrubbing.
//!
//! Any import that loosens safety, modifies `ota_feed_url`, introduces or alters prompt/memory/
//! project/web-search/tool-approval/MCP/schedule execution surfaces, or carries
//! `provider.overrides:*` / approval keys requires explicit `allow_loosening = true` confirmation.

use std::collections::HashMap;

use bistre_protocol::{
    AppSettings, CronJobRecord, MemoryEntryRecord, TrustPreset, UnattendedPolicy,
};
use bistre_storage::StorageHandle;

use crate::catalog::settings_bundle::{
    ExportedAssistant, RawJson, SettingsBundleV2, extract_ui_pref_bool, parse_perm_string_map,
    read_json_kv, read_mcp_servers, scan_ui_prefs_risk,
};
use crate::chat_extras::GREETING_KEY_PREFIX;
use crate::mcp::McpServerConfig;
use bistre_platform::process_util::is_blocked_overlay_env_key;

const fn trust_looseness(preset: TrustPreset) -> u8 {
    match preset {
        TrustPreset::Off => 0,
        TrustPreset::Strict => 1,
        TrustPreset::GuidedCraft => 2,
        TrustPreset::UnchainedSandbox => 3,
    }
}

const fn unattended_looseness(policy: UnattendedPolicy) -> u8 {
    match policy {
        UnattendedPolicy::DenyTier2AndContinue => 0,
        UnattendedPolicy::PauseAndNotify => 1,
        UnattendedPolicy::SandboxWorktreeAuto => 2,
    }
}

fn perm_looseness(raw: &str) -> u8 {
    match raw.trim().to_ascii_lowercase().as_str() {
        "off" | "deny" | "disabled" => 0,
        "allow" | "auto" | "on" => 2,
        _ => 1,
    }
}

fn parse_perm_map(val: Option<&RawJson>) -> HashMap<String, u8> {
    let Some(raw) = val else {
        return HashMap::new();
    };
    parse_perm_string_map(raw.get())
        .into_iter()
        .map(|(k, v)| (k, perm_looseness(&v)))
        .collect()
}

/// Returns `true` when `incoming` loosens trust preset, relaxes the daily wallet cap, disables
/// `Private requests`, changes `ota_feed_url`, loosens `unattended_policy`, or enables
/// `termux_bridge_enabled` (`D1-04`, `D4-01`).
pub(crate) fn loosens_app_safety(current: &AppSettings, incoming: &AppSettings) -> bool {
    let looser_cap = match (
        current.wallet_daily_ceiling_micros,
        incoming.wallet_daily_ceiling_micros,
    ) {
        (Some(_), None) => true,
        (Some(cur), Some(new)) => new > cur,
        (None, _) => false,
    };
    trust_looseness(incoming.trust_preset) > trust_looseness(current.trust_preset)
        || looser_cap
        || (current.provider_stateless_default && !incoming.provider_stateless_default)
        || incoming.ota_feed_url.trim() != current.ota_feed_url.trim()
        || unattended_looseness(incoming.unattended_policy)
            > unattended_looseness(current.unattended_policy)
        || (!current.termux_bridge_enabled && incoming.termux_bridge_enabled)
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
        || web_search_changed(storage, bundle.agent.web_search.as_deref())
        || assistants_changed(storage, current, &bundle.assistants)
        || memories_changed(storage, &bundle.memories)
        || mcp_servers_changed(storage, &bundle.agent.mcp_servers)
        || schedules_changed(storage, &bundle.schedules)
}

pub(crate) fn is_high_risk_json_key(k: &str) -> bool {
    k.starts_with("provider.overrides:")
        || k.starts_with("provider.adv:")
        || k.starts_with("mcp.")
        || matches!(
            k,
            "ota_feed_url"
                | "agent.web_search"
                | "agent.trust_preset"
                | "trust_preset"
                | "agent.tool_permissions"
                | "tool_approvals"
                | "shell_allowlist"
                | "mcp_servers"
                | "unattended_policy"
                | "termux_bridge_enabled"
        )
}

/// `ui_prefs` boolean flag key enabling desktop/phone computer-use automation.
pub(crate) const UI_PREF_COMPUTER_USE_ENABLED: &str = "computerUseEnabled";
/// `ui_prefs` boolean flag key enabling external `$HOME` rule and skill discovery.
pub(crate) const UI_PREF_EXTERNAL_USER_DIRS_ENABLED: &str = "externalUserDirsEnabled";

/// Declarative registry of high-risk `settings.ui_prefs` privilege flags that require explicit
/// confirmation whenever an import transitions any flag from disabled/unreadable to enabled.
pub(crate) const HIGH_RISK_UI_PREF_FLAGS: &[&str] = &[
    UI_PREF_COMPUTER_USE_ENABLED,
    UI_PREF_EXTERNAL_USER_DIRS_ENABLED,
];

/// Reads a boolean flag from `kv_meta["settings.ui_prefs"]`, failing closed (`false`) on
/// missing, unreadable, or malformed JSON.
pub(crate) fn read_ui_pref_bool(storage: &StorageHandle, flag_key: &str) -> bool {
    let raw = match storage.get_kv_meta("settings.ui_prefs") {
        Ok(Some(raw)) if !raw.trim().is_empty() => raw,
        Ok(_) => return false,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                pref = flag_key,
                "ui_prefs unreadable"
            );
            return false;
        }
    };
    match extract_ui_pref_bool(&raw, flag_key) {
        Ok(flag) => flag,
        Err(err) => {
            tracing::warn!(%err, pref = flag_key, "ui_prefs json unreadable");
            false
        }
    }
}

fn ui_prefs_enables_high_risk(storage: &StorageHandle, ui_prefs: Option<&RawJson>) -> bool {
    let Some(prefs) = ui_prefs else {
        return false;
    };
    let incoming = scan_ui_prefs_risk(prefs.get(), is_high_risk_json_key);
    if incoming.has_high_risk_key {
        return true;
    }
    if incoming.enabled_flags.is_empty() {
        return false;
    }
    match read_json_kv(storage, "settings.ui_prefs") {
        Ok(current_raw) => {
            let current = current_raw
                .as_ref()
                .map(|r| scan_ui_prefs_risk(r.get(), |_| false));
            incoming.enabled_flags.iter().any(|flag| {
                !current
                    .as_ref()
                    .is_some_and(|c| c.enabled_flags.contains(flag))
            })
        }
        Err(_) => true,
    }
}

fn tool_permissions_changed_or_loosened(
    storage: &StorageHandle,
    incoming_val: Option<&RawJson>,
) -> bool {
    let Some(val) = incoming_val else {
        return false;
    };
    let Ok(current_val) = read_json_kv(storage, "agent.tool_permissions") else {
        return true;
    };
    let Some(cur) = current_val else {
        return true;
    };
    if cur.get().trim() == val.get().trim() {
        return false;
    }
    crate::catalog::settings_bundle::raw_string_maps_differ(cur.get(), val.get())
}

fn web_search_changed(storage: &StorageHandle, incoming_search: Option<&str>) -> bool {
    let Some(ep) = incoming_search else {
        return false;
    };
    storage
        .get_kv_meta("agent.web_search")
        .map_or(true, |cur| cur.as_deref().map(str::trim) != Some(ep.trim()))
}

fn assistants_changed(
    storage: &StorageHandle,
    current: &AppSettings,
    incoming: &[ExportedAssistant],
) -> bool {
    if incoming.is_empty() {
        return false;
    }
    let Ok(current_perms_val) = read_json_kv(storage, "agent.tool_permissions") else {
        return true;
    };
    let current_perms = parse_perm_map(current_perms_val.as_ref());
    collection_changed(
        incoming,
        storage.list_assistants(),
        |a| a.id.trim(),
        |item| item.record.id.trim(),
        |cur, item| {
            let loosens_ov = item.tool_overrides.as_ref().is_some_and(|ov| {
                ov.trust_preset
                    .is_some_and(|p| trust_looseness(p) > trust_looseness(current.trust_preset))
                    || ov.tool_permissions.iter().any(|(k, v)| {
                        perm_looseness(v) > current_perms.get(k).copied().unwrap_or(1)
                    })
            });
            let (Ok(greeting), Ok(cur_ov)) = (
                storage.get_kv_meta(&format!("{GREETING_KEY_PREFIX}{}", cur.id)),
                crate::assistant_tools::load_assistant_tool_overrides(storage, &cur.id),
            ) else {
                return true;
            };
            loosens_ov
                || cur.system_prompt.trim() != item.record.system_prompt.trim()
                || cur.name.trim() != item.record.name.trim()
                || cur.default_mode != item.record.default_mode
                || cur.default_provider_id.trim() != item.record.default_provider_id.trim()
                || cur.default_model_id.trim() != item.record.default_model_id.trim()
                || greeting.unwrap_or_default().trim() != item.opening_message.trim()
                || cur_ov != item.tool_overrides
        },
    )
}

fn collection_changed<E, I>(
    incoming: &[I],
    existing: bistre_protocol::BistreResult<Vec<E>>,
    existing_id: impl Fn(&E) -> &str,
    incoming_id: impl Fn(&I) -> &str,
    changed: impl Fn(&E, &I) -> bool,
) -> bool {
    if incoming.is_empty() {
        return false;
    }
    let existing = match existing {
        Ok(list) => list,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "fail-closed settings import diff check"
            );
            return true;
        }
    };
    let by_id: HashMap<&str, &E> = existing.iter().map(|x| (existing_id(x), x)).collect();
    incoming.iter().any(|inc| {
        by_id
            .get(incoming_id(inc))
            .is_none_or(|cur| changed(cur, inc))
    })
}

fn memories_changed(storage: &StorageHandle, incoming: &[MemoryEntryRecord]) -> bool {
    collection_changed(
        incoming,
        storage.list_memory_entries(None),
        |m| m.id.trim(),
        |m| m.id.trim(),
        |c, inc| {
            c.key.trim() != inc.key.trim()
                || c.content != inc.content
                || c.scope != inc.scope
                || c.scope_id.trim() != inc.scope_id.trim()
                || c.pinned != inc.pinned
        },
    )
}

fn mcp_servers_changed(storage: &StorageHandle, incoming: &[McpServerConfig]) -> bool {
    collection_changed(
        incoming,
        read_mcp_servers(storage),
        |s| s.id.as_str(),
        |s| s.id.as_str(),
        |c, inc| {
            c.enabled != inc.enabled
                || c.transport != inc.transport
                || c.command != inc.command
                || c.args != inc.args
                || c.url != inc.url
                || c.env != inc.env
                || c.env_secret_keys != inc.env_secret_keys
                || c.auth_mode != inc.auth_mode
        },
    )
}

fn schedules_changed(storage: &StorageHandle, incoming: &[CronJobRecord]) -> bool {
    collection_changed(
        incoming,
        storage.list_cron_jobs(),
        |j| j.id.trim(),
        |j| j.id.trim(),
        |c, inc| {
            (!c.enabled && inc.enabled)
                || c.schedule_expr != inc.schedule_expr
                || c.prompt != inc.prompt
                || c.workspace_id != inc.workspace_id
                || c.assistant_id != inc.assistant_id
                || c.mode != inc.mode
                || c.unattended_policy != inc.unattended_policy
                || c.use_worktree != inc.use_worktree
        },
    )
}

/// Scrubs credentials from exported MCP server URLs, CLI flags, and `env` overlay maps.
pub(crate) fn scrub_exported_mcp_server(mut srv: McpServerConfig) -> McpServerConfig {
    if let Ok(mut parsed) = bistre_protocol::url_parse::Url::parse(srv.url.trim()) {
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

#[cfg(test)]
#[path = "settings_import_proptest_tests.rs"]
mod proptests;
