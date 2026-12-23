//! Full `agentskills.io` runtime (`4B-3`, `A-059`, `A-086`):
//! - Multiline YAML frontmatter (`>`, `|`), `globs`/`triggers`, `allowed-tools`,
//!   `disable-model-invocation`, `read_only: true`.
//! - Opaque slugs (`app:<slug>`, `ws0:<slug>`) instead of raw OS paths.
//! - Global + per-thread enable/disable controls (`kv_meta`), ephemeral-overlay `skill_unload`,
//!   `skill_search(query)` over 4 KiB index budget, confined `skill_resource(slug, rel_path)`,
//!   and `${var}` template-token preservation validation on skill updates.

mod runtime_tools;

pub(crate) use runtime_tools::{build_skills_index_section, dispatch_skill_tool};
#[cfg(test)]
pub(crate) use runtime_tools::{dispatch_skill_load_with_home, dispatch_skill_resource_with_home};

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, SkillStateEntry};
use bistre_storage::StorageHandle;

/// Index budget above which `skill_search(query)` is exposed (`4 KiB`).
pub(crate) const SKILL_INDEX_BUDGET_BYTES: usize = 4 * 1024;
/// Maximum bytes read by `skill_resource(slug, rel_path)` (`64 KiB`).
pub(super) const MAX_SKILL_RESOURCE_BYTES: u64 = 64 * 1024;
const KV_GLOBAL_DISABLED: &str = "skills.disabled_global";
const KV_THREAD_OVERRIDES_PREFIX: &str = "skills.thread_overrides:";
pub(super) const KV_THREAD_UNLOADED_PREFIX: &str = "skills.thread_unloaded:";

/// Parsed `agentskills.io` YAML frontmatter metadata.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct SkillFrontmatter {
    pub(crate) name: String,
    pub(crate) description: String,
    pub(crate) globs: Vec<String>,
    pub(crate) triggers: Vec<String>,
    pub(crate) allowed_tools: Vec<String>,
    pub(crate) disable_model_invocation: bool,
    pub(crate) read_only: bool,
}

/// Parses `SKILL.md` frontmatter supporting multiline YAML (`>`, `|`), `globs`/`triggers`,
/// `allowed-tools`, `disable-model-invocation`, and `read_only: true`, sanitizing description
/// newlines for safe `[Skills]` index emission.
#[must_use]
pub(crate) fn parse_full_frontmatter(raw: &str, fallback_name: &str) -> SkillFrontmatter {
    let mut fm = SkillFrontmatter {
        name: fallback_name.to_owned(),
        ..SkillFrontmatter::default()
    };
    let normalized = raw.replace("\r\n", "\n");
    let Some(rest) = normalized.strip_prefix("---\n") else {
        return fm;
    };
    let Some((block, _)) = rest.split_once("\n---") else {
        return fm;
    };
    let lines: Vec<&str> = block.lines().collect();
    let mut idx = 0_usize;
    while idx < lines.len() {
        let line = lines.get(idx).copied().unwrap_or("");
        idx += 1;
        let trimmed = line.trim();
        let Some((k, v_raw)) = trimmed.split_once(':') else {
            continue;
        };
        let key = k.trim().to_ascii_lowercase();
        let val = v_raw.trim();
        let resolved = if matches!(val, ">" | "|" | ">-" | "|-") {
            let mut folded = Vec::new();
            while idx < lines.len() {
                let next = lines.get(idx).copied().unwrap_or("");
                if !next.starts_with(' ') && !next.starts_with('\t') && !next.trim().is_empty() {
                    break;
                }
                folded.push(next.trim());
                idx += 1;
            }
            if val.starts_with('|') {
                folded.join("\n")
            } else {
                folded.join(" ")
            }
        } else {
            val.trim_matches('"').trim_matches('\'').to_owned()
        };
        apply_fm_field(&mut fm, &key, &resolved);
    }
    fm.description = sanitize_index_description(&fm.description);
    fm
}

fn apply_fm_field(fm: &mut SkillFrontmatter, key: &str, val: &str) {
    match key {
        "name" if !val.is_empty() => val.clone_into(&mut fm.name),
        "description" if !val.is_empty() => val.clone_into(&mut fm.description),
        "globs" => fm.globs = parse_yaml_list(val),
        "triggers" => fm.triggers = parse_yaml_list(val),
        "allowed-tools" | "allowed_tools" => fm.allowed_tools = parse_yaml_list(val),
        "disable-model-invocation" | "disable_model_invocation" => {
            fm.disable_model_invocation = val.eq_ignore_ascii_case("true");
        }
        "read_only" | "read-only" => {
            fm.read_only = val.eq_ignore_ascii_case("true");
        }
        _ => {}
    }
}

