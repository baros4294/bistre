//! Layered hierarchical project rules, user-global instructions, and lazy per-thread nested
//! rule injection for workspace file tools using the open `AGENTS.md` convention.

use std::collections::HashSet;
use std::path::{Path, PathBuf};

use bistre_crypto::fs_confinement::normalize_windows_verbatim;
use bistre_storage::StorageHandle;

use crate::catalog::settings_import_guard::{
    UI_PREF_EXTERNAL_USER_DIRS_ENABLED, read_ui_pref_bool,
};
use crate::tools::secret_paths::is_forbidden_secret_path;
use crate::tools::skills::{
    MAX_INSTRUCTION_READ_BYTES, has_reparse_component, read_confined_utf8_capped,
};

mod inject;

#[cfg(feature = "desktop-host")]
pub(crate) use self::inject::append_lazy_rules_for_tool;
pub(crate) use self::inject::build_static_instructions_block;

/// Deterministic precedence order for root and nested directory instruction files.
pub(crate) const RULE_FILENAMES: &[&str] = &["AGENTS.md", "AGENTS.override.md"];

/// Opt-in external `$HOME` open-standard instruction files checked in deterministic order.
pub(crate) const EXTERNAL_USER_RULE_PATHS: &[&str] = &[".agents/AGENTS.md"];

/// `kv_meta` key enabling opt-in reading of external `$HOME` rule and skill directories.
pub const EXTERNAL_USER_DIRS_META_KEY: &str = "agent.external_user_dirs";
/// `kv_meta` prefix storing per-thread injected nested rule keys (JSON array of strings).
#[cfg(feature = "desktop-host")]
pub(crate) const KV_THREAD_INJECTED_RULES_PREFIX: &str = "rules.thread_injected:";
/// Maximum total bytes of static instructions injected into the frozen system prompt.
pub(crate) const MAX_STATIC_INSTRUCTIONS_BYTES: usize = 16 * 1024;

/// Returns `true` only when the user explicitly opted in to scanning external `$HOME` rule and
/// skill directories (`kv_meta["agent.external_user_dirs"]` = `"1"`/`"true"` or
/// `settings.ui_prefs.externalUserDirsEnabled == true`). Fails closed (`false`) on error.
#[must_use]
pub fn external_user_dirs_enabled(storage: &StorageHandle) -> bool {
    match storage.get_kv_meta(EXTERNAL_USER_DIRS_META_KEY) {
        Ok(Some(raw)) => match raw.trim().to_ascii_lowercase().as_str() {
            "true" | "1" => return true,
            "false" | "0" => return false,
            _ => {}
        },
        Ok(None) => {}
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), "external_user_dirs unreadable");
            return false;
        }
    }
    read_ui_pref_bool(storage, UI_PREF_EXTERNAL_USER_DIRS_ENABLED)
}

/// Resolves the current user's home directory from `HOME` (Unix) or `USERPROFILE` (Windows).
#[must_use]
pub(crate) fn resolve_user_home_dir() -> Option<PathBuf> {
    let val = if cfg!(windows) {
        std::env::var_os("USERPROFILE").or_else(|| std::env::var_os("HOME"))
    } else {
        std::env::var_os("HOME")
    };
    val.filter(|v| !v.is_empty()).map(PathBuf::from)
}

pub(crate) fn normalize_rule_rel(raw: &str) -> String {
    raw.trim()
        .replace('\\', "/")
        .split('/')
        .filter(|s| !s.is_empty() && *s != ".")
        .collect::<Vec<_>>()
        .join("/")
}

fn read_rule_text(canon_root: &Path, rel: &Path) -> Option<String> {
    let (mut text, truncated) =
        read_confined_utf8_capped(canon_root, rel, MAX_INSTRUCTION_READ_BYTES)?;
    if text.trim().is_empty() {
        return None;
    }
    if truncated {
        text.push_str("\n...[truncated]");
    }
    Some(text)
}

/// Discovers user-global instruction files: Bistre's app-managed `<data_dir>/AGENTS.md` by default,
/// plus opt-in external `$HOME/.agents/AGENTS.md` when `include_external` is `true`.
#[must_use]
pub fn discover_user_global_instructions(
    data_dir: Option<&Path>,
    home_dir: Option<&Path>,
    include_external: bool,
) -> Vec<(String, String)> {
    let mut out = Vec::new();
    if let Some(dir) = data_dir
        && let Ok(canon) = std::fs::canonicalize(dir).map(normalize_windows_verbatim)
        && let Some(text) = read_rule_text(&canon, Path::new("AGENTS.md"))
    {
        out.push(("user:AGENTS.md".to_owned(), text));
    }
    if include_external
        && let Some(home) = home_dir
        && let Ok(canon_home) = std::fs::canonicalize(home).map(normalize_windows_verbatim)
    {
        for rel in EXTERNAL_USER_RULE_PATHS {
            let rel_path = Path::new(rel);
            if !has_reparse_component(&canon_home, rel_path)
                && let Some(text) = read_rule_text(&canon_home, rel_path)
            {
                out.push((format!("user:{rel}"), text));
            }
        }
    }
    out
}

/// Discovers static workspace root instruction files in deterministic precedence order:
/// `AGENTS.md` and `AGENTS.override.md`.
#[must_use]
pub fn discover_workspace_static_instructions(workspace_root: &Path) -> Vec<(PathBuf, String)> {
    let Ok(canon_root) = std::fs::canonicalize(workspace_root).map(normalize_windows_verbatim)
    else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for name in RULE_FILENAMES {
        if let Some(text) = read_rule_text(&canon_root, Path::new(name)) {
            out.push((workspace_root.join(name), text));
        }
    }
    out
}

/// Discovers nested ancestor directory rule files (`AGENTS.md`, `AGENTS.override.md`)
/// matching `touched_paths`.
#[must_use]
pub fn discover_nested_and_scoped_rules(
    workspace_root: &Path,
    touched_paths: &[String],
) -> Vec<(String, String)> {
    let Ok(canon_root) = std::fs::canonicalize(workspace_root).map(normalize_windows_verbatim)
    else {
        return Vec::new();
    };
    let (mut seen, mut seen_dirs) = (HashSet::new(), HashSet::new());
    let (mut out, mut ancestor_dirs) = (Vec::new(), Vec::new());

    for raw in touched_paths {
        let clean = normalize_rule_rel(raw);
        if clean.is_empty() || is_forbidden_secret_path(&clean) {
            continue;
        }
        let segments: Vec<&str> = clean.split('/').collect();
        let is_dir = !has_reparse_component(&canon_root, Path::new(&clean))
            && std::fs::symlink_metadata(canon_root.join(&clean)).is_ok_and(|m| m.is_dir());
        let depth = if is_dir {
            segments.len()
        } else {
            segments.len().saturating_sub(1)
        };
        for end in 1..=depth {
            if let Some(slice) = segments.get(..end) {
                let dir_rel = slice.join("/");
                if seen_dirs.insert(dir_rel.clone()) {
                    ancestor_dirs.push(dir_rel);
                }
            }
        }
    }

    for dir_rel in &ancestor_dirs {
        for name in RULE_FILENAMES {
            let rel_str = format!("{dir_rel}/{name}");
            if seen.insert(rel_str.clone())
                && let Some(text) = read_rule_text(&canon_root, Path::new(&rel_str))
            {
                out.push((rel_str, text));
            }
        }
    }
    out
}

#[cfg(test)]
mod tests;
