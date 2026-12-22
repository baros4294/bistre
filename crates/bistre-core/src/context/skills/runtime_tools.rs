//! Runtime `agentskills.io` agent tools (`skill_unload`, `skill_search`, `skill_resource`).

use std::io::Read as _;
use std::path::{Path, PathBuf};

use bistre_crypto::fs_confinement::{ConfinedOpen, file_link_count, open_confined};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, ToolRiskTier};
use bistre_storage::StorageHandle;
use serde_json::{Value, json};

use crate::tools::ToolExecutionOutput;
use crate::tools::secret_paths::is_forbidden_secret_path;

use super::{
    KV_THREAD_UNLOADED_PREFIX, MAX_SKILL_RESOURCE_BYTES, list_skills_state, load_string_set,
};

/// Ephemeral-overlay `skill_unload(slug)`: marks a skill unloaded for `thread_id` without
/// mutating historical tool nodes via `context_exclusion`.
pub(crate) fn dispatch_skill_unload(
    storage: &StorageHandle,
    thread_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let slug = args
        .get("slug")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InvalidInput, "skill_slug_empty"))?;
    let key = format!("{KV_THREAD_UNLOADED_PREFIX}{thread_id}");
    let mut set = load_string_set(storage, &key)?;
    set.insert(slug.to_owned());
    let mut vec: Vec<String> = set.into_iter().collect();
    vec.sort();
    let raw =
        serde_json::to_string(&vec).map_err(|_| BistreError::new(DiagnosticKey::InternalError))?;
    storage.set_kv_meta(key, raw)?;
    Ok(ToolExecutionOutput {
        tool_name: "skill_unload".to_owned(),
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        ok: true,
        summary: format!("Unloaded skill {slug}"),
        output_text: format!("Skill `{slug}` unloaded from active overlay for this chat."),
        diff_text: None,
        checkpoint_id: None,
        duration_ms: 0,
        media_attachments: Vec::new(),
    })
}

/// Searches available enabled skills by keywords (`skill_search(query)`).
pub(crate) fn dispatch_skill_search(
    storage: &StorageHandle,
    data_dir: &Path,
    workspace_roots: &[PathBuf],
    thread_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let query = args
        .get("query")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "skill_query_empty")
        })?;
    let needle = query.to_ascii_lowercase();
    let terms: Vec<&str> = needle.split_whitespace().collect();
    let states = list_skills_state(storage, data_dir, workspace_roots, Some(thread_id))?;
    let matches: Vec<Value> = states
        .into_iter()
        .filter(|s| s.effective_enabled && !s.disable_model_invocation)
        .filter(|s| {
            let hay = format!("{} {} {}", s.slug, s.name, s.description).to_ascii_lowercase();
            terms.iter().any(|t| hay.contains(t))
        })
        .take(12)
        .map(|s| json!({ "slug": s.slug, "name": s.name, "description": s.description }))
        .collect();
    Ok(ToolExecutionOutput {
        tool_name: "skill_search".to_owned(),
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        ok: true,
        summary: format!("{} skill matches", matches.len()),
        output_text: serde_json::to_string_pretty(&matches).unwrap_or_else(|_| "[]".to_owned()),
        diff_text: None,
        checkpoint_id: None,
        duration_ms: 0,
        media_attachments: Vec::new(),
    })
}

/// Confined `skill_resource(slug, rel_path)` reader using `open_confined` + secret-path denial.
pub(crate) fn dispatch_skill_resource(
    data_dir: &Path,
    workspace_roots: &[PathBuf],
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let slug = args
        .get("slug")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InvalidInput, "skill_slug_empty"))?;
    let rel_path = args
        .get("rel_path")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InvalidInput, "skill_rel_path"))?;
    if is_forbidden_secret_path(rel_path) {
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolPathDenied,
            "skill_resource_secret_denied",
        ));
    }
    let skill_dir =
        resolve_skill_dir_by_slug(data_dir, workspace_roots, slug).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::StorageNotFound, "skill_not_found")
        })?;
    let (file, verified_rel) = open_confined(&skill_dir, Path::new(rel_path), ConfinedOpen::Read)
        .map_err(|_| {
        BistreError::with_detail(DiagnosticKey::ToolPathDenied, "skill_resource_denied")
    })?;
    let verified_str = verified_rel.to_string_lossy().replace('\\', "/");
    if is_forbidden_secret_path(&verified_str)
        || !file.metadata().is_ok_and(|m| m.is_file())
        || !file_link_count(&file).is_ok_and(|n| n <= 1)
    {
        return Err(BistreError::with_detail(
            DiagnosticKey::ToolPathDenied,
            "skill_resource_denied",
        ));
    }
    let mut raw = Vec::new();
    file.take(MAX_SKILL_RESOURCE_BYTES)
        .read_to_end(&mut raw)
        .map_err(|_| {
            BistreError::with_detail(DiagnosticKey::StorageIoError, "skill_resource_read")
        })?;
    let text = String::from_utf8_lossy(&raw).into_owned();
    Ok(ToolExecutionOutput {
        tool_name: "skill_resource".to_owned(),
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        ok: true,
        summary: format!("Read {slug}/{rel_path}"),
        output_text: text,
        diff_text: None,
        checkpoint_id: None,
        duration_ms: 0,
        media_attachments: Vec::new(),
    })
}

fn resolve_skill_dir_by_slug(
    data_dir: &Path,
    workspace_roots: &[PathBuf],
    slug: &str,
) -> Option<PathBuf> {
    let (prefix, short) = slug.split_once(':')?;
    if prefix == "app" {
        let dir = crate::skill_install::skills_dir(data_dir).join(short);
        return std::fs::symlink_metadata(&dir)
            .is_ok_and(|m| m.is_dir())
            .then_some(dir);
    }
    if let Some(idx_str) = prefix.strip_prefix("ws")
        && let Ok(idx) = idx_str.parse::<usize>()
        && let Some(root) = workspace_roots.get(idx)
    {
        for base in [root.join(".agents").join("skills"), root.join("skills")] {
            let candidate = base.join(short);
            if std::fs::symlink_metadata(&candidate).is_ok_and(|m| m.is_dir()) {
                return Some(candidate);
            }
        }
    }
    None
}
