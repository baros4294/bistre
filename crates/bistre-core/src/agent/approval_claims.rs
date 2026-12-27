//! Capability claim builders and path/network argument verification for `ToolApprovalBroker`.

use std::collections::BTreeSet;

use bistre_protocol::{
    BistreError, BistreResult, MoneyMicros, NetworkHostScope, ToolScope, TrustPreset,
    VerifiedCapability,
};
use bistre_storage::StorageHandle;
use serde_json::Value;

use crate::agent_tools::{ActiveToolCatalog, ToolPermission};

/// Internal and frozen-manifest turn utility tools that may execute without appearing in
/// `catalog.canonical_schemas` (all workspace/side-effect tools remain fail-closed unless advertised).
const INTERNAL_UTILITY_TOOLS: &[&str] = &[
    "diff",
    "history_search",
    "history_open",
    "goal_complete",
    "task_control",
    "context_prune",
];

pub(super) fn build_tool_scope(catalog: &ActiveToolCatalog) -> ToolScope {
    if catalog.trust_preset == TrustPreset::Off {
        return ToolScope::DenyAll;
    }
    let disabled_mcp: BTreeSet<String> = catalog
        .disabled_mcp_tools
        .iter()
        .map(|(srv, remote)| crate::mcp::sanitize::exposed_mcp_tool_name(&srv.id, remote))
        .collect();
    let is_enabled = |name: &str| {
        crate::agent_tools::resolve_compound_permission(&catalog.permissions, name, &Value::Null)
            != Some(ToolPermission::Off)
    };
    let mut allowed = BTreeSet::new();
    for schema in &catalog.canonical_schemas {
        let name = crate::context_breakdown::schema_name(schema);
        if !name.is_empty() && !disabled_mcp.contains(name) && is_enabled(name) {
            allowed.insert(name.to_owned());
        }
    }
    for exposed in catalog.mcp_dispatch.keys() {
        if !disabled_mcp.contains(exposed) {
            allowed.insert(exposed.clone());
        }
    }
    if !catalog.deferred_mcp_schemas.is_empty() {
        for meta in ["mcp_search", "mcp_schema", "mcp_call"] {
            if is_enabled(meta) {
                allowed.insert(meta.to_owned());
            }
        }
    }
    if (allowed.contains("read") || allowed.contains("glob")) && is_enabled("fs_list") {
        allowed.insert("fs_list".to_owned());
    }
    if (allowed.contains("write") || allowed.contains("edit")) && is_enabled("edit") {
        for legacy in ["fs_write", "fs_multi_edit", "fs_move", "fs_delete"] {
            if is_enabled(legacy) {
                allowed.insert(legacy.to_owned());
            }
        }
    }
    for &util in INTERNAL_UTILITY_TOOLS {
        if is_enabled(util) {
            allowed.insert(util.to_owned());
        }
    }
    if allowed.is_empty() {
        ToolScope::DenyAll
    } else {
        ToolScope::AllowList(allowed)
    }
}

pub(super) fn build_network_hosts(catalog: &ActiveToolCatalog) -> NetworkHostScope {
    if catalog.trust_preset == TrustPreset::Off {
        return NetworkHostScope::DenyAll;
    }
    let web_fetch_allowed = crate::agent_tools::resolve_compound_permission(
        &catalog.permissions,
        "web_fetch",
        &Value::Null,
    ) != Some(ToolPermission::Off);
    if web_fetch_allowed {
        return NetworkHostScope::AnyPublic;
    }
    let mut hosts = Vec::new();
    let web_search_allowed = crate::agent_tools::resolve_compound_permission(
        &catalog.permissions,
        "web_search",
        &Value::Null,
    ) != Some(ToolPermission::Off);
    if web_search_allowed
        && let Some(ep) = catalog.web_search_endpoint.as_deref()
        && let Ok(resolved_url) = crate::web_search::resolve_search_endpoint_url(ep)
        && let Some(host) = NetworkHostScope::extract_url_host(&resolved_url)
    {
        hosts.push(host);
    }
    for (srv, _) in catalog.mcp_dispatch.values() {
        if !srv.url.trim().is_empty()
            && let Some(host) = NetworkHostScope::extract_url_host(&srv.url)
        {
            hosts.push(host);
        }
    }
    NetworkHostScope::allow_hosts(hosts)
}

