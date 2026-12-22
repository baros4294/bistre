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
        "skill_load" => dispatch_skill_load(&storage, &data_dir, &roots, &args),
        "skill_search" => dispatch_skill_search(&storage, &data_dir, &roots, &tid, &args),
        "skill_resource" => dispatch_skill_resource(&storage, &data_dir, &roots, &args),
        _ => Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "unknown_tool",
        )),
    })
    .await
}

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
    storage: &StorageHandle,
    data_dir: &Path,
    workspace_roots: &[PathBuf],
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let home = crate::rules::resolve_user_home_dir();
    dispatch_skill_resource_with_home(storage, data_dir, workspace_roots, args, home.as_deref())
}

/// Same as [`dispatch_skill_resource`] with an explicit `home_dir` for deterministic testing.
pub(crate) fn dispatch_skill_resource_with_home(
    storage: &StorageHandle,
    data_dir: &Path,
    workspace_roots: &[PathBuf],
    args: &Value,
    home_dir: Option<&Path>,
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
    let (_, skill_dir) = resolve_skill_for_slug(storage, data_dir, workspace_roots, slug, home_dir)
        .ok_or_else(|| {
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
/// user-global skill roots (fail closed on path escape).
pub(crate) fn dispatch_skill_load(
    storage: &StorageHandle,
    data_dir: &Path,
    workspace_roots: &[PathBuf],
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let home = crate::rules::resolve_user_home_dir();
    dispatch_skill_load_with_home(storage, data_dir, workspace_roots, args, home.as_deref())
}

/// Same as [`dispatch_skill_load`] with an explicit `home_dir` for deterministic testing.
pub(crate) fn dispatch_skill_load_with_home(
    storage: &StorageHandle,
    data_dir: &Path,
    workspace_roots: &[PathBuf],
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
    if raw_target.contains(':') {
        if let Some((confined_root, skill_dir)) =
            resolve_skill_for_slug(storage, data_dir, workspace_roots, raw_target, home_dir)
        {
            let body = crate::skills::load_skill_body(&confined_root, &skill_dir.join("SKILL.md"))?;
            return Ok(ToolExecutionOutput {
                tool_name: "skill_load".to_owned(),
                risk_tier: ToolRiskTier::Tier0ReadOnly,
                ok: true,
                summary: format!("Loaded skill {raw_target}"),
                output_text: body,
                diff_text: None,
                checkpoint_id: None,
                duration_ms: 0,
                media_attachments: Vec::new(),
            });
        }
        if raw_target.starts_with("user:") && !crate::rules::external_user_dirs_enabled(storage) {
            return Err(BistreError::with_detail(
                DiagnosticKey::ToolPathDenied,
                "external_user_dirs_disabled",
            ));
        }
    }
    let mut allowed_roots =
        crate::skill_install::with_app_skills(storage, workspace_roots.to_vec());
    allowed_roots.extend(crate::skills::user_global_skill_roots(storage, home_dir));
    allowed_roots.retain(|r| std::fs::symlink_metadata(r).is_ok_and(|m| m.is_dir()));
    if allowed_roots.is_empty() {
        return Err(BistreError::with_detail(
            DiagnosticKey::StorageNotFound,
            "no_workspace",
        ));
    }
    let mut last_err =
        BistreError::with_detail(DiagnosticKey::ToolPathDenied, "skill_outside_workspace");
    for root in &allowed_roots {
        let candidate = Path::new(raw_target);
        let full = if candidate.is_absolute() {
            candidate.to_path_buf()
        } else {
            root.join(candidate)
        };
        match crate::skills::load_skill_body(root, &full) {
            Ok(body) => {
                return Ok(ToolExecutionOutput {
                    tool_name: "skill_load".to_owned(),
                    risk_tier: ToolRiskTier::Tier0ReadOnly,
                    ok: true,
                    summary: format!("Loaded skill {raw_target}"),
                    output_text: body,
                    diff_text: None,
                    checkpoint_id: None,
                    duration_ms: 0,
                    media_attachments: Vec::new(),
                });
            }
            Err(err) => last_err = err,
        }
    }
    Err(last_err)
}

/// Resolves an opaque skill slug (`ws<N>:<slug>`, `app:<slug>`, or opt-in `user:<slug>`) to
/// `(confined_root, skill_dir)`, enforcing reparse/symlink checks across all supported skill
/// folders.
pub(crate) fn resolve_skill_for_slug(
    storage: &StorageHandle,
    data_dir: &Path,
    workspace_roots: &[PathBuf],
    slug: &str,
    home_dir: Option<&Path>,
) -> Option<(PathBuf, PathBuf)> {
    let (prefix, short) = slug.split_once(':')?;
    if short.is_empty() || short.contains(['/', '\\']) || short.contains("..") {
        return None;
    }
    if prefix == "app" {
        let app_root = crate::skill_install::skills_dir(data_dir);
        return find_skill_dir_in_base(&app_root, prefix, slug, short).map(|dir| (app_root, dir));
    }
    if let Some(idx_str) = prefix.strip_prefix("ws")
        && let Ok(idx) = idx_str.parse::<usize>()
        && let Some(root) = workspace_roots.get(idx)
    {
        for rel_sub in crate::skills::WORKSPACE_SKILL_DIRS {
            let rel_path = Path::new(rel_sub);
            if crate::skills::has_reparse_component(root, rel_path) {
                continue;
            }
            let base = root.join(rel_path);
            if let Some(dir) = find_skill_dir_in_base(&base, prefix, slug, short) {
                return Some((root.clone(), dir));
            }
        }
        return None;
    }
    if prefix == "user" && crate::rules::external_user_dirs_enabled(storage) {
        let home = home_dir?;
        for rel_sub in crate::skills::USER_GLOBAL_SKILL_DIRS {
            let rel_path = Path::new(rel_sub);
            if crate::skills::has_reparse_component(home, rel_path) {
                continue;
            }
            let base = home.join(rel_path);
            if let Some(dir) = find_skill_dir_in_base(&base, prefix, slug, short) {
                return Some((base, dir));
            }
        }
    }
    None
}

fn find_skill_dir_in_base(
    base: &Path,
    source: &str,
    target_slug: &str,
    short: &str,
) -> Option<PathBuf> {
    let direct = base.join(short);
    if !bistre_crypto::fs_confinement::is_path_reparse_or_symlink(&direct).unwrap_or(true)
        && std::fs::symlink_metadata(&direct).is_ok_and(|m| m.is_dir())
    {
        return Some(direct);
    }
    for item in crate::skills::discover_skills_in(base) {
        if super::opaque_skill_slug(source, &item.name) == target_slug
            && let Some(parent) = Path::new(&item.path).parent()
            && !bistre_crypto::fs_confinement::is_path_reparse_or_symlink(parent).unwrap_or(true)
            && std::fs::symlink_metadata(parent).is_ok_and(|m| m.is_dir())
        {
            return Some(parent.to_path_buf());
        }
    }
    None
}
