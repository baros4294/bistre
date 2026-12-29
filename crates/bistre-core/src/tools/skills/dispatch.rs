//! Disabled-skill state persistence, prompt skills index rendering, and `skill_load` dispatch.

use std::collections::HashSet;
use std::path::Path;
#[cfg(feature = "desktop-host")]
use std::path::PathBuf;

use bistre_protocol::BistreResult;

#[cfg(feature = "desktop-host")]
use super::discovery::discover_all_skills_entries;
use super::discovery::discover_skills_for_thread;
#[cfg(feature = "desktop-host")]
use super::frontmatter::{
    MAX_SKILL_DESCRIPTION_BYTES, MAX_SKILL_NAME_BYTES, sanitize_frontmatter_field,
};
#[cfg(feature = "desktop-host")]
use super::fs::load_skill_body;

/// Maximum raw byte budget of the assembled workspace skills index body.
#[cfg(feature = "desktop-host")]
const MAX_SKILLS_INDEX_BYTES: usize = 16 * 1024;
const DISABLED_SKILLS_KV_PREFIX: &str = "skills.disabled:";

fn disabled_skills_kv_key(thread_id: Option<&str>) -> String {
    match thread_id {
        Some(tid) if !tid.trim().is_empty() => format!("{DISABLED_SKILLS_KV_PREFIX}{}", tid.trim()),
        _ => format!("{DISABLED_SKILLS_KV_PREFIX}global"),
    }
}

fn load_disabled_skill_slugs(
    storage: &bistre_storage::StorageHandle,
    thread_id: Option<&str>,
) -> HashSet<String> {
    let key = disabled_skills_kv_key(thread_id);
    let raw = match storage.get_kv_meta(&key) {
        Ok(Some(raw)) => raw,
        Ok(None) => return HashSet::new(),
        Err(err) => {
            tracing::warn!(key = %key, error = %err, "skills_disabled_kv_read_failed");
            return HashSet::new();
        }
    };
    match serde_json::from_str::<HashSet<String>>(&raw) {
        Ok(set) => set,
        Err(err) => {
            tracing::warn!(key = %key, error = %err, "skills_disabled_kv_parse_failed");
            HashSet::new()
        }
    }
}

#[cfg(feature = "desktop-host")]
fn load_effective_disabled_skill_slugs(
    storage: &bistre_storage::StorageHandle,
    thread_id: Option<&str>,
) -> HashSet<String> {
    let mut disabled = load_disabled_skill_slugs(storage, None);
    if let Some(tid) = thread_id.map(str::trim).filter(|s| !s.is_empty()) {
        disabled.extend(load_disabled_skill_slugs(storage, Some(tid)));
    }
    disabled
}

#[cfg(feature = "desktop-host")]
fn is_skill_disabled(disabled: &HashSet<String>, name: &str) -> bool {
    disabled.iter().any(|slug| slug.eq_ignore_ascii_case(name))
}

/// Builds the prompt index section listing discovered markdown skills across workspace + user folders.
#[cfg(feature = "desktop-host")]
pub(crate) fn build_skills_index_section(
    storage: &bistre_storage::StorageHandle,
    workspace_roots: &[PathBuf],
    thread_id: Option<&str>,
) -> String {
    let disabled = load_effective_disabled_skill_slugs(storage, thread_id);
    let entries: Vec<_> = discover_all_skills_entries(storage, workspace_roots)
        .into_iter()
        .filter(|e| !is_skill_disabled(&disabled, &e.name))
        .collect();
    if entries.is_empty() {
        return String::new();
    }
    let mut list = String::new();
    for entry in entries.into_iter().take(48) {
        let name = sanitize_frontmatter_field(&entry.name, MAX_SKILL_NAME_BYTES);
        let desc = sanitize_frontmatter_field(&entry.description, MAX_SKILL_DESCRIPTION_BYTES);
        if name.is_empty() {
            continue;
        }
        list.push_str("- ");
        list.push_str(&name);
        if !desc.is_empty() {
            list.push_str(": ");
            list.push_str(&desc);
        }
        list.push('\n');
    }
    if list.is_empty() {
        return String::new();
    }
    let wrapped = crate::tools::untrusted::wrap_untrusted_bounded(
        "skills_index",
        list.trim_end(),
        MAX_SKILLS_INDEX_BYTES,
    );
    format!(
        "[Available workspace skills]\nCall `skill_load(name)` when a skill applies:\n{wrapped}"
    )
}

#[cfg(feature = "desktop-host")]
fn parse_skill_load_requested(args: &serde_json::Value) -> BistreResult<String> {
    let obj = args
        .as_object()
        .ok_or_else(|| crate::tool_spill::err_invalid("missing_skill_name"))?;
    let mut chosen: Option<&str> = None;
    for key in ["slug", "name", "skill", "path"] {
        match obj.get(key) {
            None | Some(serde_json::Value::Null) => {}
            Some(serde_json::Value::String(s)) => {
                if chosen.is_none() {
                    chosen = Some(s.as_str());
                }
            }
            Some(_) => return Err(crate::tool_spill::err_invalid("missing_skill_name")),
        }
    }
    chosen
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .ok_or_else(|| crate::tool_spill::err_invalid("missing_skill_name"))
}