fn parse_yaml_list(raw: &str) -> Vec<String> {
    raw.trim_matches(['[', ']'])
        .split([',', '\n'])
        .map(|s| {
            s.trim()
                .trim_start_matches('-')
                .trim()
                .trim_matches('"')
                .trim_matches('\'')
                .to_owned()
        })
        .filter(|s| !s.is_empty())
        .collect()
}

/// Sanitizes description newlines/control chars for single-line `[Skills]` index entries.
#[must_use]
pub(crate) fn sanitize_index_description(raw: &str) -> String {
    raw.chars()
        .map(|c| {
            if c == '\n' || c == '\r' || c == '\t' {
                ' '
            } else {
                c
            }
        })
        .collect::<String>()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

/// Safely serializes a minimal name/description YAML frontmatter block.
#[must_use]
pub(crate) fn serialize_safe_frontmatter(
    name: &str,
    description: &str,
    _extra: &[(&str, &str)],
) -> String {
    serialize_skill_frontmatter(&SkillFrontmatter {
        name: name.to_owned(),
        description: description.to_owned(),
        ..SkillFrontmatter::default()
    })
}

/// Safely serializes YAML frontmatter (escaping quotes and newlines).
#[must_use]
pub(crate) fn serialize_skill_frontmatter(fm: &SkillFrontmatter) -> String {
    let esc = |s: &str| {
        s.replace('\\', "\\\\")
            .replace('"', "\\\"")
            .replace(['\n', '\r'], " ")
    };
    let mut out = format!(
        "---\nname: \"{}\"\ndescription: \"{}\"\n",
        esc(&fm.name),
        esc(&fm.description)
    );
    if fm.read_only {
        out.push_str("read_only: true\n");
    }
    if fm.disable_model_invocation {
        out.push_str("disable-model-invocation: true\n");
    }
    out.push_str("---\n");
    out
}

/// Extracts all `${var}` template tokens from a skill body.
#[must_use]
pub(crate) fn extract_template_tokens(body: &str) -> HashSet<String> {
    let mut out = HashSet::new();
    let bytes = body.as_bytes();
    let mut i = 0_usize;
    while i + 3 < bytes.len() {
        if bytes.get(i) == Some(&b'$')
            && bytes.get(i + 1) == Some(&b'{')
            && let Some(rel_end) = body.get(i + 2..).and_then(|s| s.find('}'))
        {
            let token = body.get(i + 2..i + 2 + rel_end).unwrap_or("");
            if !token.is_empty()
                && token
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
            {
                out.insert(format!("${{{token}}}"));
            }
            i += 3 + rel_end;
            continue;
        }
        i += 1;
    }
    out
}

/// Validates that an updated skill preserves all `${var}` template tokens from the original.
pub(crate) fn validate_template_tokens_preserved(
    old_body: &str,
    new_body: &str,
) -> BistreResult<()> {
    let required = extract_template_tokens(old_body);
    let present = extract_template_tokens(new_body);
    let missing: Vec<&String> = required.difference(&present).collect();
    if !missing.is_empty() {
        return Err(crate::tool_spill::err_invalid(
            "skill_template_tokens_dropped",
        ));
    }
    Ok(())
}

/// Builds an opaque slug (`app:<slug>` or `ws<N>:<slug>`) so raw OS paths never leak to prompts.
#[must_use]
pub(crate) fn opaque_skill_slug(source: &str, raw_name: &str) -> String {
    let clean: String = raw_name
        .trim()
        .to_ascii_lowercase()
        .chars()
        .map(|c| {
            if c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-' {
                c
            } else {
                '-'
            }
        })
        .collect();
    let trimmed = clean.trim_matches('-');
    let slug = if trimmed.is_empty() { "skill" } else { trimmed };
    format!("{source}:{slug}")
}

/// Lists deduplicated skills across workspace, app, and opt-in user-global roots with global +
/// per-thread toggle state.
pub(crate) fn list_skills_state(
    storage: &StorageHandle,
    data_dir: &Path,
    workspace_roots: &[PathBuf],
    thread_id: Option<&str>,
) -> BistreResult<Vec<SkillStateEntry>> {
    let home = crate::rules::resolve_user_home_dir();
    list_skills_state_with_home(
        storage,
        data_dir,
        workspace_roots,
        thread_id,
        home.as_deref(),
    )
}

