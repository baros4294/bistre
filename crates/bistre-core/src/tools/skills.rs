//! Progressive-disclosure `SKILL.md` frontmatter indexer and `AGENTS.md` workspace discovery.
//!
//! Only lightweight YAML frontmatter (`name` + `description`) is indexed at startup so context
//! stays tiny; full `SKILL.md` instructions load strictly on demand when activated. Every read is
//! handle-confined to the target directory, refuses symlinks/junctions/hardlinks, enforces
//! `is_forbidden_secret_path`, and bounds bytes with `Read::take` (`3D-P0-1` / `D1-01`).

use std::{
    io::Read as _,
    path::{Path, PathBuf},
};

use bistre_crypto::fs_confinement::{
    ConfinedOpen, file_link_count, is_path_reparse_or_symlink, normalize_windows_verbatim,
    open_confined,
};
use bistre_protocol::BistreResult;
use cap_std::ambient_authority;
use cap_std::fs::Dir;
use serde::{Deserialize, Serialize};

use crate::tools::secret_paths::is_forbidden_secret_path;

const MAX_SKILL_BODY_BYTES: usize = 128 * 1024;
/// Maximum frontmatter discovery read per `SKILL.md` (`64 KiB`, `D1-01`).
const MAX_SKILL_DISCOVERY_BYTES: u64 = 64 * 1024;
/// Maximum workspace instruction file read (`64 KiB`, `D1-01`).
pub(crate) const MAX_INSTRUCTION_READ_BYTES: u64 = 64 * 1024;
/// Maximum indexed skills per workspace.
const MAX_INDEXED_SKILLS: usize = 64;
/// Maximum byte length of a sanitized skill `name` in frontmatter / index entries.
pub(crate) const MAX_SKILL_NAME_BYTES: usize = 64;
/// Maximum byte length of a sanitized skill `description` in frontmatter / index entries.
pub(crate) const MAX_SKILL_DESCRIPTION_BYTES: usize = 256;
/// Maximum raw byte budget of the assembled workspace skills index body.
const MAX_SKILLS_INDEX_BYTES: usize = 16 * 1024;

/// Workspace skill folders scanned in deterministic precedence order.
pub(crate) const WORKSPACE_SKILL_DIRS: &[&str] = &[
    ".agents/skills",
    "skills",
    ".claude/skills",
    concat!(".open", "code/skills"),
];

/// Opt-in user-global skill folders under `$HOME`, scanned in deterministic order.
pub(crate) const USER_GLOBAL_SKILL_DIRS: &[&str] = &[
    ".agents/skills",
    ".claude/skills",
    concat!(".open", "code/skills"),
];

/// Compact metadata entry indexed from `SKILL.md` YAML frontmatter.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SkillIndexEntry {
    pub name: String,
    pub description: String,
    pub path: String,
}

pub(crate) fn read_confined_utf8_capped(
    root: &Path,
    rel: &Path,
    max_bytes: u64,
) -> Option<(String, bool)> {
    let rel_str = rel.to_string_lossy().replace('\\', "/");
    if is_forbidden_secret_path(&rel_str) {
        return None;
    }
    let (file, verified_rel) = match open_confined(root, rel, ConfinedOpen::Read) {
        Ok(pair) => pair,
        Err(err) => {
            if err.kind() != std::io::ErrorKind::NotFound {
                tracing::debug!(error = %err, path = %rel_str, "confined skill read skipped");
            }
            return None;
        }
    };
    let verified_str = verified_rel.to_string_lossy().replace('\\', "/");
    if is_forbidden_secret_path(&verified_str) {
        return None;
    }
    let Ok(meta) = file.metadata() else {
        return None;
    };
    if !meta.is_file() || !file_link_count(&file).is_ok_and(|n| n <= 1) {
        return None;
    }
    let mut raw = Vec::new();
    let mut limited = file.take(max_bytes.saturating_add(1));
    if limited.read_to_end(&mut raw).is_err() {
        return None;
    }
    let limit = usize::try_from(max_bytes).unwrap_or(usize::MAX);
    let truncated = raw.len() > limit;
    if truncated {
        raw.truncate(limit);
    }
    match String::from_utf8(raw) {
        Ok(text) => Some((text, truncated)),
        Err(err) => {
            let valid = err.utf8_error().valid_up_to();
            let bytes = err.into_bytes();
            let slice = bytes.get(..valid)?;
            match String::from_utf8(slice.to_vec()) {
                Ok(s) => Some((s, true)),
                Err(_) => None,
            }
        }
    }
}