pub(super) fn compute_remaining_spend_budget(
    storage: &StorageHandle,
    thread_id: &str,
) -> Option<MoneyMicros> {
    let settings = match storage.load_settings() {
        Ok(s) => s,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "settings unreadable while minting capability; failing closed to zero budget"
            );
            return Some(MoneyMicros::ZERO);
        }
    };
    let thread_cap = match crate::provider_prefs::load_thread_spend_limit(storage, thread_id) {
        Ok(cap) => cap,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "thread spend cap unreadable while minting capability; failing closed to zero budget"
            );
            return Some(MoneyMicros::ZERO);
        }
    };
    let mut remaining: Option<MoneyMicros> = None;
    if let Some(daily_cap) = settings.wallet_daily_ceiling_micros {
        let Ok(spent_today) =
            storage.sum_wallet_spend_since_micros(crate::turn_context::utc_day_start_unix_ms())
        else {
            tracing::warn!(
                "daily wallet spend unreadable while minting capability; failing closed to zero budget"
            );
            return Some(MoneyMicros::ZERO);
        };
        let rem = MoneyMicros::from_micros(
            daily_cap
                .as_micros()
                .saturating_sub(spent_today.as_micros())
                .max(0),
        );
        remaining = Some(rem);
    }
    if let Some(chat_cap) = thread_cap {
        let Ok(thread_spent) = storage.thread_spend_micros(thread_id) else {
            tracing::warn!(
                "thread wallet spend unreadable while minting capability; failing closed to zero budget"
            );
            return Some(MoneyMicros::ZERO);
        };
        let rem = MoneyMicros::from_micros(
            chat_cap
                .as_micros()
                .saturating_sub(thread_spent.as_micros())
                .max(0),
        );
        remaining = Some(remaining.map_or(rem, |prev| prev.min(rem)));
    }
    remaining
}

const FILE_PATH_KEYS: &[&str] = &["path", "file_path", "rel_path"];

/// Single source of truth mapping each path-bearing workspace tool to the JSON argument keys
/// resolved for workspace capability verification and multi-root hook enforcement.
pub(crate) const WORKSPACE_TOOL_PATH_KEYS: &[(&str, &[&str])] = &[
    ("read", FILE_PATH_KEYS),
    ("edit", FILE_PATH_KEYS),
    ("write", FILE_PATH_KEYS),
    ("fs_list", FILE_PATH_KEYS),
    ("fs_write", FILE_PATH_KEYS),
    ("fs_multi_edit", FILE_PATH_KEYS),
    ("fs_delete", FILE_PATH_KEYS),
    ("grep", &["subpath"]),
    ("glob", &["pattern"]),
    ("fs_move", &["from", "to"]),
];

/// Returns the argument keys carrying workspace-relative paths for `tool_name`, if any.
#[must_use]
pub(crate) fn workspace_path_keys(tool_name: &str) -> Option<&'static [&'static str]> {
    WORKSPACE_TOOL_PATH_KEYS
        .iter()
        .find_map(|(tool, keys)| (*tool == tool_name).then_some(*keys))
}

pub(super) fn verify_tool_paths(
    verified: VerifiedCapability<'_>,
    tool_name: &str,
    args: &Value,
) -> BistreResult<()> {
    let roots = &verified.claims().workspace_roots;
    if tool_name == "shell" {
        if let Some(primary) = roots.first() {
            verified
                .check_workspace_root(primary)
                .map_err(BistreError::from)?;
        }
        return Ok(());
    }
    if tool_name == "speculative_edit" {
        let Some(primary) = roots.first() else {
            return Err(crate::tool_spill::err_path_denied("no_workspace_bound"));
        };
        verified
            .check_workspace_root(primary)
            .map_err(BistreError::from)?;
        if let Some(ops) = args.get("operations").and_then(Value::as_array) {
            for op in ops {
                if let Some(raw) = op.get("path").and_then(Value::as_str) {
                    let Some((root, rel)) =
                        crate::agent_context::resolve_workspace_path(roots, raw)
                    else {
                        return Err(crate::tool_spill::err_path_denied("no_workspace_bound"));
                    };
                    verified
                        .check_workspace_path(root, rel)
                        .map_err(BistreError::from)?;
                }
            }
        }
        return Ok(());
    }
    let Some(path_keys) = workspace_path_keys(tool_name) else {
        return Ok(());
    };
    if tool_name == "read"
        && args
            .get("path")
            .and_then(Value::as_str)
            .is_some_and(|p| p.trim().starts_with("blob:"))
    {
        return Ok(());
    }
    for key in path_keys {
        if let Some(raw) = args.get(*key).and_then(Value::as_str) {
            let Some((root, rel)) = crate::agent_context::resolve_workspace_path(roots, raw) else {
                return Err(crate::tool_spill::err_path_denied("no_workspace_bound"));
            };
            verified
                .check_workspace_path(root, rel)
                .map_err(BistreError::from)?;
        }
    }
    if roots.is_empty() {
        return Err(crate::tool_spill::err_path_denied("no_workspace_bound"));
    }
    Ok(())
}

pub(super) fn verify_tool_network(
    verified: VerifiedCapability<'_>,
    catalog: &ActiveToolCatalog,
    tool_name: &str,
    args: &Value,
) -> BistreResult<()> {
    if tool_name == "web_fetch"
        && let Some(url) = args.get("url").and_then(Value::as_str)
    {
        verified.check_network_url(url).map_err(BistreError::from)?;
    } else if tool_name == "web_search" {
        let raw_ep = catalog.web_search_endpoint.as_deref().unwrap_or("");
        let resolved_url = crate::web_search::resolve_search_endpoint_url(raw_ep)?;
        verified
            .check_network_url(&resolved_url)
            .map_err(BistreError::from)?;
    } else if let Some((srv, _)) = catalog.mcp_dispatch.get(tool_name)
        && !srv.url.trim().is_empty()
    {
        verified
            .check_network_url(&srv.url)
            .map_err(BistreError::from)?;
    }
    Ok(())
}