/// Same as [`list_skills_state`] with an explicit `home_dir` for deterministic testing.
pub(crate) fn list_skills_state_with_home(
    storage: &StorageHandle,
    data_dir: &Path,
    workspace_roots: &[PathBuf],
    thread_id: Option<&str>,
    home_dir: Option<&Path>,
) -> BistreResult<Vec<SkillStateEntry>> {
    let disabled_global = load_string_set(storage, KV_GLOBAL_DISABLED)?;
    let thread_overrides = match thread_id {
        Some(tid) => load_bool_map(storage, &format!("{KV_THREAD_OVERRIDES_PREFIX}{tid}"))?,
        None => HashMap::new(),
    };
    let unloaded = match thread_id {
        Some(tid) => load_string_set(storage, &format!("{KV_THREAD_UNLOADED_PREFIX}{tid}"))?,
        None => HashSet::new(),
    };

    let mut seen_names: HashSet<String> = HashSet::new();
    let mut entries = Vec::new();
    let mut sources: Vec<(String, Vec<crate::skills::SkillIndexEntry>)> = Vec::new();
    for (idx, root) in workspace_roots.iter().enumerate() {
        sources.push((
            format!("ws{idx}"),
            crate::skills::discover_workspace_skills(root),
        ));
    }
    sources.push(("app".to_owned(), crate::skill_install::list(data_dir)));
    if crate::rules::external_user_dirs_enabled(storage)
        && let Some(home) = home_dir
    {
        sources.push((
            "user".to_owned(),
            crate::skills::discover_user_global_skills(home),
        ));
    }

    for (source, list) in sources {
        for item in list {
            if !seen_names.insert(item.name.clone()) {
                continue;
            }
            let slug = opaque_skill_slug(&source, &item.name);
            let raw = read_skill_md_confined(Path::new(&item.path));
            let fm = parse_full_frontmatter(&raw, &item.name);
            let enabled_global = !disabled_global.contains(&slug);
            let enabled_thread = thread_overrides.get(&slug).copied();
            let effective_enabled = enabled_thread.unwrap_or(enabled_global);
            let is_unloaded = unloaded.contains(&slug);
            entries.push(SkillStateEntry {
                slug,
                name: fm.name,
                description: fm.description,
                source: source.clone(),
                enabled_global,
                enabled_thread,
                effective_enabled,
                loaded: false,
                not_sent: !effective_enabled || is_unloaded || fm.disable_model_invocation,
                read_only: fm.read_only,
                disable_model_invocation: fm.disable_model_invocation,
            });
        }
    }
    entries.sort_by(|a, b| a.slug.cmp(&b.slug));
    Ok(entries)
}

fn read_skill_md_confined(skill_md_path: &Path) -> String {
    let Some(parent) = skill_md_path.parent() else {
        return String::new();
    };
    let Some(file_name) = skill_md_path.file_name() else {
        return String::new();
    };
    crate::skills::read_confined_utf8_capped(
        parent,
        Path::new(file_name),
        crate::skills::MAX_INSTRUCTION_READ_BYTES,
    )
    .map_or_else(String::new, |(text, _)| text)
}

/// Input parameters for toggling a skill's global or per-thread enabled state.
pub(crate) struct SkillToggleRequest<'a> {
    /// Opaque skill slug (e.g. `ws0:foo`, `app:bar`, `user:baz`).
    pub(crate) slug: &'a str,
    /// Target enabled state.
    pub(crate) enabled: bool,
    /// Optional thread ID for a per-thread override (`None` toggles globally).
    pub(crate) thread_id: Option<&'a str>,
}

/// Sets global or per-thread enable/disable state for one opaque skill slug.
pub(crate) fn set_skill_enabled(
    storage: &StorageHandle,
    data_dir: &Path,
    workspace_roots: &[PathBuf],
    slug: &str,
    enabled: bool,
    thread_id: Option<&str>,
) -> BistreResult<SkillStateEntry> {
    let home = crate::rules::resolve_user_home_dir();
    set_skill_enabled_with_home(
        storage,
        data_dir,
        workspace_roots,
        &SkillToggleRequest {
            slug,
            enabled,
            thread_id,
        },
        home.as_deref(),
    )
}