fn discover_skills_under(root: &Path, subdirs: &[&str]) -> Vec<SkillIndexEntry> {
    let Ok(canon) = std::fs::canonicalize(root).map(normalize_windows_verbatim) else {
        return Vec::new();
    };
    let mut found = Vec::new();
    let mut seen = std::collections::HashSet::new();
    for rel_sub in subdirs {
        let rel_path = Path::new(rel_sub);
        if !has_reparse_component(&canon, rel_path) {
            for entry in discover_skills_in(&canon.join(rel_path)) {
                if seen.insert(entry.name.clone()) {
                    found.push(entry);
                }
            }
        }
    }
    bistre_protocol::sort_by_thin(&mut found, &mut cmp_skill_by_name);
    found.truncate(MAX_INDEXED_SKILLS);
    found
}

/// Scans all supported workspace skill folders inside `workspace_root`, returning
/// deterministically deduplicated frontmatter entries without following symlinks or loading bodies.
pub fn discover_workspace_skills(workspace_root: &Path) -> Vec<SkillIndexEntry> {
    discover_skills_under(workspace_root, WORKSPACE_SKILL_DIRS)
}

/// Scans opt-in user-global skill directories under `home_dir` with deterministic deduplication
/// and handle confinement.
#[must_use]
pub fn discover_user_global_skills(home_dir: &Path) -> Vec<SkillIndexEntry> {
    discover_skills_under(home_dir, USER_GLOBAL_SKILL_DIRS)
}

/// Returns existing, non-reparse user-global skill root directories when external user dirs are
/// explicitly enabled.
pub(crate) fn user_global_skill_roots(
    storage: &bistre_storage::StorageHandle,
    home_dir: Option<&Path>,
) -> Vec<PathBuf> {
    if !crate::tools::rules::external_user_dirs_enabled(storage) {
        return Vec::new();
    }
    let Some(home) = home_dir else {
        return Vec::new();
    };
    let Ok(canon_home) = std::fs::canonicalize(home).map(normalize_windows_verbatim) else {
        return Vec::new();
    };
    USER_GLOBAL_SKILL_DIRS
        .iter()
        .filter_map(|rel_sub| {
            let rel_path = Path::new(rel_sub);
            let abs = canon_home.join(rel_path);
            (!has_reparse_component(&canon_home, rel_path)
                && std::fs::symlink_metadata(&abs).is_ok_and(|m| m.is_dir()))
            .then_some(abs)
        })
        .collect()
}

/// Whether opt-in user-global skill directories contain at least one indexed skill.
pub(crate) fn user_global_has_any_skills(storage: &bistre_storage::StorageHandle) -> bool {
    if !crate::tools::rules::external_user_dirs_enabled(storage) {
        return false;
    }
    crate::tools::rules::resolve_user_home_dir()
        .is_some_and(|home| !discover_user_global_skills(&home).is_empty())
}

pub(crate) fn has_reparse_component(base: &Path, rel: &Path) -> bool {
    let mut cur = base.to_path_buf();
    for comp in rel.components() {
        cur.push(comp.as_os_str());
        match is_path_reparse_or_symlink(&cur) {
            Ok(false) => {}
            Ok(true) | Err(_) => return true,
        }
    }
    false
}

/// The skills in `dir` (`<dir>/<folder>/SKILL.md`), at most `MAX_INDEXED_SKILLS`, sorted by
/// name. A missing folder has none; symlinks, junctions, hardlinks, and secrets are skipped.
pub fn discover_skills_in(dir: &Path) -> Vec<SkillIndexEntry> {
    const MAX_SCAN_ENTRIES: usize = 512;
    let mut found = Vec::new();
    let Ok(canon_dir) = std::fs::canonicalize(dir).map(normalize_windows_verbatim) else {
        return found;
    };
    let Ok(cap_dir) = Dir::open_ambient_dir(&canon_dir, ambient_authority()) else {
        return found;
    };
    let Ok(entries) = cap_dir.entries() else {
        return found;
    };
    for entry in entries.flatten().take(MAX_SCAN_ENTRIES) {
        let name_os = entry.file_name();
        let name_str = name_os.to_string_lossy();
        if name_str.starts_with('.') || is_forbidden_secret_path(&name_str) {
            continue;
        }
        let child_path = canon_dir.join(&name_os);
        if is_path_reparse_or_symlink(&child_path).unwrap_or(true) {
            continue;
        }
        let rel = PathBuf::from(&name_os).join("SKILL.md");
        let Some((raw, _)) = read_confined_utf8_capped(&canon_dir, &rel, MAX_SKILL_DISCOVERY_BYTES)
        else {
            continue;
        };
        let (name, description) = parse_skill_frontmatter(&raw, &name_str);
        found.push(SkillIndexEntry {
            name,
            description,
            path: canon_dir.join(&rel).display().to_string(),
        });
    }
    bistre_protocol::sort_by_thin(&mut found, &mut cmp_skill_by_name);
    found.truncate(MAX_INDEXED_SKILLS);
    found
}

