//! Local workspace-scoped shell command-prefix allowlist persisted in SQLite `kv_meta`.

mod approval_gate;

#[cfg(feature = "desktop-host")]
use std::collections::BTreeMap;
use std::path::Path;
use std::sync::Arc;

#[cfg(feature = "desktop-host")]
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use bistre_storage::StorageHandle;

#[cfg(test)]
pub(crate) use approval_gate::resolve_shell_approval_context;
pub(crate) use approval_gate::{
    ShellApprovalContext, append_approval_feedback, format_rejection_with_feedback,
    register_pending_approval, resolve_shell_approval_context_off_worker,
};

#[cfg(feature = "desktop-host")]
pub(crate) const SHELL_PREFIX_ALLOWLIST_META_KEY: &str = "agent.shell_prefix_allowlist";

#[cfg(feature = "desktop-host")]
const MAX_ALLOWLIST_WORKSPACES: usize = 64;
#[cfg(feature = "desktop-host")]
const MAX_PREFIXES_PER_WORKSPACE: usize = 128;
#[cfg(feature = "desktop-host")]
const MAX_PREFIX_CHARS: usize = 128;

#[cfg(feature = "desktop-host")]
fn canonical_display(path: &Path) -> String {
    bistre_platform::path_policy::canonicalize_or_normalize(path)
        .to_string_lossy()
        .into_owned()
}

#[cfg(feature = "desktop-host")]
#[must_use]
pub(crate) fn normalize_workspace_key(path: &Path) -> String {
    let raw = canonical_display(path);
    let trimmed = raw.trim_end_matches(['/', '\\']);
    let base = if trimmed.is_empty() { &raw } else { trimmed };
    if cfg!(windows) {
        base.to_ascii_lowercase()
    } else {
        base.to_owned()
    }
}

#[cfg(feature = "desktop-host")]
fn sanitize_prefix(raw: &str) -> Option<String> {
    let t = raw.trim();
    (!t.is_empty() && t.len() <= MAX_PREFIX_CHARS && !t.chars().any(char::is_control))
        .then(|| t.to_owned())
}

/// Loads the workspace-scoped shell prefix allowlist from `kv_meta` (fail-closed on corrupt JSON).
#[cfg(feature = "desktop-host")]
#[must_use]
pub(crate) fn load_shell_prefix_allowlist(
    storage: &StorageHandle,
) -> BTreeMap<String, Vec<String>> {
    let raw = match storage.get_kv_meta(SHELL_PREFIX_ALLOWLIST_META_KEY) {
        Ok(Some(v)) if !v.trim().is_empty() => v,
        Ok(_) => return BTreeMap::new(),
        Err(err) => {
            tracing::warn!(%err, "failed to read shell prefix allowlist; failing closed");
            return BTreeMap::new();
        }
    };
    let Ok(parsed) = serde_json::from_str::<BTreeMap<String, Vec<String>>>(&raw) else {
        tracing::warn!("malformed shell prefix allowlist json; failing closed");
        return BTreeMap::new();
    };
    let mut out = BTreeMap::new();
    for (ws, prefixes) in parsed.into_iter().take(MAX_ALLOWLIST_WORKSPACES) {
        let ws_clean = ws.trim();
        if ws_clean.is_empty() {
            continue;
        }
        let mut clean: Vec<String> = prefixes
            .into_iter()
            .filter_map(|p| sanitize_prefix(&p))
            .take(MAX_PREFIXES_PER_WORKSPACE)
            .collect();
        clean.sort();
        clean.dedup();
        if !clean.is_empty() {
            out.insert(ws_clean.to_owned(), clean);
        }
    }
    out
}

/// Returns `true` when `scope_key` is saved in the local allowlist for `workspace_root`.
#[cfg(feature = "desktop-host")]
#[must_use]
pub(crate) fn is_shell_prefix_allowlisted(
    storage: &StorageHandle,
    workspace_root: &Path,
    scope_key: &str,
) -> bool {
    let Some(target_prefix) = sanitize_prefix(scope_key) else {
        return false;
    };
    let target_ws = normalize_workspace_key(workspace_root);
    load_shell_prefix_allowlist(storage)
        .iter()
        .any(|(stored_ws, prefixes)| {
            normalize_workspace_key(Path::new(stored_ws)) == target_ws
                && prefixes.iter().any(|p| p == &target_prefix)
        })
}

/// Persists `scope_key` under `workspace_root` in `kv_meta["agent.shell_prefix_allowlist"]`.
#[cfg(feature = "desktop-host")]
pub(crate) fn save_shell_prefix_allowlist_entry(
    storage: &StorageHandle,
    workspace_root: &Path,
    scope_key: &str,
) -> BistreResult<bool> {
    let Some(clean_prefix) = sanitize_prefix(scope_key) else {
        return Ok(false);
    };
    let target_ws = normalize_workspace_key(workspace_root);
    let mut map = load_shell_prefix_allowlist(storage);
    let ws_key = match map
        .keys()
        .find(|k| normalize_workspace_key(Path::new(k)) == target_ws)
        .cloned()
    {
        Some(k) => k,
        None if map.len() >= MAX_ALLOWLIST_WORKSPACES => return Ok(false),
        None => canonical_display(workspace_root),
    };
    let entry = map.entry(ws_key).or_default();
    if entry.iter().any(|p| p == &clean_prefix) {
        return Ok(true);
    }
    if entry.len() >= MAX_PREFIXES_PER_WORKSPACE {
        return Ok(false);
    }
    entry.push(clean_prefix);
    entry.sort();
    entry.dedup();
    let encoded = serde_json::to_string(&map).map_err(|err| {
        BistreError::with_detail(
            DiagnosticKey::StorageIoError,
            format!("allowlist_encode: {err}"),
        )
    })?;
    storage.set_kv_meta(SHELL_PREFIX_ALLOWLIST_META_KEY.to_owned(), encoded)?;
    Ok(true)
}

/// Persists a saved shell prefix allowlist entry off the Tokio worker via `task_spawn`.
pub(crate) async fn save_shell_prefix_allowlist_off_worker(
    #[cfg(feature = "desktop-host")] storage: &Arc<StorageHandle>,
    #[cfg(not(feature = "desktop-host"))] _storage: &Arc<StorageHandle>,
    #[cfg(feature = "desktop-host")] primary_ws: Option<&Path>,
    #[cfg(not(feature = "desktop-host"))] _primary_ws: Option<&Path>,
    #[cfg(feature = "desktop-host")] eligible_allowlist_prefix: Option<&str>,
    #[cfg(not(feature = "desktop-host"))] _eligible_allowlist_prefix: Option<&str>,
) {
    #[cfg(feature = "desktop-host")]
    if let (Some(ws), Some(prefix)) = (primary_ws, eligible_allowlist_prefix) {
        let storage = Arc::clone(storage);
        let ws = ws.to_path_buf();
        let prefix = prefix.to_owned();
        match crate::task_spawn::spawn_blocking_erased(move || {
            save_shell_prefix_allowlist_entry(&storage, &ws, &prefix)
        })
        .await
        {
            Ok(Ok(_)) => {}
            Ok(Err(err)) => tracing::warn!(%err, "save_shell_prefix_allowlist failed"),
            Err(err) => tracing::warn!(%err, "save_shell_prefix_allowlist blocking task failed"),
        }
    }
}

#[cfg(all(test, feature = "desktop-host"))]
mod tests;

#[cfg(all(test, feature = "desktop-host"))]
#[path = "../tests/proptests/shell_prefix_allowlist_proptest.rs"]
mod proptests;