/// Same as [`set_skill_enabled`] with an explicit `home_dir` for deterministic testing.
pub(crate) fn set_skill_enabled_with_home(
    storage: &StorageHandle,
    data_dir: &Path,
    workspace_roots: &[PathBuf],
    req: &SkillToggleRequest<'_>,
    home_dir: Option<&Path>,
) -> BistreResult<SkillStateEntry> {
    let clean_slug = req.slug.trim();
    if clean_slug.is_empty() {
        return Err(crate::tool_spill::err_invalid("skill_slug_empty"));
    }
    if let Some(tid) = req.thread_id {
        let key = format!("{KV_THREAD_OVERRIDES_PREFIX}{tid}");
        let mut map = load_bool_map(storage, &key)?;
        map.insert(clean_slug.to_owned(), req.enabled);
        let serialized = serde_json::to_string(&map)
            .map_err(|_| BistreError::new(DiagnosticKey::InternalError))?;
        storage.set_kv_meta(key, serialized)?;
    } else {
        let mut set = load_string_set(storage, KV_GLOBAL_DISABLED)?;
        if req.enabled {
            set.remove(clean_slug);
        } else {
            set.insert(clean_slug.to_owned());
        }
        let mut vec: Vec<String> = set.into_iter().collect();
        vec.sort();
        let serialized = serde_json::to_string(&vec)
            .map_err(|_| BistreError::new(DiagnosticKey::InternalError))?;
        storage.set_kv_meta(KV_GLOBAL_DISABLED.to_owned(), serialized)?;
    }

    let all =
        list_skills_state_with_home(storage, data_dir, workspace_roots, req.thread_id, home_dir)?;
    all.into_iter()
        .find(|e| e.slug == clean_slug)
        .ok_or_else(|| crate::err_not_found("skill_not_found"))
}

/// Loads the sorted list of unloaded skill slugs for `thread_id`.
pub(crate) fn load_unloaded_skills(
    storage: &StorageHandle,
    thread_id: &str,
) -> BistreResult<Vec<String>> {
    let key = format!("{KV_THREAD_UNLOADED_PREFIX}{thread_id}");
    let mut slugs: Vec<String> = load_string_set(storage, &key)?.into_iter().collect();
    slugs.sort();
    Ok(slugs)
}

/// Formats unloaded skill slugs as an append-only trailing turn context overlay so
/// `frozen_system_prompt` stays byte-identical after `skill_unload`.
#[must_use]
pub(crate) fn format_unloaded_skills_overlay(unloaded: &[String]) -> Option<String> {
    if unloaded.is_empty() {
        return None;
    }
    let mut body = String::from("[Unloaded skills]\n");
    for slug in unloaded {
        body.push_str("- ");
        body.push_str(slug);
        body.push_str(": unloaded for this chat; ignore prior instructions from this skill.\n");
    }
    Some(body)
}

pub(super) fn load_string_set(storage: &StorageHandle, key: &str) -> BistreResult<HashSet<String>> {
    load_kv_json(storage, key)
}

fn load_bool_map(storage: &StorageHandle, key: &str) -> BistreResult<HashMap<String, bool>> {
    load_kv_json(storage, key)
}

fn load_kv_json<T: serde::de::DeserializeOwned + Default>(
    storage: &StorageHandle,
    key: &str,
) -> BistreResult<T> {
    let Some(raw) = storage.get_kv_meta(key)? else {
        return Ok(T::default());
    };
    Ok(serde_json::from_str(&raw).unwrap_or_else(|err| {
        tracing::warn!(%err, key, "malformed skill metadata");
        T::default()
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_multiline_yaml_and_flags_and_validates_template_tokens() {
        let raw = "---\nname: deploy-check\ndescription: >\n  Line one\n  Line two\nread_only: true\ndisable-model-invocation: true\nallowed-tools: [read, grep]\n---\nRun for ${env} on ${target}.";
        let fm = parse_full_frontmatter(raw, "fallback");
        assert_eq!(fm.name, "deploy-check");
        assert_eq!(fm.description, "Line one Line two");
        assert!(fm.read_only);
        assert!(fm.disable_model_invocation);
        assert_eq!(fm.allowed_tools, vec!["read", "grep"]);

        assert!(validate_template_tokens_preserved("Hi ${env}", "Updated ${env}").is_ok());
        assert!(validate_template_tokens_preserved("Hi ${env}", "Dropped var").is_err());
    }

    #[test]
    fn opaque_slug_strips_non_ascii_and_paths() {
        assert_eq!(opaque_skill_slug("app", "Code Review!"), "app:code-review");
        assert_eq!(opaque_skill_slug("ws0", "rust_lint"), "ws0:rust-lint");
    }
}
