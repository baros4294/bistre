//! Runtime `agentskills.io` agent tools (`skill_unload`, `skill_search`, `skill_resource`).

use std::io::Read as _;
use std::path::{Component, Path, PathBuf};

use bistre_crypto::fs_confinement::{
    ConfinedOpen, file_link_count, normalize_windows_verbatim, open_confined,
};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, ToolRiskTier};
use bistre_storage::StorageHandle;
use serde_json::{Value, json};

use crate::tools::ToolExecutionOutput;
use crate::tools::secret_paths::is_forbidden_secret_path;

use super::{
    KV_THREAD_UNLOADED_PREFIX, MAX_SKILL_RESOURCE_BYTES, list_skills_state, load_string_set,
    opaque_skill_slug,
};

fn req_arg<'a>(args: &'a Value, key: &str, detail: &str) -> BistreResult<&'a str> {
    args.get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InvalidInput, detail))
}

fn readonly_output(tool_name: &str, summary: String, output_text: String) -> ToolExecutionOutput {
    ToolExecutionOutput {
        tool_name: tool_name.to_owned(),
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        ok: true,
        summary,
        output_text,
        diff_text: None,
        checkpoint_id: None,
        duration_ms: 0,
        media_attachments: Vec::new(),
    }
}

/// Ephemeral-overlay `skill_unload(slug)`: marks a skill unloaded for `thread_id` without
/// mutating historical tool nodes via `context_exclusion`.
pub(crate) fn dispatch_skill_unload(
    storage: &StorageHandle,
    thread_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let slug = req_arg(args, "slug", "skill_slug_empty")?;
    let key = format!("{KV_THREAD_UNLOADED_PREFIX}{thread_id}");
    let mut set = load_string_set(storage, &key)?;
    set.insert(slug.to_owned());
    let mut vec: Vec<String> = set.into_iter().collect();
    vec.sort();
    let raw =
        serde_json::to_string(&vec).map_err(|_| BistreError::new(DiagnosticKey::InternalError))?;
    storage.set_kv_meta(key, raw)?;
    Ok(readonly_output(
        "skill_unload",
        format!("Unloaded skill {slug}"),
        format!("Skill `{slug}` unloaded from active overlay for this chat."),
    ))
}

/// Searches available enabled skills by keywords (`skill_search(query)`).
pub(crate) fn dispatch_skill_search(
    storage: &StorageHandle,
    data_dir: &Path,
    workspace_roots: &[PathBuf],
    thread_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let query = req_arg(args, "query", "skill_query_empty")?;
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
    Ok(readonly_output(
        "skill_search",
        format!("{} skill matches", matches.len()),
        serde_json::to_string_pretty(&matches).unwrap_or_else(|_| "[]".to_owned()),
    ))
}

/// Confined `skill_resource(slug, rel_path)` reader using `open_confined` + secret-path denial.
pub(crate) fn dispatch_skill_resource(
    data_dir: &Path,
    workspace_roots: &[PathBuf],
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let slug = req_arg(args, "slug", "skill_slug_empty")?;
    let rel_path = req_arg(args, "rel_path", "skill_rel_path")?;
    let denied = |detail| BistreError::with_detail(DiagnosticKey::ToolPathDenied, detail);
    if is_forbidden_secret_path(rel_path) {
        return Err(denied("skill_resource_secret_denied"));
    }
    let (skills_base, skill_dir_name) = resolve_skill_dir_by_slug(data_dir, workspace_roots, slug)
        .ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::StorageNotFound, "skill_not_found")
        })?;
    let confined_rel = skill_dir_name.join(rel_path);
    let (file, verified_rel) = open_confined(&skills_base, &confined_rel, ConfinedOpen::Read)
        .map_err(|_| denied("skill_resource_denied"))?;
    let verified_str = verified_rel.to_string_lossy().replace('\\', "/");
    if !verified_rel.starts_with(&skill_dir_name)
        || is_forbidden_secret_path(&verified_str)
        || !file.metadata().is_ok_and(|m| m.is_file())
        || !file_link_count(&file).is_ok_and(|n| n <= 1)
    {
        return Err(denied("skill_resource_denied"));
    }
    let mut raw = Vec::new();
    file.take(MAX_SKILL_RESOURCE_BYTES)
        .read_to_end(&mut raw)
        .map_err(|_| {
            BistreError::with_detail(DiagnosticKey::StorageIoError, "skill_resource_read")
        })?;
    Ok(readonly_output(
        "skill_resource",
        format!("Read {slug}/{rel_path}"),
        String::from_utf8_lossy(&raw).into_owned(),
    ))
}

fn is_valid_skill_slug_short(short: &str) -> bool {
    !short.is_empty()
        && !short.starts_with('-')
        && !short.ends_with('-')
        && short
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}

fn resolve_skill_dir_by_slug(
    data_dir: &Path,
    workspace_roots: &[PathBuf],
    slug: &str,
) -> Option<(PathBuf, PathBuf)> {
    let (prefix, short) = slug.split_once(':')?;
    if !is_valid_skill_slug_short(short) {
        return None;
    }
    let (source, bases, entries) = if prefix == "app" {
        (
            "app".to_owned(),
            vec![crate::skill_install::skills_dir(data_dir)],
            crate::skill_install::list(data_dir),
        )
    } else if let Some(idx_str) = prefix.strip_prefix("ws")
        && let Ok(idx) = idx_str.parse::<usize>()
        && let Some(root) = workspace_roots.get(idx)
        && let Ok(canon_ws) = std::fs::canonicalize(root).map(normalize_windows_verbatim)
    {
        (
            format!("ws{idx}"),
            vec![canon_ws.join(".agents/skills"), canon_ws.join("skills")],
            crate::skills::discover_workspace_skills(root),
        )
    } else {
        return None;
    };
    let entry = entries
        .into_iter()
        .find(|e| opaque_skill_slug(&source, &e.name) == slug)?;
    let skill_dir = Path::new(&entry.path).parent()?;
    bases.into_iter().find_map(|base| {
        let Ok(rel) = skill_dir.strip_prefix(&base) else {
            return None;
        };
        let mut comps = rel.components();
        match (comps.next(), comps.next()) {
            (Some(Component::Normal(name)), None) => Some((base, PathBuf::from(name))),
            _ => None,
        }
    })
}

#[cfg(test)]
#[path = "runtime_tools_tests.rs"]
mod tests;