fn cmp_skill_by_name(a: &SkillIndexEntry, b: &SkillIndexEntry) -> std::cmp::Ordering {
    a.name.cmp(&b.name)
}

fn path_component_eq(a: std::path::Component<'_>, b: std::path::Component<'_>) -> bool {
    if cfg!(windows) {
        a.as_os_str()
            .to_string_lossy()
            .eq_ignore_ascii_case(&b.as_os_str().to_string_lossy())
    } else {
        a == b
    }
}

fn strip_path_prefix(path: &Path, prefix: &Path) -> Option<PathBuf> {
    let path_comps: Vec<_> = path.components().collect();
    let prefix_comps: Vec<_> = prefix.components().collect();
    if path_comps.len() <= prefix_comps.len()
        || !prefix_comps
            .iter()
            .zip(path_comps.iter())
            .all(|(&p, &c)| path_component_eq(p, c))
    {
        return None;
    }
    let mut rel = PathBuf::new();
    for comp in path_comps.iter().skip(prefix_comps.len()) {
        rel.push(comp.as_os_str());
    }
    Some(rel)
}

fn relative_skill_path(
    workspace_root: &Path,
    canon_root: &Path,
    skill_path: &Path,
) -> Option<PathBuf> {
    if !skill_path.is_absolute() {
        return Some(skill_path.to_path_buf());
    }
    let norm_skill = normalize_windows_verbatim(skill_path.to_path_buf());
    let norm_root = normalize_windows_verbatim(workspace_root.to_path_buf());
    if let Some(rel) = strip_path_prefix(&norm_skill, canon_root)
        .or_else(|| strip_path_prefix(&norm_skill, &norm_root))
    {
        return Some(rel);
    }
    for anc in norm_skill.ancestors().skip(1) {
        match is_path_reparse_or_symlink(anc) {
            Ok(false) => {}
            Ok(true) | Err(_) => continue,
        }
        let Ok(canon_anc) = std::fs::canonicalize(anc).map(normalize_windows_verbatim) else {
            continue;
        };
        let same_root = canon_anc.components().count() == canon_root.components().count()
            && canon_anc
                .components()
                .zip(canon_root.components())
                .all(|(a, b)| path_component_eq(a, b));
        if same_root {
            return strip_path_prefix(&norm_skill, anc);
        }
    }
    None
}

/// Loads the full `SKILL.md` instruction body on demand (handle-confined, no symlinks/hardlinks,
/// capped at 128 KiB).
pub fn load_skill_body(workspace_root: &Path, skill_path: &Path) -> BistreResult<String> {
    let denied = || crate::tool_spill::err_path_denied("skill_outside_workspace");
    let canon_root = std::fs::canonicalize(workspace_root)
        .map(normalize_windows_verbatim)
        .map_err(|_| crate::tool_spill::err_not_found("workspace_canon"))?;
    let rel = relative_skill_path(workspace_root, &canon_root, skill_path).ok_or_else(denied)?;
    let rel_str = rel.to_string_lossy().replace('\\', "/");
    if is_forbidden_secret_path(&rel_str) || rel.file_name().is_none_or(|n| n != "SKILL.md") {
        return Err(denied());
    }
    let (file, verified_rel) =
        open_confined(&canon_root, &rel, ConfinedOpen::Read).map_err(|err| {
            if err.kind() == std::io::ErrorKind::NotFound {
                crate::tool_spill::err_not_found("skill_not_found")
            } else {
                denied()
            }
        })?;
    let verified_str = verified_rel.to_string_lossy().replace('\\', "/");
    if is_forbidden_secret_path(&verified_str)
        || verified_rel.file_name().is_none_or(|n| n != "SKILL.md")
    {
        return Err(denied());
    }
    if !file.metadata().is_ok_and(|m| m.is_file()) || !file_link_count(&file).is_ok_and(|n| n <= 1)
    {
        return Err(denied());
    }
    let cap = u64::try_from(MAX_SKILL_BODY_BYTES).unwrap_or(u64::MAX);
    let mut raw = Vec::new();
    file.take(cap.saturating_add(1))
        .read_to_end(&mut raw)
        .map_err(|_| crate::tool_spill::err_not_found("skill_read"))?;
    let truncated = raw.len() > MAX_SKILL_BODY_BYTES;
    if truncated {
        raw.truncate(MAX_SKILL_BODY_BYTES);
    }
    let mut text = match String::from_utf8(raw) {
        Ok(s) => s,
        Err(err) if truncated => {
            let valid = err.utf8_error().valid_up_to();
            let bytes = err.into_bytes();
            let slice = bytes
                .get(..valid)
                .ok_or_else(|| crate::tool_spill::err_not_found("skill_read"))?;
            String::from_utf8(slice.to_vec())
                .map_err(|_| crate::tool_spill::err_not_found("skill_read"))?
        }
        Err(_) => {
            return Err(crate::tool_spill::err_not_found("skill_read"));
        }
    };
    if truncated {
        text.push_str("\n...[truncated]");
    }
    Ok(text)
}

