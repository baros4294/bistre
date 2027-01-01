//! Agent workspace context injection (`AGENTS.md` / `CLAUDE.md`, skills index, saved memory),
//! multiple workspace roots, web-search endpoint resolution, and harness tools (`skill_load`,
//! `agent_memory`).

mod tools;

use std::borrow::Cow;
use std::path::{Path, PathBuf};

use bistre_protocol::{BistreResult, DiagnosticKey, ThreadMode, TrustPreset};
use bistre_storage::{MemoryAccessScope, StorageHandle};
use serde::Deserialize;
use serde_json::value::RawValue;

#[cfg(feature = "desktop-host")]
use crate::skills;

pub(crate) use crate::agent::prefix::{saved_memory_delta_section, snapshot_saved_memory_entries};
#[cfg(not(feature = "desktop-host"))]
pub(crate) use tools::run_workspace_file_tool_unsupported;
#[cfg(feature = "desktop-host")]
pub(crate) use tools::{WorkspaceToolRun, run_workspace_file_tool, skill_load_schema};
pub(crate) use tools::{
    agent_memory_schema, opt_usize, req_str, resolve_thread_workspace, run_agent_memory,
};

const MAX_SAVED_MEMORY_BYTES: usize = 8 * 1024;

#[derive(Deserialize)]
#[serde(transparent)]
struct BorrowedStr<'a>(#[serde(borrow)] Cow<'a, str>);

struct WorkspaceFoldersSeq(Vec<String>);

impl<'de> Deserialize<'de> for WorkspaceFoldersSeq {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct FoldersVisitor;
        impl<'de> serde::de::Visitor<'de> for FoldersVisitor {
            type Value = WorkspaceFoldersSeq;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a JSON array of workspace folder paths")
            }
            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                let mut items = Vec::new();
                while let Some(raw_item) = seq.next_element::<&RawValue>()? {
                    let s = raw_item.get().trim();
                    if s.starts_with('"')
                        && let Ok(val) = serde_json::from_str::<BorrowedStr<'_>>(s)
                    {
                        items.push(val.0.into_owned());
                    }
                }
                Ok(WorkspaceFoldersSeq(items))
            }
        }
        deserializer.deserialize_seq(FoldersVisitor)
    }
}

/// Loads all configured workspace roots (`agent.workspace_folders`, ensuring `agent.workspace_root`
/// is first when set). Deduplicates by path string.
pub(crate) fn load_workspace_roots(storage: &StorageHandle) -> Vec<PathBuf> {
    let mut roots: Vec<PathBuf> = Vec::new();
    let mut push_unique = |raw: &str| {
        let clean = raw.trim();
        if clean.is_empty() || bistre_platform::net::is_windows_unc_path(clean) {
            return;
        }
        let pb = PathBuf::from(clean);
        if !roots.iter().any(|r| r == &pb) {
            roots.push(pb);
        }
    };
    if let Some(primary) = crate::events::ok_or_warn(
        storage.get_kv_meta("agent.workspace_root"),
        "primary workspace root unreadable",
    )
    .flatten()
    {
        push_unique(&primary);
    }
    if let Some(raw_list) = crate::events::ok_or_warn(
        storage.get_kv_meta("agent.workspace_folders"),
        "workspace folders list unreadable",
    )
    .flatten()
    {
        match serde_json::from_str::<&RawValue>(&raw_list) {
            Ok(raw) if raw.get().trim().starts_with('[') => {
                if let Ok(WorkspaceFoldersSeq(items)) =
                    serde_json::from_str::<WorkspaceFoldersSeq>(raw.get().trim())
                {
                    for item in items {
                        push_unique(&item);
                    }
                }
            }
            Ok(_) => tracing::warn!(
                key = DiagnosticKey::InvalidInput.as_key(),
                "workspace folders kv_meta is not a JSON array"
            ),
            Err(err) => tracing::warn!(
                key = DiagnosticKey::InvalidInput.as_key(),
                %err,
                "workspace folders kv_meta contains invalid JSON"
            ),
        }
    }
    roots
}

/// Resolves the target workspace root and relative path for a workspace file tool when
/// multiple folders are mounted. If `rel_path` starts with `<root_name>/` matching a secondary
/// root's folder name, routes inside that root; otherwise uses the primary root.
pub(crate) fn resolve_workspace_path<'r, 'p>(
    roots: &'r [PathBuf],
    raw_path: &'p str,
) -> Option<(&'r Path, &'p str)> {
    let primary = roots.first()?;
    let trimmed = raw_path.trim().trim_start_matches("./");
    if roots.len() > 1
        && let Some((head, tail)) = trimmed.split_once(['/', '\\'])
        && !tail.is_empty()
    {
        for root in roots.iter().skip(1) {
            if root
                .file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|name| {
                    if cfg!(windows) {
                        name.eq_ignore_ascii_case(head)
                    } else {
                        name == head
                    }
                })
            {
                return Some((root.as_path(), tail));
            }
        }
    }
    Some((primary.as_path(), raw_path))
}

