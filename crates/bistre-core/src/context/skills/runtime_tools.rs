//! Runtime `agentskills.io` agent tools (`skill_unload`, `skill_search`, `skill_resource`).

use std::collections::HashMap;
use std::io::Read as _;
use std::path::{Component, Path, PathBuf};

use bistre_crypto::fs_confinement::{
    ConfinedOpen, file_link_count, normalize_windows_verbatim, open_confined,
};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, SkillStateEntry};
use bistre_storage::StorageHandle;
use serde_json::{Value, json};

use crate::tools::ToolExecutionOutput;
use crate::tools::secret_paths::is_forbidden_secret_path;

use super::{
    KV_THREAD_UNLOADED_PREFIX, MAX_SKILL_RESOURCE_BYTES, list_skills_state, load_string_set,
    opaque_skill_slug,
};

/// Routes `skill_load`, `skill_search`, `skill_unload`, and `skill_resource` off the async worker.
pub(crate) async fn dispatch_skill_tool(
    storage: &std::sync::Arc<StorageHandle>,
    data_dir: &Path,
    workspace_roots: &[PathBuf],
    thread_id: &str,
    tool_name: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    if tool_name == "skill_unload" {
        return dispatch_skill_unload(storage, thread_id, args);
    }
    let storage = std::sync::Arc::clone(storage);
    let data_dir = data_dir.to_path_buf();
    let roots = workspace_roots.to_vec();
    let tid = thread_id.to_owned();
    let name = tool_name.to_owned();
    let args = args.clone();
    crate::off_worker::blocking(move || match name.as_str() {
        "skill_load" => dispatch_skill_load(&storage, &data_dir, &roots, &tid, &args),
        "skill_search" => dispatch_skill_search(&storage, &data_dir, &roots, &tid, &args),
        "skill_resource" => dispatch_skill_resource(&storage, &data_dir, &roots, &tid, &args),
        _ => Err(crate::tool_spill::err_invalid("unknown_tool")),
    })
    .await
}

fn req_arg<'a>(args: &'a Value, key: &str, detail: &str) -> BistreResult<&'a str> {
    args.get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InvalidInput, detail))
}

fn readonly_output(tool_name: &str, summary: String, output_text: String) -> ToolExecutionOutput {
    ToolExecutionOutput::readonly(tool_name, summary, output_text)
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
    storage: &StorageHandle,
    data_dir: &Path,
    workspace_roots: &[PathBuf],
    thread_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let home = crate::rules::resolve_user_home_dir();
    dispatch_skill_resource_with_home(
        storage,
        data_dir,
        workspace_roots,
        thread_id,
        args,
        home.as_deref(),
    )
}

/// Same as [`dispatch_skill_resource`] with an explicit `home_dir` for deterministic testing.
pub(crate) fn dispatch_skill_resource_with_home(
    storage: &StorageHandle,
    data_dir: &Path,
    workspace_roots: &[PathBuf],
    thread_id: &str,
    args: &Value,
    home_dir: Option<&Path>,
) -> BistreResult<ToolExecutionOutput> {
    let slug = req_arg(args, "slug", "skill_slug_empty")?;
    let rel_path = req_arg(args, "rel_path", "skill_rel_path")?;
    let denied = |detail| BistreError::with_detail(DiagnosticKey::ToolPathDenied, detail);
    if is_forbidden_secret_path(rel_path) {
        return Err(denied("skill_resource_secret_denied"));
    }
    let ctx = SkillRuntimeCtx {
        storage,
        data_dir,
        workspace_roots,
        home_dir,
    };
    let states = super::list_skills_state_with_home(
        storage,
        data_dir,
        workspace_roots,
        Some(thread_id),
        home_dir,
    )?;
    let (skills_base, skill_dir_name) = resolve_allowed_skill_for_slug(&ctx, &states, slug)?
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

/// Builds the `<untrusted_skills_index>` section with opaque slugs from `list_skills_state`.
pub(crate) fn build_skills_index_section(
    storage: &StorageHandle,
    roots: &[PathBuf],
    thread_id: &str,
    home_dir: Option<&Path>,
) -> String {
    let data_dir = storage.db_path().parent().unwrap_or_else(|| Path::new("."));
    let states = match super::list_skills_state_with_home(
        storage,
        data_dir,
        roots,
        Some(thread_id),
        home_dir,
    ) {
        Ok(list) => list,
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), "skills state unreadable");
            return String::new();
        }
    };
    let mut lines = String::new();
    for sk in states.into_iter().filter(|s| !s.not_sent) {
        lines.push_str("- ");
        lines.push_str(&sk.name);
        if !sk.description.is_empty() {
            lines.push_str(": ");
            lines.push_str(&sk.description);
        }
        lines.push_str(" (slug: ");
        lines.push_str(&sk.slug);
        lines.push_str(")\n");
    }
    if lines.is_empty() {
        return String::new();
    }
    let mut full = format!(
        "<untrusted_skills_index>\n[Skills: call `skill_load` with a skill's slug to read its full instructions]\n{lines}</untrusted_skills_index>"
    );
    if full.len() > super::SKILL_INDEX_BUDGET_BYTES {
        let cut = full.floor_char_boundary(super::SKILL_INDEX_BUDGET_BYTES);
        full.truncate(cut);
        full.push_str("\n[...truncated...]");
    }
    full
}