/// Discovers static workspace-level instruction files (`AGENTS.md`, `CLAUDE.md`,
/// `AGENTS.override.md`, `CLAUDE.local.md`, and unconditional `.claude/rules/*.md`) in
/// deterministic order, refusing symlinks/junctions/hardlinks and capping reads at 64 KiB.
pub fn discover_workspace_instructions(workspace_root: &Path) -> Vec<(PathBuf, String)> {
    crate::tools::rules::discover_workspace_static_instructions(workspace_root)
}

#[derive(Clone, Copy)]
enum FrontmatterField {
    Name,
    Description,
}

fn sanitize_frontmatter_field(raw: &str, max_bytes: usize) -> String {
    let mut out = String::with_capacity(raw.len().min(max_bytes));
    let mut prev_space = true;
    for ch in raw.chars() {
        let is_break_or_space = ch.is_whitespace()
            || ch.is_control()
            || matches!(ch, '\u{0085}' | '\u{2028}' | '\u{2029}');
        if is_break_or_space {
            if !prev_space {
                out.push(' ');
                prev_space = true;
            }
        } else {
            out.push(ch);
            prev_space = false;
        }
    }
    let trimmed = out.trim_end();
    let cut = trimmed.floor_char_boundary(max_bytes);
    trimmed.get(..cut).unwrap_or("").trim_end().to_owned()
}

fn is_yaml_block_indicator(val: &str) -> bool {
    matches!(val, "|" | ">" | "|-" | ">-" | "|+" | ">+")
}

pub(crate) fn parse_skill_frontmatter(raw: &str, fallback_name: &str) -> (String, String) {
    let mut raw_name = String::new();
    let mut raw_description = String::new();
    let trimmed = raw.trim_start();
    if let Some(rest) = trimmed.strip_prefix("---")
        && let Some(end) = rest.find("\n---")
        && let Some(block) = rest.get(..end)
    {
        let mut active: Option<FrontmatterField> = None;
        for line in block.lines() {
            let is_indented = line.starts_with(char::is_whitespace);
            if !is_indented
                && let Some((k, v)) = line.split_once(':')
                && !k.trim().is_empty()
                && k.trim()
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
            {
                let key = k.trim();
                let val = v.trim().trim_matches('"').trim_matches('\'').trim();
                if key.eq_ignore_ascii_case("name") {
                    active = Some(FrontmatterField::Name);
                    raw_name.clear();
                    if !is_yaml_block_indicator(val) {
                        raw_name.push_str(val);
                    }
                } else if key.eq_ignore_ascii_case("description") {
                    active = Some(FrontmatterField::Description);
                    raw_description.clear();
                    if !is_yaml_block_indicator(val) {
                        raw_description.push_str(val);
                    }
                } else {
                    active = None;
                }
            } else if let Some(field) = active {
                let cont = line.trim().trim_matches('"').trim_matches('\'').trim();
                if !cont.is_empty() {
                    let dst = match field {
                        FrontmatterField::Name => &mut raw_name,
                        FrontmatterField::Description => &mut raw_description,
                    };
                    if !dst.is_empty() {
                        dst.push(' ');
                    }
                    dst.push_str(cont);
                }
            }
        }
    }
    let clean_name = sanitize_frontmatter_field(&raw_name, MAX_SKILL_NAME_BYTES);
    let name = if clean_name.is_empty() {
        sanitize_frontmatter_field(fallback_name, MAX_SKILL_NAME_BYTES)
    } else {
        clean_name
    };
    let description = sanitize_frontmatter_field(&raw_description, MAX_SKILL_DESCRIPTION_BYTES);
    (name, description)
}

const DISABLED_SKILLS_KV_PREFIX: &str = "skills.disabled:";

