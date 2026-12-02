//! Per-assistant tool and agent overrides stored in `kv_meta["assistant.tools:<assistantId>"]`.
//!
//! When an assistant has no override entry (or a field is `None`), global settings apply.
//! Corrupt JSON fails closed so callers restrict execution to Tier-0 read-only tools.

use std::collections::HashMap;
use std::path::PathBuf;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, TrustPreset};
use bistre_storage::StorageHandle;
use serde::{Deserialize, Serialize};

/// `kv_meta` key prefix for per-assistant tool and agent overrides (`<prefix><assistant_id>`).
pub(crate) const ASSISTANT_TOOLS_KV_PREFIX: &str = "assistant.tools:";

/// Maximum serialized byte size accepted for one assistant's tool override JSON.
pub(crate) const MAX_ASSISTANT_TOOLS_BYTES: usize = 16 * 1024;

/// Optional per-assistant overrides overlaid onto global tool settings.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub(crate) struct AssistantToolOverrides {
    /// Override global `TrustPreset` (`None` inherits global).
    pub trust_preset: Option<TrustPreset>,
    /// Override global web search (`None` inherits global, `Some("")` disables, `Some("duckduckgo"|url)` enables).
    pub web_search_endpoint: Option<String>,
    /// Per-tool permission overrides (`tool_name -> "allow" | "ask" | "off"`), overlaid on global map.
    pub tool_permissions: HashMap<String, String>,
    /// Optional workspace folder override (`None` inherits global unless a project folder is bound).
    pub workspace_root: Option<String>,
}

impl AssistantToolOverrides {
    /// Returns `true` when every override field inherits global defaults.
    pub(crate) fn is_empty(&self) -> bool {
        self.trust_preset.is_none()
            && self.web_search_endpoint.is_none()
            && self.tool_permissions.is_empty()
            && self
                .workspace_root
                .as_deref()
                .is_none_or(|p| p.trim().is_empty())
    }
}

/// Rejects empty paths and Windows UNC paths (`\\server\share` or `//server/share`).
pub(crate) fn sanitize_workspace_root(raw: Option<&str>) -> Option<PathBuf> {
    let clean = raw?.trim();
    if clean.is_empty() || clean.starts_with(r"\\") || clean.starts_with("//") {
        return None;
    }
    Some(PathBuf::from(clean))
}

/// Loads overrides for `assistant_id`. Corrupt JSON fails closed with `ToolApprovalRequired`.
pub(crate) fn load_assistant_tool_overrides(
    storage: &StorageHandle,
    assistant_id: &str,
) -> BistreResult<Option<AssistantToolOverrides>> {
    let clean_id = assistant_id.trim();
    if clean_id.is_empty() {
        return Ok(None);
    }
    let key = format!("{ASSISTANT_TOOLS_KV_PREFIX}{clean_id}");
    let Some(raw) = storage.get_kv_meta(&key)? else {
        return Ok(None);
    };
    if raw.trim().is_empty() {
        return Ok(None);
    }
    if raw.len() > MAX_ASSISTANT_TOOLS_BYTES {
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolApprovalRequired,
            "assistant_tool_overrides_too_large",
        ));
    }
    let parsed = serde_json::from_str::<AssistantToolOverrides>(&raw).map_err(|_| {
        BistreError::with_detail(
            DiagnosticKey::ToolApprovalRequired,
            "assistant_tool_overrides_unreadable",
        )
    })?;
    Ok((!parsed.is_empty()).then_some(parsed))
}

/// Loads overrides for the assistant bound to `thread_id`, if any.
pub(crate) fn load_thread_assistant_overrides(
    storage: &StorageHandle,
    thread_id: Option<&str>,
) -> BistreResult<Option<AssistantToolOverrides>> {
    let Some(tid) = thread_id else {
        return Ok(None);
    };
    let Some(thread) = storage.get_thread(tid)? else {
        return Ok(None);
    };
    load_assistant_tool_overrides(storage, &thread.assistant_id)
}

#[cfg(test)]
mod tests {
    use super::*;
    use bistre_storage::StorageHandle;

    #[test]
    fn corrupt_override_json_fails_closed() -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("bistre.sqlite3"))?;
        storage.set_kv_meta(
            format!("{ASSISTANT_TOOLS_KV_PREFIX}a1"),
            "{not valid json".to_owned(),
        )?;
        let Err(err) = load_assistant_tool_overrides(&storage, "a1") else {
            return Err("expected corrupt override JSON to fail closed".into());
        };
        assert_eq!(err.key, DiagnosticKey::ToolApprovalRequired);
        assert_eq!(
            err.detail_code.as_deref(),
            Some("assistant_tool_overrides_unreadable")
        );
        Ok(())
    }

    #[test]
    fn unc_workspace_root_is_rejected() {
        assert_eq!(sanitize_workspace_root(Some(r"\\server\share")), None);
        assert_eq!(sanitize_workspace_root(Some("//server/share")), None);
        assert_eq!(sanitize_workspace_root(Some("   ")), None);
        assert_eq!(
            sanitize_workspace_root(Some("/tmp/project")),
            Some(PathBuf::from("/tmp/project"))
        );
    }

    #[test]
    fn assistant_overrides_supersede_global_trust_and_web_search()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("bistre.sqlite3"))?;
        let mut settings = storage.load_settings()?;
        settings.trust_preset = TrustPreset::Off;
        storage.save_settings(settings)?;
        storage.set_kv_meta("agent.web_search".to_owned(), String::new())?;

        let asst = storage.create_assistant(
            "Researcher",
            "",
            "",
            bistre_protocol::ThreadMode::Chat,
            "RS",
        )?;
        let thread = storage.create_thread(
            None,
            "Test",
            bistre_protocol::ThreadMode::Chat,
            None,
            Some(&asst.id),
        )?;
        storage.set_kv_meta(
            format!("{ASSISTANT_TOOLS_KV_PREFIX}{}", asst.id),
            serde_json::to_string(&AssistantToolOverrides {
                trust_preset: Some(TrustPreset::UnchainedSandbox),
                web_search_endpoint: Some("duckduckgo".to_owned()),
                tool_permissions: HashMap::from([("read".to_owned(), "allow".to_owned())]),
                workspace_root: None,
            })?,
        )?;

        let catalog = crate::agent_tools::resolve_active_tool_catalog(
            &storage,
            Some(&thread.id),
            bistre_protocol::ThreadMode::Chat,
        )?;
        assert_eq!(catalog.trust_preset, TrustPreset::UnchainedSandbox);
        assert_eq!(catalog.web_search_endpoint.as_deref(), Some("duckduckgo"));
        assert!(
            catalog
                .canonical_schemas
                .iter()
                .any(|s| s.get("name").and_then(serde_json::Value::as_str) == Some("web_search"))
        );
        Ok(())
    }
}