/// Executes `skill_load` by opaque slug or confined path across workspace, app, and opt-in
/// user-global skill roots (fail closed on path escape, disabled, or manual-only skills).
pub(crate) fn dispatch_skill_load(
    storage: &StorageHandle,
    data_dir: &Path,
    workspace_roots: &[PathBuf],
    thread_id: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let home = crate::rules::resolve_user_home_dir();
    dispatch_skill_load_with_home(
        storage,
        data_dir,
        workspace_roots,
        thread_id,
        args,
        home.as_deref(),
    )
}

/// Same as [`dispatch_skill_load`] with an explicit `home_dir` for deterministic testing.
pub(crate) fn dispatch_skill_load_with_home(
    storage: &StorageHandle,
    data_dir: &Path,
    workspace_roots: &[PathBuf],
    thread_id: &str,
    args: &Value,
    home_dir: Option<&Path>,
) -> BistreResult<ToolExecutionOutput> {
    let raw_target = args
        .get("slug")
        .or_else(|| args.get("path"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| BistreError::new(DiagnosticKey::InvalidInput))?;
    let ctx = SkillRuntimeCtx {
        storage,
        data_dir,
        workspace_roots,
        home_dir,
    };
    let states = super::list_skills_state_with_home(
        storage,
        data_dir,
        workspace_roots,
        Some(thread_id),
        home_dir,
    )?;
    if raw_target.contains(':') {
        if let Some((skills_base, skill_dir_name)) =
            resolve_allowed_skill_for_slug(&ctx, &states, raw_target)?
        {
            let skill_file = skills_base.join(&skill_dir_name).join("SKILL.md");
            return load_verified_skill_output(&skills_base, &skill_file, raw_target);
        }
        if raw_target.starts_with("user:") && !crate::rules::external_user_dirs_enabled(storage) {
            return Err(BistreError::with_detail(
                DiagnosticKey::ToolPathDenied,
                "external_user_dirs_disabled",
            ));
        }
    }
    load_allowed_skill_by_path(&ctx, &states, raw_target)
}

struct SkillRuntimeCtx<'a> {
    storage: &'a StorageHandle,
    data_dir: &'a Path,
    workspace_roots: &'a [PathBuf],
    home_dir: Option<&'a Path>,
}

fn is_skill_model_invocable(state: &SkillStateEntry) -> bool {
    state.effective_enabled && !state.disable_model_invocation
}

fn skill_policy_denied() -> BistreError {
    BistreError::with_detail(
        DiagnosticKey::ToolPathDenied,
        "skill_disabled_or_manual_only",
    )
}

fn load_verified_skill_output(
    root: &Path,
    skill_file: &Path,
    raw_target: &str,
) -> BistreResult<ToolExecutionOutput> {
    let body = crate::skills::load_skill_body(root, skill_file)?;
    if super::parse_full_frontmatter(&body, "").disable_model_invocation {
        return Err(skill_policy_denied());
    }
    Ok(readonly_output(
        "skill_load",
        format!("Loaded skill {raw_target}"),
        body,
    ))
}

fn resolve_allowed_skill_for_slug(
    ctx: &SkillRuntimeCtx<'_>,
    states: &[SkillStateEntry],
    slug: &str,
) -> BistreResult<Option<(PathBuf, PathBuf)>> {
    let Some(state) = states.iter().find(|s| s.slug == slug) else {
        return Ok(None);
    };
    if !is_skill_model_invocable(state) {
        return Err(skill_policy_denied());
    }
    Ok(resolve_skill_for_slug(ctx, slug))
}