/// Returns the case-preserving root-qualified path for checkpoints and display:
/// normalized `rel` for the primary root, or `<root_name>/<rel>` for secondary roots.
#[cfg(feature = "desktop-host")]
#[must_use]
pub(crate) fn root_qualified_path(roots: &[PathBuf], root: &Path, rel: &str) -> String {
    let clean = crate::tools::normalize_rel_display(rel);
    if roots.len() <= 1 || roots.first().is_some_and(|p| p == root) {
        clean
    } else {
        let name = root
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("workspace");
        crate::tools::normalize_rel_display(&format!("{name}/{clean}"))
    }
}

/// Resolves the active web-search setting from `kv_meta["agent.web_search"]`.
/// Returns `None` when web search is explicitly turned off (`""`), or `Some(endpoint)`
/// (`"auto"`, `"searxng:<url>"`, `"duckduckgo"`, or a custom `http(s)` URL).
pub(crate) fn resolve_web_search_endpoint(storage: &StorageHandle) -> BistreResult<Option<String>> {
    let Some(raw) = storage.get_kv_meta("agent.web_search")? else {
        return Ok(None);
    };
    let clean = raw.trim();
    Ok((!clean.is_empty()).then(|| clean.to_owned()))
}

fn truncate_utf8(mut text: String, max_bytes: usize) -> String {
    if text.len() <= max_bytes {
        return text;
    }
    let cut = text.floor_char_boundary(max_bytes);
    text.truncate(cut);
    text.push_str("\n[...truncated...]");
    text
}

fn effective_trust_preset_for_thread(storage: &StorageHandle, thread_id: &str) -> TrustPreset {
    let assistant_overrides =
        match crate::assistant_tools::load_thread_assistant_overrides(storage, Some(thread_id)) {
            Ok(ov) => ov,
            Err(err) => {
                crate::events::warn_err(
                    &err,
                    "assistant tool overrides unreadable; skipping workspace context",
                );
                None
            }
        };
    assistant_overrides
        .as_ref()
        .and_then(|ov| ov.trust_preset)
        .or_else(|| match storage.load_settings() {
            Ok(s) => Some(s.trust_preset),
            Err(err) => {
                tracing::warn!(key = err.key.as_key(), "settings unreadable; tools off");
                None
            }
        })
        .unwrap_or(TrustPreset::Off)
}

fn append_prompt_section(prompt: &mut String, section: &str) {
    if section.is_empty() {
        return;
    }
    if !prompt.trim().is_empty() {
        prompt.push_str("\n\n");
    }
    prompt.push_str(section);
}

fn append_harness_prompt(mode: ThreadMode, roots: &[PathBuf], prompt: &mut String) {
    if roots.is_empty() {
        return;
    }
    let harness = crate::harness_prompt::build_harness_prompt(
        mode,
        roots,
        bistre_platform::process_util::preferred_shell(),
    );
    append_prompt_section(prompt, &harness);
}

/// Returns `true` when any bound workspace folder contains at least one indexed `SKILL.md`.
#[cfg(feature = "desktop-host")]
pub(crate) fn workspace_has_any_skills(storage: &StorageHandle) -> bool {
    load_workspace_roots(storage)
        .iter()
        .any(|r| !skills::discover_workspace_skills(r).is_empty())
}

/// Appends static layered instructions (user-global + workspace root, even when `TrustPreset::Off`),
/// harness prompt + skills index (when tools are active), and saved memory entries to `prompt`.
pub(crate) fn append_agent_prompt_context(
    storage: &StorageHandle,
    thread_id: &str,
    mode: ThreadMode,
    prompt: &mut String,
) {
    #[cfg(feature = "desktop-host")]
    let home = crate::rules::resolve_user_home_dir();
    #[cfg(not(feature = "desktop-host"))]
    let home: Option<PathBuf> = None;
    append_agent_prompt_context_with_home(storage, thread_id, mode, prompt, home.as_deref());
}

/// The folders a chat's tools work in: an assistant's workspace folder override when set,
/// else the folders the app has open.
pub(crate) fn workspace_roots_for_with_override(
    storage: &StorageHandle,
    _thread_id: Option<&str>,
    assistant_workspace_root: Option<&str>,
) -> Vec<PathBuf> {
    if let Some(root) = crate::assistant_tools::sanitize_workspace_root(assistant_workspace_root) {
        return vec![root];
    }
    load_workspace_roots(storage)
}