/// Dispatches `skill_load` against workspace and user-global markdown skill folders,
/// wrapping the returned skill body in a randomized-nonce `wrap_untrusted` envelope.
#[cfg(feature = "desktop-host")]
pub(crate) fn dispatch_skill_load(
    storage: &bistre_storage::StorageHandle,
    workspace_roots: &[PathBuf],
    thread_id: Option<&str>,
    args: &serde_json::Value,
) -> BistreResult<crate::ToolExecutionOutput> {
    let requested = parse_skill_load_requested(args)?;

    let entries = discover_all_skills_entries(storage, workspace_roots);
    let found = entries
        .into_iter()
        .find(|e| e.name.eq_ignore_ascii_case(&requested) || e.path == requested)
        .ok_or_else(|| crate::tool_spill::err_not_found("skill_not_found"))?;

    let disabled = load_effective_disabled_skill_slugs(storage, thread_id);
    if is_skill_disabled(&disabled, &found.name) {
        return Err(crate::tool_spill::err_tier("skill_disabled"));
    }

    let skill_path = PathBuf::from(&found.path);
    let body = workspace_roots
        .iter()
        .find_map(|root| match load_skill_body(root, &skill_path) {
            Ok(text) => Some(text),
            Err(_) => None,
        })
        .or_else(|| {
            let parent = skill_path.parent()?.parent()?;
            match load_skill_body(parent, &skill_path) {
                Ok(text) => Some(text),
                Err(_) => None,
            }
        })
        .ok_or_else(|| crate::tool_spill::err_not_found("skill_read"))?;

    Ok(crate::ToolExecutionOutput::simple(
        "skill_load",
        bistre_protocol::ToolRiskTier::Tier1ReversibleEdit,
        true,
        format!("loaded skill {}", found.name),
        crate::tools::untrusted::wrap_untrusted(&format!("skill:{}", found.name), &body),
    ))
}

/// Lists discovered markdown skills with their enabled state for Settings / IPC.
pub(crate) fn list_skills_state_entries(
    storage: &bistre_storage::StorageHandle,
    data_dir: &Path,
    thread_id: Option<&str>,
) -> Vec<bistre_protocol::SkillStateEntry> {
    let disabled_global = load_disabled_skill_slugs(storage, None);
    let disabled_thread = thread_id.map_or_else(HashSet::new, |tid| {
        load_disabled_skill_slugs(storage, Some(tid))
    });
    discover_skills_for_thread(storage, data_dir, thread_id)
        .into_iter()
        .map(|entry| {
            let enabled_global = !disabled_global.contains(&entry.name);
            let enabled_thread = thread_id.map(|_| !disabled_thread.contains(&entry.name));
            let effective_enabled = enabled_global && enabled_thread.unwrap_or(true);
            bistre_protocol::SkillStateEntry {
                slug: entry.name.clone(),
                name: entry.name,
                description: entry.description,
                source: "markdown".to_owned(),
                enabled_global,
                enabled_thread,
                effective_enabled,
                loaded: false,
                not_sent: !effective_enabled,
                read_only: false,
                disable_model_invocation: false,
            }
        })
        .collect()
}

/// Toggles enabled state for a skill slug in `kv_meta`.
pub(crate) fn set_skill_enabled_state(
    storage: &bistre_storage::StorageHandle,
    slug: &str,
    enabled: bool,
    thread_id: Option<&str>,
) -> BistreResult<bistre_protocol::SkillStateEntry> {
    let clean = slug.trim();
    if clean.is_empty() {
        return Err(crate::tool_spill::err_invalid("empty_skill_slug"));
    }
    let key = disabled_skills_kv_key(thread_id);
    let mut disabled = load_disabled_skill_slugs(storage, thread_id);
    if enabled {
        disabled.remove(clean);
    } else {
        disabled.insert(clean.to_owned());
    }
    let encoded = serde_json::to_string(&disabled)
        .map_err(|_| crate::tool_spill::err_internal("skill_state_encode"))?;
    storage.set_kv_meta(key, encoded)?;
    Ok(bistre_protocol::SkillStateEntry {
        slug: clean.to_owned(),
        name: clean.to_owned(),
        description: String::new(),
        source: "markdown".to_owned(),
        enabled_global: if thread_id.is_none() { enabled } else { true },
        enabled_thread: thread_id.map(|_| enabled),
        effective_enabled: enabled,
        loaded: false,
        not_sent: !enabled,
        read_only: false,
        disable_model_invocation: false,
    })
}