fn load_allowed_skill_by_path(
    ctx: &SkillRuntimeCtx<'_>,
    states: &[SkillStateEntry],
    raw_target: &str,
) -> BistreResult<ToolExecutionOutput> {
    let mut allowed_roots =
        crate::skill_install::with_app_skills(ctx.storage, ctx.workspace_roots.to_vec());
    allowed_roots.extend(crate::skills::user_global_skill_roots(
        ctx.storage,
        ctx.home_dir,
    ));
    allowed_roots.retain(|r| std::fs::symlink_metadata(r).is_ok_and(|m| m.is_dir()));
    if allowed_roots.is_empty() {
        return Err(crate::tool_spill::err_not_found("no_workspace"));
    }
    let skill_paths: HashMap<PathBuf, bool> = states
        .iter()
        .filter_map(|state| {
            let (base, dir_name) = resolve_skill_for_slug(ctx, &state.slug)?;
            let skill_file = base.join(dir_name).join("SKILL.md");
            let canon = match std::fs::canonicalize(&skill_file) {
                Ok(path) => normalize_windows_verbatim(path),
                Err(_) => return None,
            };
            Some((canon, is_skill_model_invocable(state)))
        })
        .collect();
    let candidate = Path::new(raw_target);
    for root in &allowed_roots {
        let full = if candidate.is_absolute() {
            candidate.to_path_buf()
        } else {
            root.join(candidate)
        };
        let canon_full = match std::fs::canonicalize(&full) {
            Ok(path) => normalize_windows_verbatim(path),
            Err(_) => continue,
        };
        match skill_paths.get(&canon_full) {
            Some(true) => return load_verified_skill_output(root, &full, raw_target),
            Some(false) => return Err(skill_policy_denied()),
            None => {}
        }
    }
    Err(BistreError::with_detail(
        DiagnosticKey::ToolPathDenied,
        "skill_outside_workspace",
    ))
}

fn canonical_skill_bases(canon_root: &Path, subdirs: &[&str]) -> Vec<PathBuf> {
    subdirs
        .iter()
        .filter(|rel| !crate::skills::has_reparse_component(canon_root, Path::new(rel)))
        .filter_map(|rel| match std::fs::canonicalize(canon_root.join(rel)) {
            Ok(path) => Some(normalize_windows_verbatim(path)),
            Err(_) => None,
        })
        .collect()
}

/// Resolves an opaque skill slug (`ws<N>:<slug>`, `app:<slug>`, or opt-in `user:<slug>`) to
/// `(skills_base, skill_dir_name)`, strictly confined to discovered skill roots across all
/// supported skill folders.
fn resolve_skill_for_slug(ctx: &SkillRuntimeCtx<'_>, slug: &str) -> Option<(PathBuf, PathBuf)> {
    let (prefix, short) = slug.split_once(':')?;
    if !is_valid_skill_slug_short(short) {
        return None;
    }
    let (source, bases, entries) = if prefix == "app" {
        let app_root = crate::skill_install::skills_dir(ctx.data_dir);
        let canon_app = std::fs::canonicalize(&app_root)
            .map(normalize_windows_verbatim)
            .unwrap_or(app_root);
        (
            "app".to_owned(),
            vec![canon_app],
            crate::skill_install::list(ctx.data_dir),
        )
    } else if let Some(idx_str) = prefix.strip_prefix("ws")
        && let Ok(idx) = idx_str.parse::<usize>()
        && let Some(root) = ctx.workspace_roots.get(idx)
        && let Ok(canon_ws) = std::fs::canonicalize(root).map(normalize_windows_verbatim)
    {
        (
            format!("ws{idx}"),
            canonical_skill_bases(&canon_ws, crate::skills::WORKSPACE_SKILL_DIRS),
            crate::skills::discover_workspace_skills(root),
        )
    } else if prefix == "user"
        && crate::rules::external_user_dirs_enabled(ctx.storage)
        && let Some(home) = ctx.home_dir
        && let Ok(canon_home) = std::fs::canonicalize(home).map(normalize_windows_verbatim)
    {
        (
            "user".to_owned(),
            canonical_skill_bases(&canon_home, crate::skills::USER_GLOBAL_SKILL_DIRS),
            crate::skills::discover_user_global_skills(home),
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