fn load_disabled_skill_slugs(
    storage: &bistre_storage::StorageHandle,
    thread_id: Option<&str>,
) -> std::collections::HashSet<String> {
    let key = match thread_id {
        Some(tid) if !tid.trim().is_empty() => format!("{DISABLED_SKILLS_KV_PREFIX}{}", tid.trim()),
        _ => format!("{DISABLED_SKILLS_KV_PREFIX}global"),
    };
    let raw = match storage.get_kv_meta(&key) {
        Ok(Some(raw)) => raw,
        Ok(None) => return std::collections::HashSet::new(),
        Err(err) => {
            tracing::warn!(key = %key, error = %err, "skills_disabled_kv_read_failed");
            return std::collections::HashSet::new();
        }
    };
    match serde_json::from_str::<std::collections::HashSet<String>>(&raw) {
        Ok(set) => set,
        Err(err) => {
            tracing::warn!(key = %key, error = %err, "skills_disabled_kv_parse_failed");
            std::collections::HashSet::new()
        }
    }
}

fn discover_all_skills_entries_with_home(
    storage: &bistre_storage::StorageHandle,
    workspace_roots: &[PathBuf],
    data_dir: Option<&Path>,
    home_dir: Option<&Path>,
) -> Vec<SkillIndexEntry> {
    let mut all = Vec::new();
    let mut seen = std::collections::HashSet::new();
    let mut push_unique = |entries: Vec<SkillIndexEntry>| {
        for entry in entries {
            if seen.insert(entry.name.to_ascii_lowercase()) {
                all.push(entry);
            }
        }
    };
    for root in workspace_roots {
        push_unique(discover_workspace_skills(root));
    }
    for user_root in user_global_skill_roots(storage, home_dir) {
        push_unique(discover_skills_in(&user_root));
    }
    if let Some(dir) = data_dir {
        push_unique(discover_skills_in(&dir.join("skills")));
    }
    all
}

fn discover_all_skills_entries(
    storage: &bistre_storage::StorageHandle,
    workspace_roots: &[PathBuf],
) -> Vec<SkillIndexEntry> {
    let home = crate::tools::rules::resolve_user_home_dir();
    discover_all_skills_entries_with_home(storage, workspace_roots, None, home.as_deref())
}

fn allowed_skill_roots_for_thread(
    storage: &bistre_storage::StorageHandle,
    data_dir: &Path,
    thread_id: Option<&str>,
    home_dir: Option<&Path>,
) -> Vec<PathBuf> {
    let mut roots = crate::agent_context::workspace_roots_for(storage, thread_id);
    roots.extend(user_global_skill_roots(storage, home_dir));
    roots.push(data_dir.join("skills"));
    roots
}

pub(crate) fn discover_skills_for_thread_with_home(
    storage: &bistre_storage::StorageHandle,
    data_dir: &Path,
    thread_id: Option<&str>,
    home_dir: Option<&Path>,
) -> Vec<SkillIndexEntry> {
    let workspace_roots = crate::agent_context::workspace_roots_for(storage, thread_id);
    discover_all_skills_entries_with_home(storage, &workspace_roots, Some(data_dir), home_dir)
}

/// Discovers skills for `thread_id` across mounted workspace roots, opt-in user-global roots,
/// and installed app skills (`data_dir/skills`) in deterministic precedence order.
pub(crate) fn discover_skills_for_thread(
    storage: &bistre_storage::StorageHandle,
    data_dir: &Path,
    thread_id: Option<&str>,
) -> Vec<SkillIndexEntry> {
    let home = crate::tools::rules::resolve_user_home_dir();
    discover_skills_for_thread_with_home(storage, data_dir, thread_id, home.as_deref())
}

pub(crate) fn load_skill_body_for_thread_with_home(
    storage: &bistre_storage::StorageHandle,
    data_dir: &Path,
    thread_id: Option<&str>,
    skill_path: &Path,
    home_dir: Option<&Path>,
) -> BistreResult<String> {
    let allowed_roots = allowed_skill_roots_for_thread(storage, data_dir, thread_id, home_dir);
    let mut saw_not_found = false;
    for root in &allowed_roots {
        let Ok(canon_root) = std::fs::canonicalize(root).map(normalize_windows_verbatim) else {
            continue;
        };
        if relative_skill_path(root, &canon_root, skill_path).is_none() {
            continue;
        }
        match load_skill_body(root, skill_path) {
            Ok(body) => return Ok(body),
            Err(err) if err.key == bistre_protocol::DiagnosticKey::StorageNotFound => {
                saw_not_found = true;
            }
            Err(err) => return Err(err),
        }
    }
    if saw_not_found {
        Err(crate::tool_spill::err_not_found("skill_not_found"))
    } else {
        Err(crate::tool_spill::err_path_denied(
            "skill_outside_allowed_roots",
        ))
    }
}

/// Loads a `SKILL.md` body confined to the thread's allowed roots (mounted workspace roots,
/// enabled user-global roots, or `data_dir/skills`).
pub(crate) fn load_skill_body_for_thread(
    storage: &bistre_storage::StorageHandle,
    data_dir: &Path,
    thread_id: Option<&str>,
    skill_path: &Path,
) -> BistreResult<String> {
    let home = crate::tools::rules::resolve_user_home_dir();
    load_skill_body_for_thread_with_home(storage, data_dir, thread_id, skill_path, home.as_deref())
}