/// The folders a chat's tools work in: an assistant's workspace folder override when set,
/// else the folders the app has open.
pub(crate) fn workspace_roots_for(
    storage: &StorageHandle,
    thread_id: Option<&str>,
) -> Vec<PathBuf> {
    let assistant_root =
        match crate::assistant_tools::load_thread_assistant_overrides(storage, thread_id) {
            Ok(Some(ov)) => ov.workspace_root,
            Ok(None) => None,
            Err(err) => {
                crate::events::warn_err(
                    &err,
                    "assistant tool overrides unreadable; skipping workspace folders",
                );
                return Vec::new();
            }
        };
    workspace_roots_for_with_override(storage, thread_id, assistant_root.as_deref())
}

/// Same as [`append_agent_prompt_context`] with an explicit `home_dir` for deterministic testing.
pub(crate) fn append_agent_prompt_context_with_home(
    storage: &StorageHandle,
    thread_id: &str,
    mode: ThreadMode,
    prompt: &mut String,
    #[cfg(feature = "desktop-host")] home_dir: Option<&Path>,
    #[cfg(not(feature = "desktop-host"))] _home_dir: Option<&Path>,
) {
    #[cfg(test)]
    crate::engine::engine_runs_step_tests::note_append_agent_prompt_context();
    let tools_on = effective_trust_preset_for_thread(storage, thread_id) != TrustPreset::Off;
    let roots = workspace_roots_for(storage, Some(thread_id));
    if tools_on {
        append_harness_prompt(mode, &roots, prompt);
    }
    #[cfg(feature = "desktop-host")]
    {
        let static_instr = crate::rules::build_static_instructions_block(storage, &roots, home_dir);
        append_prompt_section(prompt, &static_instr);

        if tools_on {
            let skills_section =
                skills::build_skills_index_section(storage, &roots, Some(thread_id));
            append_prompt_section(prompt, &skills_section);
        }
    }

    let workspace_id = resolve_thread_workspace(storage, thread_id);
    let access = MemoryAccessScope::new(thread_id, workspace_id.as_deref());
    if let Some(entries) = crate::events::ok_or_warn(
        storage.list_memory_entries_scoped(None, &access),
        "saved memory entries unavailable for prompt context",
    ) && !entries.is_empty()
    {
        let mem = entries
            .iter()
            .map(|e| format!("- {}: {}", e.key, e.content.trim()))
            .collect::<Vec<_>>()
            .join("\n");
        let bounded = truncate_utf8(format!("[Saved memory]\n{mem}\n"), MAX_SAVED_MEMORY_BYTES);
        let wrapped = crate::tools::untrusted::wrap_untrusted("saved_memory", &bounded);
        append_prompt_section(prompt, &wrapped);
    }
}

#[cfg(test)]
mod tests {
    #[cfg(feature = "desktop-host")]
    use super::skill_load_schema;
    use super::{agent_memory_schema, load_workspace_roots};
    use bistre_storage::StorageHandle;
    use serde_json::Value;
    use std::path::PathBuf;

    #[test]
    fn load_workspace_roots_deduplicates_handles_bad_json() -> Result<(), Box<dyn std::error::Error>>
    {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("bistre.sqlite"))?;
        storage.set_kv_meta("agent.workspace_root".to_owned(), "/ws/primary".to_owned())?;
        storage.set_kv_meta(
            "agent.workspace_folders".to_owned(),
            r#"["/ws/primary", "/ws/secondary", 42]"#.to_owned(),
        )?;
        assert_eq!(
            load_workspace_roots(&storage),
            vec![PathBuf::from("/ws/primary"), PathBuf::from("/ws/secondary")]
        );
        storage.set_kv_meta("agent.workspace_folders".to_owned(), "not-json".to_owned())?;
        assert_eq!(
            load_workspace_roots(&storage),
            vec![PathBuf::from("/ws/primary")]
        );
        storage.set_kv_meta(
            "agent.workspace_folders".to_owned(),
            r#"{"not":"array"}"#.to_owned(),
        )?;
        assert_eq!(
            load_workspace_roots(&storage),
            vec![PathBuf::from("/ws/primary")]
        );
        Ok(())
    }

    #[test]
    fn skill_load_agent_memory_schemas_are_cached_well_formed() -> Result<(), serde_json::Error> {
        #[cfg(feature = "desktop-host")]
        {
            let skill_first = skill_load_schema();
            assert_eq!(skill_first, skill_load_schema());
            assert_eq!(skill_first.name.as_ref(), "skill_load");
            let skill_params: Value = serde_json::from_str(skill_first.parameters.as_str())?;
            assert!(skill_params.pointer("/properties/slug").is_some());
        }

        let mem_first = agent_memory_schema();
        assert_eq!(mem_first, agent_memory_schema());
        assert_eq!(mem_first.name.as_ref(), "agent_memory");
        let mem_params: Value = serde_json::from_str(mem_first.parameters.as_str())?;
        assert_eq!(
            mem_params.pointer("/required/0").and_then(Value::as_str),
            Some("action")
        );
        assert_eq!(
            mem_params.pointer("/properties/scope/enum"),
            Some(&serde_json::json!(["thread", "workspace", "global"]))
        );
        Ok(())
    }
}