fn load_effective_disabled_skill_slugs(
    storage: &bistre_storage::StorageHandle,
    thread_id: Option<&str>,
) -> std::collections::HashSet<String> {
    let mut disabled = load_disabled_skill_slugs(storage, None);
    if let Some(tid) = thread_id.map(str::trim).filter(|s| !s.is_empty()) {
        disabled.extend(load_disabled_skill_slugs(storage, Some(tid)));
    }
    disabled
}

fn is_skill_disabled(disabled: &std::collections::HashSet<String>, name: &str) -> bool {
    disabled.iter().any(|slug| slug.eq_ignore_ascii_case(name))
}

/// Builds the prompt index section listing discovered markdown skills across workspace + user folders.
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

/// Dispatches `skill_load` against workspace and user-global markdown skill folders,
/// wrapping the returned skill body in a randomized-nonce `wrap_untrusted` envelope.
pub(crate) fn dispatch_skill_load(
    storage: &bistre_storage::StorageHandle,
    workspace_roots: &[PathBuf],
    thread_id: Option<&str>,
    args: &serde_json::Value,
) -> BistreResult<crate::ToolExecutionOutput> {
    let requested = args
        .get("slug")
        .or_else(|| args.get("name"))
        .or_else(|| args.get("skill"))
        .or_else(|| args.get("path"))
        .and_then(serde_json::Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| crate::tool_spill::err_invalid("missing_skill_name"))?;

    let entries = discover_all_skills_entries(storage, workspace_roots);
    let found = entries
        .into_iter()
        .find(|e| e.name.eq_ignore_ascii_case(requested) || e.path == requested)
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
    let disabled_thread = thread_id.map_or_else(std::collections::HashSet::new, |tid| {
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
    let key = match thread_id {
        Some(tid) if !tid.trim().is_empty() => format!("{DISABLED_SKILLS_KV_PREFIX}{}", tid.trim()),
        _ => format!("{DISABLED_SKILLS_KV_PREFIX}global"),
    };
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

#[cfg(test)]
mod tests {
    use super::*;
    use bistre_protocol::DiagnosticKey;
    use tempfile::tempdir;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    #[test]
    fn a_skill_outside_the_workspace_is_a_path_denial() -> TestResult {
        let ws = tempdir()?;
        let outside = tempdir()?;
        let file = outside.path().join("SKILL.md");
        bistre_protocol::atomic_write_bytes(&file, b"---\nname: x\n---\nbody")?;
        let err = load_skill_body(ws.path(), &file)
            .err()
            .ok_or("must be denied")?;
        assert_eq!(err.key, DiagnosticKey::ToolPathDenied);
        Ok(())
    }

    #[test]
    fn discovers_skill_frontmatter_and_loads_body_on_demand() -> TestResult {
        let dir = tempdir()?;
        let skill_dir = dir.path().join(".agents").join("skills").join("review");
        assert!(std::fs::create_dir_all(&skill_dir).is_ok());
        assert!(
            bistre_protocol::atomic_write_bytes(
                &skill_dir.join("SKILL.md"),
                b"---\nname: code-review\ndescription: Rigorous security & diff review\n---\n# Instructions\nCheck every edge case.\n",
            )
            .is_ok()
        );
        assert!(
            bistre_protocol::atomic_write_bytes(
                &dir.path().join("AGENTS.md"),
                b"# Contract\nNo unwrap.\n",
            )
            .is_ok()
        );

        let indexed = discover_workspace_skills(dir.path());
        assert_eq!(indexed.len(), 1);
        let first = indexed.first().ok_or("missing skill")?;
        assert_eq!(first.name, "code-review");
        assert_eq!(first.description, "Rigorous security & diff review");

        let body = Some(load_skill_body(dir.path(), Path::new(&first.path))?);
        assert!(
            body.as_deref()
                .is_some_and(|b| b.contains("Check every edge case"))
        );

        let agents = discover_workspace_instructions(dir.path());
        assert!(!agents.is_empty(), "expected AGENTS.md");
        Ok(())
    }

    fn write_skill(
        base: &Path,
        rel_dir: &str,
        name: &str,
        desc: &str,
        body: &str,
    ) -> Result<PathBuf, Box<dyn std::error::Error>> {
        let dir = base.join(rel_dir);
        std::fs::create_dir_all(&dir)?;
        let file = dir.join("SKILL.md");
        bistre_protocol::atomic_write_bytes(
            &file,
            format!("---\nname: {name}\ndescription: {desc}\n---\n{body}").as_bytes(),
        )?;
        Ok(file)
    }

    #[test]
    fn thread_scoped_discovery_includes_primary_secondary_user_and_app_roots() -> TestResult {
        let data = tempdir()?;
        let ws1 = tempdir()?;
        let ws2 = tempdir()?;
        let home = tempdir()?;
        let storage = bistre_storage::StorageHandle::open(data.path().join("db.sqlite"))?;
        storage.set_kv_meta(
            "agent.workspace_root".to_owned(),
            ws1.path().display().to_string(),
        )?;
        storage.set_kv_meta(
            "agent.workspace_folders".to_owned(),
            serde_json::to_string(&[ws1.path(), ws2.path()])?,
        )?;
        storage.set_kv_meta("agent.external_user_dirs".to_owned(), "true".to_owned())?;

        write_skill(
            ws1.path(),
            ".agents/skills/shared",
            "shared",
            "Primary wins",
            "p1",
        )?;
        write_skill(
            ws2.path(),
            "skills/secondary",
            "secondary",
            "From ws2",
            "p2",
        )?;
        write_skill(
            home.path(),
            ".agents/skills/user-only",
            "user-only",
            "From home",
            "u1",
        )?;
        write_skill(
            home.path(),
            ".agents/skills/shared",
            "shared",
            "User loses",
            "u2",
        )?;
        write_skill(
            data.path(),
            "skills/app-only",
            "app-only",
            "Installed app",
            "a1",
        )?;
        write_skill(data.path(), "skills/shared", "shared", "App loses", "a2")?;

        let found =
            discover_skills_for_thread_with_home(&storage, data.path(), None, Some(home.path()));
        let names: Vec<&str> = found.iter().map(|s| s.name.as_str()).collect();
        assert_eq!(names, vec!["shared", "secondary", "user-only", "app-only"]);
        assert_eq!(
            found.first().map(|s| s.description.as_str()),
            Some("Primary wins")
        );
        Ok(())
    }

    #[test]
    fn thread_scoped_body_load_confines_app_user_and_workspace_roots() -> TestResult {
        let data = tempdir()?;
        let home = tempdir()?;
        let outside = tempdir()?;
        let storage = bistre_storage::StorageHandle::open(data.path().join("db.sqlite"))?;
        let app_skill = write_skill(
            data.path(),
            "skills/review",
            "review",
            "App",
            "App instructions",
        )?;
        let user_skill = write_skill(
            home.path(),
            ".agents/skills/global",
            "global",
            "User",
            "User instructions",
        )?;
        let outside_skill = write_skill(outside.path(), "evil", "evil", "Outside", "Secret")?;

        let app_body = load_skill_body_for_thread_with_home(
            &storage,
            data.path(),
            None,
            &app_skill,
            Some(home.path()),
        )?;
        assert!(app_body.contains("App instructions"));

        let user_denied = load_skill_body_for_thread_with_home(
            &storage,
            data.path(),
            None,
            &user_skill,
            Some(home.path()),
        )
        .map_err(|e| e.key);
        assert_eq!(user_denied, Err(DiagnosticKey::ToolPathDenied));

        storage.set_kv_meta("agent.external_user_dirs".to_owned(), "true".to_owned())?;
        let user_body = load_skill_body_for_thread_with_home(
            &storage,
            data.path(),
            None,
            &user_skill,
            Some(home.path()),
        )?;
        assert!(user_body.contains("User instructions"));

        let outside_denied = load_skill_body_for_thread_with_home(
            &storage,
            data.path(),
            None,
            &outside_skill,
            Some(home.path()),
        )
        .map_err(|e| e.key);
        assert_eq!(outside_denied, Err(DiagnosticKey::ToolPathDenied));
        Ok(())
    }

    #[test]
    fn relative_skill_path_matches_canonical_uncanonicalized_and_rejects_symlinks() -> TestResult {
        let base = tempdir()?;
        let root = base.path().join("real").join(".agents").join("skills");
        let skill = write_skill(&root, "global", "global", "User", "Safe body")?;
        let canon_root = std::fs::canonicalize(&root).map(normalize_windows_verbatim)?;
        let canon_skill = std::fs::canonicalize(&skill).map(normalize_windows_verbatim)?;
        let expected_rel = PathBuf::from("global").join("SKILL.md");

        assert_eq!(
            relative_skill_path(&canon_root, &canon_root, &canon_skill),
            Some(expected_rel.clone())
        );
        assert_eq!(
            relative_skill_path(&canon_root, &canon_root, &skill),
            Some(expected_rel.clone())
        );
        assert_eq!(
            relative_skill_path(
                &canon_root,
                &canon_root,
                &root.join(".").join("global").join("SKILL.md")
            ),
            Some(expected_rel.clone())
        );
        assert_eq!(
            relative_skill_path(&canon_root, &canon_root, &canon_root),
            None
        );
        assert_eq!(
            relative_skill_path(&canon_root, &canon_root, &base.path().join("SKILL.md")),
            None
        );

        #[cfg(windows)]
        {
            let flipped = PathBuf::from(canon_root.to_string_lossy().to_ascii_uppercase())
                .join("global")
                .join("SKILL.md");
            assert_eq!(
                relative_skill_path(&canon_root, &canon_root, &flipped),
                Some(expected_rel.clone())
            );
            assert!(load_skill_body(&canon_root, &flipped)?.contains("Safe body"));
        }

        #[cfg(unix)]
        {
            use std::os::unix::fs::symlink;

            let alias_home = base.path().join("alias_home");
            symlink(base.path().join("real"), &alias_home)?;
            let aliased_skill = alias_home
                .join(".agents")
                .join("skills")
                .join("global")
                .join("SKILL.md");
            assert_eq!(
                relative_skill_path(&canon_root, &canon_root, &aliased_skill),
                Some(expected_rel)
            );
            assert!(load_skill_body(&canon_root, &aliased_skill)?.contains("Safe body"));

            let root_link = base.path().join("root_link");
            symlink(&canon_root, &root_link)?;
            assert_eq!(
                relative_skill_path(
                    &canon_root,
                    &canon_root,
                    &root_link.join("global").join("SKILL.md")
                ),
                None
            );

            let dir_link = root.join("dir_link");
            symlink(root.join("global"), &dir_link)?;
            let dir_link_err =
                load_skill_body(&canon_root, &dir_link.join("SKILL.md")).map_err(|e| e.key);
            assert_eq!(dir_link_err, Err(DiagnosticKey::ToolPathDenied));

            let leaf_dir = root.join("leaf_link_dir");
            std::fs::create_dir_all(&leaf_dir)?;
            let leaf_link = leaf_dir.join("SKILL.md");
            symlink(&canon_skill, &leaf_link)?;
            let leaf_err = load_skill_body(&canon_root, &leaf_link).map_err(|e| e.key);
            assert_eq!(leaf_err, Err(DiagnosticKey::ToolPathDenied));
        }

        Ok(())
    }

    #[test]
    fn dispatch_skill_load_accepts_slug_and_enforces_global_and_thread_disabled() -> TestResult {
        let data = tempdir()?;
        let ws = tempdir()?;
        let storage = bistre_storage::StorageHandle::open(data.path().join("db.sqlite"))?;
        write_skill(
            ws.path(),
            ".agents/skills/review",
            "review",
            "Code review skill",
            "Review body",
        )?;
        write_skill(
            ws.path(),
            ".agents/skills/audit",
            "audit",
            "Security audit skill",
            "Audit body",
        )?;
        let roots = vec![ws.path().to_path_buf()];

        let loaded = dispatch_skill_load(
            &storage,
            &roots,
            Some("thread-1"),
            &serde_json::json!({ "slug": "review" }),
        )?;
        assert!(loaded.ok);
        assert!(loaded.output_text.contains("Review body"));

        set_skill_enabled_state(&storage, "review", false, Some("thread-1"))?;
        let idx_t1 = build_skills_index_section(&storage, &roots, Some("thread-1"));
        assert!(!idx_t1.contains("- review:"));
        assert!(idx_t1.contains("- audit:"));

        let blocked_t1 = dispatch_skill_load(
            &storage,
            &roots,
            Some("thread-1"),
            &serde_json::json!({ "slug": "review" }),
        )
        .err()
        .ok_or("thread-disabled skill must fail")?;
        assert_eq!(blocked_t1.key, DiagnosticKey::ToolTierBlocked);
        assert_eq!(blocked_t1.detail_code.as_deref(), Some("skill_disabled"));

        let ok_t2 = dispatch_skill_load(
            &storage,
            &roots,
            Some("thread-2"),
            &serde_json::json!({ "slug": "review" }),
        )?;
        assert!(ok_t2.ok);

        set_skill_enabled_state(&storage, "audit", false, None)?;
        let idx_t2 = build_skills_index_section(&storage, &roots, Some("thread-2"));
        assert!(!idx_t2.contains("- audit:"));
        let blocked_global = dispatch_skill_load(
            &storage,
            &roots,
            Some("thread-2"),
            &serde_json::json!({ "name": "audit" }),
        )
        .err()
        .ok_or("globally disabled skill must fail")?;
        assert_eq!(blocked_global.key, DiagnosticKey::ToolTierBlocked);
        Ok(())
    }
}
